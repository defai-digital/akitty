import Darwin
import Foundation

protocol RemoteTunnel: AnyObject {
    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (RemoteTunnelError) -> Void)
    func stop()
    func stopForTermination()
    /// Called once, when cloudflared logs that the tunnel connection is registered. Output is not passed.
    func observeRegistration(_ handler: @escaping () -> Void)
    /// The address answers, so cloudflared no longer needs any startup secret kept on disk.
    func discardStartupSecrets()
}

extension RemoteTunnel {
    func observeRegistration(_ handler: @escaping () -> Void) {}
    func discardStartupSecrets() {}
}

enum RemoteTunnelError: Error, Equatable, LocalizedError {
    static let notInstalledMessage = "cloudflared is not installed"

    case notInstalled
    case timedOut
    case tokenRejected
    case exited(Int32)
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: return Self.notInstalledMessage
        case .timedOut: return "cloudflared did not report a tunnel URL in time"
        case .tokenRejected: return "Cloudflare did not accept the tunnel token. Paste a new token in Settings → Remote Control."
        case .exited(let status): return "cloudflared exited with status \(status)"
        case .launchFailed(let message): return "cloudflared could not start: \(message)"
        }
    }
}

/// Runs `cloudflared tunnel --url http://127.0.0.1:<port>` with a throwaway HOME/TMPDIR and
/// parses the first quick-tunnel hostname from combined stdout/stderr. Output is never logged
/// because a future cloudflared version could print something sensitive there.
/// With a named tunnel it runs `cloudflared tunnel run --token-file` instead, keeps the token
/// only in a 0600 file in the throwaway directory, and reports the fixed hostname once the
/// connection registers.
final class CloudflaredTunnel: RemoteTunnel, @unchecked Sendable {
    private static let startupTimeout: TimeInterval = 20
    private static let partialLineLimit = 64 * 1024
    private static let killGrace: TimeInterval = 2
    private static let terminationDrainGrace: TimeInterval = 1
    /// Runs once per launch, however many tunnels start at the same time on their own queues.
    private static let sweptOrphans: Void = {
        CloudflaredOrphans.sweep()
        RemoteTunnelSetup.sweepStaleDirectories()
        sweepStaleTokens()
    }()

    /// Deletes token files left by a crash. cloudflared reads its file once at launch, so an old one
    /// is never needed, even by a tunnel another copy of AkiTTY is still running.
    static func sweepStaleTokens(in root: URL = FileManager.default.temporaryDirectory, now: Date = Date()) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let prefix = "akitty-cloudflared-"
        for name in names where name.hasPrefix(prefix) {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            let file = directory.appendingPathComponent("token", isDirectory: false)
            guard UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  let parent = try? FileManager.default.attributesOfItem(atPath: directory.path),
                  parent[.type] as? FileAttributeType == .typeDirectory,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > 300 else { continue }
            // Never recursively remove a directory in place of the token.
            if unlink(file.path) == 0 { _ = rmdir(directory.path) }
        }
    }

    private let queue = DispatchQueue(label: "com.defai.akitty.remote.cloudflared")
    private let queueKey = DispatchSpecificKey<Void>()
    private let named: RemoteNamedTunnel?
    private let startupTimeout: TimeInterval
    private let locateBinary: () -> String?
    private let temporaryRoot: URL
    private var process: Process?
    private var pipe: Pipe?
    private var directory: URL?
    private var tokenFile: URL?
    private var lineBuffer: [UInt8] = []
    private var readyHandler: ((Result<URL, Error>) -> Void)?
    private var exitedHandler: ((RemoteTunnelError) -> Void)?
    private var delivered = false
    private var reportedURL = false
    private var reportedRegistration = false
    private var registrationHandler: (() -> Void)?
    private var exitedNotified = false
    private var stopped = false
    private var terminationStatus: Int32?
    private var pipeClosed = false
    private var timeoutItem: DispatchWorkItem?
    private var killItem: DispatchWorkItem?
    private var terminationDrainItem: DispatchWorkItem?

    init(named: RemoteNamedTunnel? = nil,
         startupTimeout: TimeInterval = CloudflaredTunnel.startupTimeout,
         locateBinary: @escaping () -> String? = {
             CloudflaredLocator.locate(pathEnvironment: ProcessInfo.processInfo.environment["PATH"],
                                       managedPath: CloudflaredInstaller.managedPath,
                                       isExecutable: { FileManager.default.isExecutableFile(atPath: $0) })
         },
         temporaryRoot: URL = FileManager.default.temporaryDirectory) {
        self.named = named
        self.startupTimeout = startupTimeout
        self.locateBinary = locateBinary
        self.temporaryRoot = temporaryRoot
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopOnQueue()
        } else {
            queue.sync(flags: []) { stopOnQueue() }
        }
    }

    /// Quick tunnels take the loopback port as `--url`; named tunnels read the token from a file,
    /// never from arguments or the environment.
    static func arguments(port: UInt16, tokenFile: String? = nil) -> [String] {
        if let tokenFile {
            // `--url` lets a tunnel created with `tunnel create` run without a dashboard route.
            // A route configured in the dashboard still wins over this flag.
            return ["tunnel", "--no-autoupdate", "--grace-period", "1s", "--url",
                    "http://127.0.0.1:\(port)", "run", "--token-file", tokenFile]
        }
        return ["tunnel", "--no-autoupdate", "--grace-period", "1s", "--url", "http://127.0.0.1:\(port)"]
    }

    /// cloudflared logs this line once its edge connection is registered. A named tunnel already
    /// has its hostname in DNS, so it does not print or need a quick-tunnel URL.
    static func isTunnelRegistered(_ line: String) -> Bool {
        line.range(of: "registered tunnel connection", options: .caseInsensitive) != nil
            || line.range(of: "connection[^\\n]*registered", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A malformed or revoked token, reported by cloudflared before it registers. Its output is
    /// never shown; the user only learns that the saved token was rejected.
    static func isTokenRejected(_ line: String) -> Bool {
        let lower = line.lowercased()
        return ["tunnel token is not valid", "invalid token", "unauthorized",
                "invalid tunnel secret", "provided tunnel credentials are invalid"].contains { lower.contains($0) }
    }

    func observeRegistration(_ handler: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self, !self.stopped, !self.reportedRegistration,
                  self.process != nil || !self.delivered else { return }
            self.registrationHandler = handler
        }
    }

    func discardStartupSecrets() {
        queue.async { [weak self] in self?.removeTokenFile() }
    }

    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (RemoteTunnelError) -> Void) {
        guard let named else {
            queue.async { [weak self] in
                self?.startOnQueue(port: port, token: nil, ready: ready, exited: exited)
            }
            return
        }
        // Reading the token can wait for a keychain prompt. Keep it off `queue` so `stop()`,
        // which runs synchronously from the main thread, never blocks behind the prompt.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let token: Result<String, Error>
            do {
                token = .success(try named.readToken())
            } catch {
                token = .failure(error)
            }
            self?.queue.async { [weak self] in
                self?.startOnQueue(port: port, token: token, ready: ready, exited: exited)
            }
        }
    }

    private func startOnQueue(port: UInt16, token: Result<String, Error>?,
                              ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (RemoteTunnelError) -> Void) {
        guard process == nil, !stopped else { return }
        readyHandler = ready
        exitedHandler = exited
        let managedPath = CloudflaredInstaller.managedPath
        guard let binary = locateBinary() else {
            deliver(.failure(RemoteTunnelError.notInstalled))
            return
        }
        if binary == managedPath, !CloudflaredInstaller.isCloudflareSigned(binary) {
            deliver(.failure(RemoteTunnelError.launchFailed("cloudflared failed its signature check")))
            return
        }
        let directory = temporaryRoot
            .appendingPathComponent("akitty-cloudflared-\(UUID().uuidString)", isDirectory: true)
        self.directory = directory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            deliver(.failure(RemoteTunnelError.launchFailed("temporary directory")))
            cleanupDirectory()
            return
        }
        var tokenFilePath: String?
        if self.named != nil {
            guard let token else {
                deliver(.failure(RemoteTunnelError.launchFailed("tunnel token")))
                cleanupDirectory()
                return
            }
            let tokenValue: String
            switch token {
            case .success(let value):
                tokenValue = value
            case .failure(let error):
                deliver(.failure(RemoteTunnelError.launchFailed(error.localizedDescription)))
                cleanupDirectory()
                return
            }
            let file = directory.appendingPathComponent("token", isDirectory: false)
            guard FileManager.default.createFile(atPath: file.path, contents: Data(tokenValue.utf8),
                                                 attributes: [.posixPermissions: 0o600]) else {
                deliver(.failure(RemoteTunnelError.launchFailed("temporary token file")))
                cleanupDirectory()
                return
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            tokenFile = file
            tokenFilePath = file.path
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = Self.arguments(port: port, tokenFile: tokenFilePath)
        process.environment = ["HOME": directory.path, "TMPDIR": directory.path, "PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.terminationHandler = { [weak self, directory] finished in
            // A stopped share releases its tunnel before cloudflared has exited, so this cannot depend on `self`.
            CloudflaredOrphans.forget(pid: finished.processIdentifier)
            try? FileManager.default.removeItem(at: directory)
            self?.queue.async {
                self?.terminationStatus = finished.terminationStatus
                self?.finishTerminationIfDrained()
                self?.scheduleTerminationDrain()
            }
        }
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { handle.readabilityHandler = nil; return }
            self.queue.async {
                self.drainAvailableOutput()
                if self.pipeClosed { self.finishTerminationIfDrained() }
            }
        }
        self.process = process
        self.pipe = pipe
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.reportedURL, !self.stopped else { return }
            if let named = self.named {
                // A named tunnel's address already exists; AkiTTY's /ready probe decides if it answers.
                self.drainAvailableOutput()
                self.evaluateBufferedOutput()
                guard !self.stopped else { return }
                if self.process?.isRunning == true, self.terminationStatus == nil {
                    self.reportedURL = true
                    self.timeoutItem = nil
                    if let url = URL(string: "https://\(named.hostname)") {
                        self.deliver(.success(url))
                    } else {
                        self.deliver(.failure(RemoteTunnelError.launchFailed("invalid tunnel host name")))
                        self.stopOnQueue()
                    }
                } else {
                    self.drainAvailableOutput(final: true)
                    self.closeOutput()
                    self.finishTerminationIfDrained()
                }
                return
            }
            self.drainAvailableOutput()
            if self.terminationStatus != nil || self.process?.isRunning == false {
                self.drainAvailableOutput(final: true)
                self.closeOutput()
                self.finishTerminationIfDrained()
                return
            }
            self.evaluateBufferedOutput()
            guard !self.stopped, !self.delivered else {
                self.finishTerminationIfDrained()
                return
            }
            self.deliver(.failure(RemoteTunnelError.timedOut))
            self.stopOnQueue()
        }
        self.timeoutItem = timeout
        self.queue.asyncAfter(deadline: .now() + startupTimeout, execute: timeout)
        _ = Self.sweptOrphans
        do {
            try process.run()
            CloudflaredOrphans.record(pid: process.processIdentifier)
            if !process.isRunning { CloudflaredOrphans.forget(pid: process.processIdentifier) }
        } catch {
            self.deliver(.failure(RemoteTunnelError.launchFailed(error.localizedDescription)))
            self.stopOnQueue()
        }
    }

    /// Stops synchronously so `applicationWillTerminate` cannot exit before SIGTERM is sent.
    /// Safe from the main thread: nothing on `queue` ever waits for the main thread. Ready
    /// handlers only hop to main asynchronously (`remoteOnMain`), and the pipe and termination
    /// callbacks only enqueue work on this queue. Never call this from `queue` itself.
    func stop() {
        // `flags:` selects Dispatch's generic overload. The plain Void overload bridges the closure to a block, and
        // debug builds then embed this file's absolute path in an escape check.
        queue.sync(flags: []) { stopOnQueue() }
    }

    /// Stops during app termination: SIGTERM, waits up to one second on the calling thread,
    /// then SIGKILLs a surviving process and removes the temporary directory.
    func stopForTermination() {
        let (target, directoryToRemove): (Process?, URL?) = queue.sync {
            stopped = true
            readyHandler = nil
            exitedHandler = nil
            registrationHandler = nil
            timeoutItem?.cancel()
            timeoutItem = nil
            killItem?.cancel()
            killItem = nil
            terminationDrainItem?.cancel()
            terminationDrainItem = nil
            pipe?.fileHandleForReading.readabilityHandler = nil
            pipe = nil
            let target = process
            let directoryToRemove = directory
            process = nil
            directory = nil
            tokenFile = nil
            return (target, directoryToRemove)
        }
        if let target {
            if target.isRunning {
                target.terminate()
                let deadline = Date().addingTimeInterval(1.0)
                while target.isRunning, Date() < deadline {
                    usleep(10_000)
                }
                if target.isRunning {
                    kill(target.processIdentifier, SIGKILL)
                }
            }
            CloudflaredOrphans.forget(pid: target.processIdentifier)
        }
        if let directoryToRemove {
            try? FileManager.default.removeItem(at: directoryToRemove)
        }
    }

    private func consume(_ data: Data) {
        guard !stopped else { return }
        lineBuffer.append(contentsOf: data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = Array(lineBuffer[..<newline])
            lineBuffer.removeFirst(newline + 1)
            consumeLine(String(decoding: line, as: UTF8.self))
        }
        if lineBuffer.count > Self.partialLineLimit {
            lineBuffer.removeFirst(lineBuffer.count - Self.partialLineLimit)
        }
    }

    private func finishOutput() {
        guard !lineBuffer.isEmpty else { return }
        let text = String(decoding: lineBuffer, as: UTF8.self)
        lineBuffer.removeAll()
        consumeLine(text)
    }

    private func evaluateBufferedOutput() {
        guard !lineBuffer.isEmpty else { return }
        let text = String(decoding: lineBuffer, as: UTF8.self)
        let resultIsComplete = Self.isTokenRejected(text) || Self.isTunnelRegistered(text)
            || (named == nil && CloudflaredLocator.tunnelURL(in: text) != nil)
        if resultIsComplete { finishOutput() }
    }

    private func consumeLine(_ text: String) {
        guard !stopped else { return }
        // A named address can be handed to the probe before cloudflared authenticates.
        if named != nil, !reportedRegistration, Self.isTokenRejected(text) {
            if reportedURL {
                notifyExited(.tokenRejected)
            } else {
                deliver(.failure(RemoteTunnelError.tokenRejected))
            }
            stopOnQueue()
            return
        }
        if !reportedRegistration, Self.isTunnelRegistered(text) {
            reportedRegistration = true
            // Also when it registers after the startup timeout already reported the address.
            removeTokenFile()
            let handler = registrationHandler
            registrationHandler = nil
            handler?()
        }
        if !reportedURL {
            if let named {
                if reportedRegistration {
                    reportedURL = true
                    timeoutItem?.cancel()
                    timeoutItem = nil
                    if let url = URL(string: "https://\(named.hostname)") {
                        deliver(.success(url))
                    } else {
                        deliver(.failure(RemoteTunnelError.launchFailed("invalid tunnel host name")))
                        stopOnQueue()
                    }
                }
            } else if let url = CloudflaredLocator.tunnelURL(in: text) {
                reportedURL = true
                timeoutItem?.cancel()
                timeoutItem = nil
                deliver(.success(url))
            }
        }
    }

    private func drainAvailableOutput(final: Bool = false) {
        guard let pipe else { return }
        let handle = pipe.fileHandleForReading
        if final { handle.readabilityHandler = nil }
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            closeOutput()
            return
        }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count > 0 {
                consume(Data(buffer.prefix(count)))
            } else if count == 0 {
                closeOutput()
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                closeOutput()
                return
            }
        }
    }

    private func closeOutput() {
        pipe?.fileHandleForReading.readabilityHandler = nil
        finishOutput()
        pipeClosed = true
    }

    private func scheduleTerminationDrain() {
        guard terminationStatus != nil, !pipeClosed, !stopped, terminationDrainItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.terminationDrainItem = nil
            guard self.terminationStatus != nil else { return }
            if !self.pipeClosed {
                self.drainAvailableOutput(final: true)
                self.closeOutput()
            }
            self.finishTerminationIfDrained()
        }
        terminationDrainItem = item
        queue.asyncAfter(deadline: .now() + Self.terminationDrainGrace, execute: item)
    }

    private func finishTerminationIfDrained() {
        guard let status = terminationStatus, stopped || pipeClosed else { return }
        terminationStatus = nil
        processTerminated(status: status)
    }

    private func processTerminated(status: Int32) {
        if !stopped {
            if !reportedURL {
                deliver(.failure(RemoteTunnelError.exited(status)))
            } else {
                notifyExited(.exited(status))
            }
        }
        timeoutItem?.cancel()
        timeoutItem = nil
        killItem?.cancel()
        killItem = nil
        terminationDrainItem?.cancel()
        terminationDrainItem = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        registrationHandler = nil
        cleanupDirectory()
        process = nil
    }

    private func deliver(_ result: Result<URL, Error>) {
        guard !delivered else { return }
        delivered = true
        if case .failure = result {
            exitedHandler = nil
            registrationHandler = nil
        }
        let handler = readyHandler
        readyHandler = nil
        handler?(result)
    }

    private func notifyExited(_ reason: RemoteTunnelError) {
        guard !exitedNotified else { return }
        exitedNotified = true
        let handler = exitedHandler
        exitedHandler = nil
        handler?(reason)
    }

    private func stopOnQueue() {
        if stopped { return }
        stopped = true
        readyHandler = nil
        exitedHandler = nil
        registrationHandler = nil
        timeoutItem?.cancel()
        timeoutItem = nil
        terminationDrainItem?.cancel()
        terminationDrainItem = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        removeTokenFile()
        guard let process else { cleanupDirectory(); return }
        if process.isRunning {
            process.terminate()
            let item = DispatchWorkItem { [process] in
                guard process.isRunning else { return }
                kill(process.processIdentifier, SIGKILL)
            }
            killItem = item
            queue.asyncAfter(deadline: .now() + Self.killGrace, execute: item)
        } else {
            CloudflaredOrphans.forget(pid: process.processIdentifier)
            self.process = nil
            cleanupDirectory()
        }
    }

    private func removeTokenFile() {
        guard let tokenFile else { return }
        self.tokenFile = nil
        try? FileManager.default.removeItem(at: tokenFile)
    }

    private func cleanupDirectory() {
        removeTokenFile()
        guard let directory else { return }
        self.directory = nil
        try? FileManager.default.removeItem(at: directory)
    }
}

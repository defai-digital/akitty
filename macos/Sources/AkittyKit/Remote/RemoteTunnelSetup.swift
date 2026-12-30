import Foundation

/// One cloudflared invocation. Tests substitute a runner; nothing here logs the child's output.
struct RemoteCommandSpec: Equatable {
    var executable: String
    var arguments: [String]
    var home: String
}

protocol RemoteCommandHandle: AnyObject {
    var processIdentifier: Int32 { get }
    func terminate()
}

/// Drains both pipes while the child runs and delivers its output before the exit status.
protocol RemoteCommandRunning: AnyObject {
    func run(_ spec: RemoteCommandSpec, stdout: @escaping (Data) -> Void, stderr: @escaping (Data) -> Void,
             exited: @escaping (Int32) -> Void) -> any RemoteCommandHandle
}

/// Creates a named tunnel on a domain the user picks in the browser, then saves the host and token.
/// The certificate cloudflared writes is deleted when setup ends. Only one setup runs at a time.
@MainActor final class RemoteTunnelSetup: ObservableObject {
    static let shared = RemoteTunnelSetup()
    static let loginTimeout: TimeInterval = 600
    static let stepTimeout: TimeInterval = 60

    enum Step: Equatable {
        case login, creatingTunnel, creatingAddress
    }

    enum Phase: Equatable {
        case idle
        case running(Step)
        case cleaning
        case failed(String)
    }

    static let loginRefused = "Cloudflare sign-in was cancelled or refused."
    static let loginTimedOut = "Cloudflare sign-in timed out. Try again."
    static let createFailed = "AkiTTY could not create the tunnel."
    static let dnsFailed = "AkiTTY could not create the address."
    static let tokenFailed = "AkiTTY could not read the tunnel token."
    static let saveFailed = "AkiTTY could not save the tunnel token."
    static let notInstalled = RemoteTunnelError.notInstalledMessage
    static let signatureFailed = "cloudflared failed its signature check"

    static func deleteHint(_ host: String) -> String {
        "Delete \(host) in the Cloudflare dashboard."
    }

    @Published private(set) var phase: Phase = .idle

    private let locate: () -> String?
    private let managedPath: () -> String
    private let isSigned: (String) -> Bool
    private let runner: any RemoteCommandRunning
    private let settings: RemoteNamedTunnelSettings
    private let scratchRoot: URL
    private let makeLabel: () -> String
    private let sleep: (TimeInterval) async -> Void

    private var directory: URL?
    private var handle: (any RemoteCommandHandle)?
    private var generation = 0
    /// Bumped for every child, so an earlier step's timeout cannot finish the next step.
    private var step = 0
    private var cancelled = false
    private var tunnelID: String?
    /// Set when `create` is launched, so a cancel before the ID is known can still delete by name.
    private var tunnelName: String?
    private var routedHost: String?
    /// Shown after cleanup. A cancel that already created the DNS record names the host.
    private var pendingMessage: String?
    private var stdout = Data()
    private var stderr = Data()
    private var cleaning = false
    /// One in-flight child. The timeout and the exit callback both try to finish the step.
    private var awaitingStep = false
    private var timeoutTask: Task<Void, Never>?
    /// A stopped child and what to do once it has exited. `tunnel delete` must not overtake a
    /// `tunnel create` that is still ending, or the new tunnel would stay in the account.
    private var stopping: (step: Int, then: () -> Void)?

    nonisolated private static let liveLock = NSLock()
    nonisolated(unsafe) private static var liveDirectories = Set<String>()

    init(locate: (() -> String?)? = nil,
         managedPath: @escaping () -> String = { CloudflaredInstaller.managedPath },
         isSigned: @escaping (String) -> Bool = CloudflaredInstaller.isCloudflareSigned,
         runner: (any RemoteCommandRunning)? = nil,
         settings: RemoteNamedTunnelSettings? = nil,
         scratchRoot: URL? = nil,
         makeLabel: (() -> String)? = nil,
         sleep: @escaping (TimeInterval) async -> Void = { delay in
             try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
         }) {
        self.locate = locate ?? { CloudflaredManager.shared.locate() }
        self.managedPath = managedPath
        self.isSigned = isSigned
        self.runner = runner ?? CloudflaredCommandRunner()
        self.settings = settings ?? .shared
        self.scratchRoot = scratchRoot ?? FileManager.default.temporaryDirectory
        self.makeLabel = makeLabel ?? Self.randomLabel
        self.sleep = sleep
    }

    deinit {
        timeoutTask?.cancel()
        handle?.terminate()
        if let directory {
            Self.release(directory)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    nonisolated static func randomLabel() -> String {
        String(format: "akitty-%06x", UInt32.random(in: 0...0xFFFFFF))
    }

    static func loginArguments() -> [String] { ["tunnel", "login"] }

    static func createArguments(certificate: String, credentials: String, label: String) -> [String] {
        ["tunnel", "--no-autoupdate", "--origincert", certificate, "create",
         "--credentials-file", credentials, "-o", "json", label]
    }

    static func routeArguments(certificate: String, id: String, label: String) -> [String] {
        ["tunnel", "--no-autoupdate", "--origincert", certificate, "route", "dns", id, label]
    }

    static func tokenArguments(certificate: String, id: String) -> [String] {
        ["tunnel", "--no-autoupdate", "--origincert", certificate, "token", id]
    }

    static func deleteArguments(certificate: String, id: String) -> [String] {
        ["tunnel", "--no-autoupdate", "--origincert", certificate, "delete", "-f", id]
    }

    /// The host name from `Added CNAME <host> which will route to this tunnel`, if the line is present.
    static func routedHost(in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let text = String(line)
            guard let start = text.range(of: "Added CNAME ") else { continue }
            let rest = text[start.upperBound...]
            guard let end = rest.range(of: " which will route to this tunnel") else { continue }
            var host = String(rest[..<end.lowerBound]).trimmingCharacters(in: .whitespaces)
            if host.hasSuffix(".") { host.removeLast() }
            return host
        }
        return nil
    }

    static func tunnelIdentifier(in text: String) -> String? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        let slice = Data(text[start...end].utf8)
        guard let object = try? JSONSerialization.jsonObject(with: slice) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty else { return nil }
        return id
    }

    func start() {
        guard !cleaning else { return }
        guard case .idle = phase else {
            if case .failed = phase { begin() }
            return
        }
        begin()
    }

    private func begin() {
        guard !cleaning else { return }
        Self.sweepStaleDirectories(in: scratchRoot)
        guard let binary = locate() else {
            phase = .failed(Self.notInstalled)
            return
        }
        if binary == managedPath(), !isSigned(binary) {
            phase = .failed(Self.signatureFailed)
            return
        }
        let directory = scratchRoot.appendingPathComponent("akitty-cloudflared-setup-\(UUID().uuidString)", isDirectory: true)
        Self.retain(directory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            Self.release(directory)
            phase = .failed(Self.createFailed)
            return
        }
        self.directory = directory
        cancelled = false
        tunnelID = nil
        tunnelName = nil
        routedHost = nil
        pendingMessage = nil
        generation &+= 1
        let label = makeLabel()
        phase = .running(.login)
        launch(binary: binary, arguments: Self.loginArguments(), timeout: Self.loginTimeout, generation: generation) { [weak self] result in
            self?.loginFinished(result, binary: binary, label: label)
        }
    }

    func cancel() {
        guard case .running = phase else { return }
        cancelled = true
        generation &+= 1
        if let host = routedHost {
            pendingMessage = Self.deleteHint(host)
        }
        phase = .cleaning
        stopChild { [weak self] in self?.cleanupAfterStop() }
    }

    /// App termination. Removes the certificate directory without waiting for a tunnel delete.
    func stopForTermination() {
        cancelled = true
        awaitingStep = false
        timeoutTask?.cancel()
        timeoutTask = nil
        generation &+= 1
        step &+= 1
        let running = handle
        handle = nil
        stopping = nil
        cleaning = false
        phase = .idle
        running?.terminate()
        removeDirectory()
    }

    /// Deletes setup directories left by a crash. A directory this process is using, or one whose
    /// recorded cloudflared is still running, is left alone.
    nonisolated static func sweepStaleDirectories(in root: URL = FileManager.default.temporaryDirectory,
                                      isLiveCloudflared: (Int32) -> Bool = RemoteTunnelSetup.defaultLiveCloudflared) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix("akitty-cloudflared-setup-") {
            let url = root.appendingPathComponent(name, isDirectory: true)
            if isRetained(url) { continue }
            if let pid = recordedPID(in: url), isLiveCloudflared(pid) { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func loginFinished(_ result: StepResult, binary: String, label: String) {
        guard accept(result) else { return }
        let certificate = directory?.appendingPathComponent(".cloudflared/cert.pem").path ?? ""
        guard result.status == 0, FileManager.default.fileExists(atPath: certificate) else {
            fail(Self.loginRefused)
            return
        }
        phase = .running(.creatingTunnel)
        tunnelName = label
        let credentials = directory?.appendingPathComponent("credentials.json").path ?? ""
        launch(binary: binary, arguments: Self.createArguments(certificate: certificate, credentials: credentials, label: label),
               timeout: Self.stepTimeout, generation: generation) { [weak self] result in
            self?.createFinished(result, binary: binary, label: label, certificate: certificate)
        }
    }

    private func createFinished(_ result: StepResult, binary: String, label: String, certificate: String) {
        guard accept(result) else { return }
        guard result.status == 0, let id = Self.tunnelIdentifier(in: result.stdout) else {
            fail(Self.createFailed)
            return
        }
        tunnelID = id
        phase = .running(.creatingAddress)
        launch(binary: binary, arguments: Self.routeArguments(certificate: certificate, id: id, label: label),
               timeout: Self.stepTimeout, generation: generation) { [weak self] result in
            self?.routeFinished(result, binary: binary, label: label, certificate: certificate, id: id)
        }
    }

    private func routeFinished(_ result: StepResult, binary: String, label: String, certificate: String, id: String) {
        guard accept(result) else { return }
        guard result.status == 0, let raw = Self.routedHost(in: result.stderr),
              let host = RemoteNamedTunnel.normalizedHostname(raw), host.hasPrefix(label + ".") else {
            let leftover = Self.routedHost(in: result.stderr).flatMap(RemoteNamedTunnel.normalizedHostname)
            routedHost = leftover
            fail(Self.dnsFailed, hostToDelete: leftover)
            return
        }
        routedHost = host
        launch(binary: binary, arguments: Self.tokenArguments(certificate: certificate, id: id),
               timeout: Self.stepTimeout, generation: generation) { [weak self] result in
            self?.tokenFinished(result, host: host)
        }
    }

    private func tokenFinished(_ result: StepResult, host: String) {
        guard accept(result) else { return }
        guard result.status == 0, let token = RemoteNamedTunnel.token(in: result.stdout) else {
            fail(Self.tokenFailed, hostToDelete: host)
            return
        }
        do {
            try settings.save(hostname: host, token: token, createdByAkitty: true)
        } catch {
            fail(Self.saveFailed, hostToDelete: host)
            return
        }
        // The address is saved. Remove the certificate. The tunnel itself stays; it is the address.
        tunnelID = nil
        tunnelName = nil
        removeDirectory()
        phase = .idle
    }

    private func accept(_ result: StepResult) -> Bool {
        guard result.generation == generation, !cancelled else { return false }
        if result.timedOut {
            switch phase {
            case .running(.login):
                fail(Self.loginTimedOut)
            case .running(.creatingTunnel):
                fail(Self.createFailed)
            case .running(.creatingAddress):
                if let host = routedHost { fail(Self.tokenFailed, hostToDelete: host) }
                else { fail(Self.dnsFailed) }
            case .idle, .cleaning, .failed:
                break
            }
            return false
        }
        return true
    }

    private func fail(_ message: String, hostToDelete: String? = nil) {
        guard !cancelled else { return }
        var text = message
        if let hostToDelete {
            text += " " + Self.deleteHint(hostToDelete)
        }
        pendingMessage = text
        phase = .cleaning
        cleanupAfterStop()
    }

    /// Best-effort `tunnel delete` by ID, or by name once create has been launched.
    /// The certificate directory goes away either way.
    private func cleanupAfterStop() {
        guard !cleaning else { return }
        guard let directory, let binary = locate(), let target = tunnelID ?? tunnelName else {
            finishCleanup()
            return
        }
        let certificate = directory.appendingPathComponent(".cloudflared/cert.pem").path
        cleaning = true
        let generation = self.generation
        launch(binary: binary, arguments: Self.deleteArguments(certificate: certificate, id: target),
               timeout: Self.stepTimeout, generation: generation) { [weak self] _ in
            guard let self else { return }
            guard generation == self.generation || self.cancelled else { return }
            self.cleaning = false
            self.finishCleanup()
        }
    }

    private func finishCleanup() {
        cleaning = false
        tunnelID = nil
        tunnelName = nil
        removeDirectory()
        if let message = pendingMessage {
            pendingMessage = nil
            phase = .failed(message)
        } else {
            phase = .idle
        }
    }

    private struct StepResult {
        var generation: Int
        var status: Int32
        var stdout: String
        var stderr: String
        var timedOut: Bool
    }

    private func launch(binary: String, arguments: [String], timeout: TimeInterval, generation: Int,
                        finished: @escaping (StepResult) -> Void) {
        guard let home = directory?.path else { return }
        stdout = Data()
        stderr = Data()
        step &+= 1
        let step = self.step
        awaitingStep = true
        let spec = RemoteCommandSpec(executable: binary, arguments: arguments, home: home)
        // The runner delivers output and exit together on the main actor, in that order.
        let handle = runner.run(spec, stdout: { [weak self] data in
            MainActor.assumeIsolated {
                guard let self, step == self.step, self.awaitingStep else { return }
                self.stdout.append(data)
            }
        }, stderr: { [weak self] data in
            MainActor.assumeIsolated {
                guard let self, step == self.step, self.awaitingStep else { return }
                self.stderr.append(data)
            }
        }, exited: { [weak self] status in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let stopping = self.stopping, stopping.step == step {
                    self.stopping = nil
                    stopping.then()
                    return
                }
                guard step == self.step, self.awaitingStep else { return }
                self.awaitingStep = false
                self.timeoutTask?.cancel()
                self.timeoutTask = nil
                self.handle = nil
                let result = StepResult(generation: generation, status: status,
                                        stdout: String(decoding: self.stdout, as: UTF8.self),
                                        stderr: String(decoding: self.stderr, as: UTF8.self),
                                        timedOut: false)
                finished(result)
            }
        })
        // A child that has already exited may have started the next step.
        if step == self.step, awaitingStep {
            self.handle = handle
            if handle.processIdentifier > 0 { writePID(handle.processIdentifier) }
            timeoutTask?.cancel()
            timeoutTask = Task { [weak self] in
                await self?.sleep(timeout)
                guard !Task.isCancelled else { return }
                self?.stepTimedOut(generation: generation, step: step, finished: finished)
            }
        }
    }

    private func stepTimedOut(generation: Int, step: Int, finished: @escaping (StepResult) -> Void) {
        guard step == self.step, awaitingStep else { return }
        stopChild {
            finished(StepResult(generation: generation, status: -1, stdout: "", stderr: "", timedOut: true))
        }
    }

    /// Ends the running child, then continues. The runner kills one that ignores SIGTERM, so the exit always arrives.
    private func stopChild(then: @escaping () -> Void) {
        let running = handle
        // Cancel can arrive after a timeout sent SIGTERM but before the child exited.
        // Replace the timeout completion and keep waiting for that same exit.
        if let stopping {
            self.stopping = (stopping.step, then)
            return
        }
        let wasRunning = awaitingStep
        awaitingStep = false
        timeoutTask?.cancel()
        timeoutTask = nil
        handle = nil
        guard wasRunning, let running else {
            step &+= 1
            then()
            return
        }
        stopping = (step, then)
        step &+= 1
        running.terminate()
    }

    private func writePID(_ pid: Int32) {
        guard let directory else { return }
        let file = directory.appendingPathComponent("cloudflared.pid")
        try? Data(String(pid).utf8).write(to: file)
    }

    private func removeDirectory() {
        guard let directory else { return }
        self.directory = nil
        Self.release(directory)
        try? FileManager.default.removeItem(at: directory)
    }

    nonisolated private static func retain(_ url: URL) {
        liveLock.lock()
        liveDirectories.insert(url.path)
        liveLock.unlock()
    }

    nonisolated private static func release(_ url: URL) {
        liveLock.lock()
        liveDirectories.remove(url.path)
        liveLock.unlock()
    }

    nonisolated private static func isRetained(_ url: URL) -> Bool {
        liveLock.lock()
        defer { liveLock.unlock() }
        return liveDirectories.contains(url.path)
    }

    nonisolated private static func recordedPID(in directory: URL) -> Int32? {
        let file = directory.appendingPathComponent("cloudflared.pid")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    nonisolated private static func defaultLiveCloudflared(_ pid: Int32) -> Bool {
        CloudflaredOrphans.processExists(pid) && CloudflaredOrphans.executableName(pid) == "cloudflared"
    }
}

/// cloudflared with the same throwaway HOME/TMPDIR and PATH the tunnel uses.
/// Output and exit are delivered together, on the main queue.
final class CloudflaredCommandRunner: RemoteCommandRunning, @unchecked Sendable {
    private final class Handle: RemoteCommandHandle, @unchecked Sendable {
        let process: Process
        var processIdentifier: Int32 { process.processIdentifier }
        func terminate() {
            guard process.isRunning else { return }
            process.terminate()
            let process = self.process
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                guard process.isRunning else { return }
                kill(process.processIdentifier, SIGKILL)
            }
        }
        init(_ process: Process) { self.process = process }
    }

    func run(_ spec: RemoteCommandSpec, stdout: @escaping (Data) -> Void, stderr: @escaping (Data) -> Void,
             exited: @escaping (Int32) -> Void) -> any RemoteCommandHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: spec.executable)
        process.arguments = spec.arguments
        process.environment = ["HOME": spec.home, "TMPDIR": spec.home, "PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let done = DispatchGroup()
        let box = OutputBox()
        done.enter()
        process.terminationHandler = { finished in
            box.status = finished.terminationStatus
            CloudflaredOrphans.forget(pid: finished.processIdentifier)
            done.leave()
        }
        do {
            try process.run()
            CloudflaredOrphans.record(pid: process.processIdentifier)
            if !process.isRunning { CloudflaredOrphans.forget(pid: process.processIdentifier) }
            DispatchQueue.global().async(group: done) {
                box.out = Self.readOutput(out.fileHandleForReading, from: process)
            }
            DispatchQueue.global().async(group: done) {
                box.err = Self.readOutput(err.fileHandleForReading, from: process)
            }
        } catch {
            try? out.fileHandleForWriting.close()
            try? err.fileHandleForWriting.close()
            box.status = 1
            done.leave()
        }
        done.notify(queue: .main) {
            guard let out = box.out, let err = box.err else { exited(1); return }
            if !out.isEmpty { stdout(out) }
            if !err.isEmpty { stderr(err) }
            exited(box.status)
        }
        return Handle(process)
    }

    // Browser helpers can inherit a writer. After the command exits, drain queued bytes
    // without waiting for EOF from a separate process that may outlive setup.
    private static func readOutput(_ reader: FileHandle, from process: Process) -> Data? {
        defer { try? reader.close() }
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var data = Data()
        while true {
            let running = process.isRunning
            let available = poll(&descriptor, 1, running ? 100 : 0)
            if available < 0, errno == EINTR { continue }
            if available == 0, running { continue }
            guard available >= 0 else { return nil }
            if available == 0 { return data }
            let count = read(descriptor.fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return data }
            // Fail the step instead of parsing a truncated token or hostname.
            guard data.count + count <= 1_048_576 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

private final class OutputBox: @unchecked Sendable {
    var out: Data?
    var err: Data?
    var status: Int32 = 1
}

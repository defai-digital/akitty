import Foundation

protocol RemoteTunnel: AnyObject {
    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (Int32) -> Void)
    func stop()
    func stopForTermination()
}

enum RemoteTunnelError: Error, Equatable, LocalizedError {
    static let notInstalledMessage = "cloudflared is not installed"

    case notInstalled
    case timedOut
    case exited(Int32)
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: return Self.notInstalledMessage
        case .timedOut: return "cloudflared did not report a tunnel URL in time"
        case .exited(let status): return "cloudflared exited with status \(status)"
        case .launchFailed(let message): return "cloudflared could not start: \(message)"
        }
    }
}

/// Runs `cloudflared tunnel --url http://127.0.0.1:<port>` with a throwaway HOME/TMPDIR and
/// parses the first quick-tunnel hostname from combined stdout/stderr. Output is never logged
/// because a future cloudflared version could print something sensitive there.
final class CloudflaredTunnel: RemoteTunnel, @unchecked Sendable {
    private static let startupTimeout: TimeInterval = 20
    private static let partialLineLimit = 64 * 1024
    private static let killGrace: TimeInterval = 2

    private let queue = DispatchQueue(label: "com.defai.akitty.remote.cloudflared")
    private var process: Process?
    private var pipe: Pipe?
    private var directory: URL?
    private var lineBuffer: [UInt8] = []
    private var readyHandler: ((Result<URL, Error>) -> Void)?
    private var exitedHandler: ((Int32) -> Void)?
    private var delivered = false
    private var reportedURL = false
    private var exitedNotified = false
    private var stopped = false
    private var timeoutItem: DispatchWorkItem?
    private var killItem: DispatchWorkItem?

    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (Int32) -> Void) {
        queue.async { [weak self] in
            guard let self, self.process == nil, !self.stopped else { return }
            self.readyHandler = ready
            self.exitedHandler = exited
            let managedPath = CloudflaredInstaller.managedPath
            let binary = CloudflaredLocator.locate(pathEnvironment: ProcessInfo.processInfo.environment["PATH"],
                                                     managedPath: managedPath,
                                                     isExecutable: { FileManager.default.isExecutableFile(atPath: $0) })
            guard let binary else {
                self.deliver(.failure(RemoteTunnelError.notInstalled))
                return
            }
            if binary == managedPath, !CloudflaredInstaller.isCloudflareSigned(binary) {
                self.deliver(.failure(RemoteTunnelError.launchFailed("cloudflared failed its signature check")))
                return
            }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("akitty-cloudflared-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            } catch {
                self.deliver(.failure(RemoteTunnelError.launchFailed("temporary directory")))
                return
            }
            self.directory = directory
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["tunnel", "--no-autoupdate", "--grace-period", "1s", "--url", "http://127.0.0.1:\(port)"]
            process.environment = ["HOME": directory.path, "TMPDIR": directory.path, "PATH": "/usr/bin:/bin"]
            process.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.terminationHandler = { [weak self] finished in
                self?.queue.async { self?.processTerminated(status: finished.terminationStatus) }
            }
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard let self else { return }
                if data.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    self.queue.async { self.consume(data) }
                }
            }
            self.process = process
            self.pipe = pipe
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, !self.reportedURL, !self.stopped else { return }
                self.deliver(.failure(RemoteTunnelError.timedOut))
                self.stopOnQueue()
            }
            self.timeoutItem = timeout
            self.queue.asyncAfter(deadline: .now() + Self.startupTimeout, execute: timeout)
            do {
                try process.run()
            } catch {
                self.deliver(.failure(RemoteTunnelError.launchFailed(error.localizedDescription)))
                self.stopOnQueue()
            }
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
            exitedHandler = nil
            timeoutItem?.cancel()
            timeoutItem = nil
            killItem?.cancel()
            killItem = nil
            pipe?.fileHandleForReading.readabilityHandler = nil
            let target = process
            let directoryToRemove = directory
            process = nil
            directory = nil
            return (target, directoryToRemove)
        }
        if let target, target.isRunning {
            target.terminate()
            let deadline = Date().addingTimeInterval(1.0)
            while target.isRunning, Date() < deadline {
                usleep(10_000)
            }
            if target.isRunning {
                kill(target.processIdentifier, SIGKILL)
            }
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
            if !reportedURL, let url = CloudflaredLocator.tunnelURL(in: String(decoding: line, as: UTF8.self)) {
                reportedURL = true
                timeoutItem?.cancel()
                timeoutItem = nil
                deliver(.success(url))
            }
        }
        if lineBuffer.count > Self.partialLineLimit {
            lineBuffer.removeFirst(lineBuffer.count - Self.partialLineLimit)
        }
    }

    private func processTerminated(status: Int32) {
        if !stopped {
            if !reportedURL {
                deliver(.failure(RemoteTunnelError.exited(status)))
            } else {
                notifyExited(status)
            }
        }
        timeoutItem?.cancel()
        timeoutItem = nil
        killItem?.cancel()
        killItem = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        cleanupDirectory()
        process = nil
    }

    private func deliver(_ result: Result<URL, Error>) {
        guard !delivered else { return }
        delivered = true
        let handler = readyHandler
        readyHandler = nil
        handler?(result)
    }

    private func notifyExited(_ status: Int32) {
        guard !exitedNotified else { return }
        exitedNotified = true
        let handler = exitedHandler
        exitedHandler = nil
        handler?(status)
    }

    private func stopOnQueue() {
        if stopped { return }
        stopped = true
        exitedHandler = nil
        timeoutItem?.cancel()
        timeoutItem = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        cleanupDirectory()
        guard let process else { return }
        if process.isRunning {
            process.terminate()
            let item = DispatchWorkItem { [process] in
                guard process.isRunning else { return }
                kill(process.processIdentifier, SIGKILL)
            }
            killItem = item
            queue.asyncAfter(deadline: .now() + Self.killGrace, execute: item)
        } else {
            self.process = nil
        }
    }

    private func cleanupDirectory() {
        guard let directory else { return }
        self.directory = nil
        try? FileManager.default.removeItem(at: directory)
    }
}

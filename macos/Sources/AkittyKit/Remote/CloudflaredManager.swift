import Combine
import Darwin
import Foundation

/// Finds, identifies, downloads and removes cloudflared. Settings and the Remote Control panel
/// share one download at a time, and the managed folder is only removed while no share uses it.
@MainActor final class CloudflaredManager: ObservableObject {
    typealias VersionReader = (_ path: String, _ completion: @escaping (String?) -> Void) -> Void
    typealias InstallCompletion = (Result<String, CloudflaredInstallError>) -> Void

    struct Installation: Equatable {
        enum Source: Equatable {
            case homebrew, path, managed
        }

        let path: String
        let source: Source
        var version: String?
    }

    enum DownloadState: Equatable {
        case idle
        case downloading(progress: Double)
        case failed(message: String)
    }

    enum RemovalError: Error, Equatable, LocalizedError {
        case downloadInProgress
        case inUse
        case filesystem(String)

        var errorDescription: String? {
            switch self {
            case .downloadInProgress:
                return "cloudflared is still downloading. Wait for it to finish before removing the downloaded copy."
            case .inUse:
                return "Remote Control is using the downloaded cloudflared. Stop sharing before removing it."
            case .filesystem(let message):
                return "Could not remove the downloaded cloudflared copy: \(message)"
            }
        }
    }

    static let shared = CloudflaredManager()

    @Published private(set) var installation: Installation?
    @Published private(set) var download: DownloadState = .idle
    /// True while any version folder under AkiTTY's cloudflared directory has a binary, even an old
    /// version or one that a Homebrew copy takes precedence over.
    @Published private(set) var hasManagedCopy: Bool

    /// The cloudflared path the active share was started with, or nil without a share. The app's
    /// controller wires this in its init. Locating again would miss a copy installed since then.
    var pathInUse: () -> String?

    let managedPath: String
    private let pathEnvironment: () -> String?
    private let isExecutable: (String) -> Bool
    private let versionReader: VersionReader
    private let installerFactory: () -> CloudflaredInstaller

    private var versionGeneration = 0
    private var installWaiters: [InstallCompletion] = []
    private var installing = false

    init(pathEnvironment: @escaping () -> String? = { ProcessInfo.processInfo.environment["PATH"] },
         managedPath: String = CloudflaredInstaller.managedPath,
         isExecutable: @escaping (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
         versionReader: @escaping VersionReader = { path, completion in
             CloudflaredManager.readVersion(of: path, completion: completion)
         },
         installerFactory: (() -> CloudflaredInstaller)? = nil,
         pathInUse: @escaping () -> String? = { nil }) {
        self.pathEnvironment = pathEnvironment
        self.managedPath = managedPath
        self.isExecutable = isExecutable
        self.versionReader = versionReader
        // A custom managed path must also be where the installer writes.
        self.installerFactory = installerFactory ?? { CloudflaredInstaller(managedPath: managedPath) }
        self.pathInUse = pathInUse
        self.hasManagedCopy = Self.managedCopyExists(in: Self.managedDirectory(for: managedPath))
    }

    var isDownloading: Bool { installing }

    /// The folder AkiTTY owns: the parent of the version directory (`.../Akitty/cloudflared`).
    var managedDirectoryURL: URL { Self.managedDirectory(for: managedPath) }

    static func managedDirectory(for managedPath: String) -> URL {
        URL(fileURLWithPath: managedPath).deletingLastPathComponent().deletingLastPathComponent()
    }

    /// True when the pinned binary at the managed path can be executed.
    var hasCurrentManagedCopy: Bool {
        var info = stat()
        guard lstat(managedPath, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG && isExecutable(managedPath)
    }

    /// True while the active share runs any version stored in the managed folder.
    var isManagedCopyInUse: Bool {
        guard let path = pathInUse() else { return false }
        let runningBinary = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let managedDirectory = managedDirectoryURL.resolvingSymlinksInPath()
        return runningBinary.pathComponents.starts(with: managedDirectory.pathComponents)
    }

    /// Re-locates cloudflared with the PATH the tunnel uses and reads its version.
    func refresh() {
        versionGeneration += 1
        let generation = versionGeneration
        hasManagedCopy = Self.managedCopyExists(in: managedDirectoryURL)
        guard let path = locate() else {
            installation = nil
            return
        }
        let source = Self.source(for: path, managedPath: managedPath)
        // Keep the known version of the same path until the new reading arrives.
        let known = installation?.path == path ? installation?.version : nil
        installation = Installation(path: path, source: source,
                                    version: source == .managed ? CloudflaredRelease.pinned.version : known)
        // Managed copies are the exact pinned build, so no subprocess is needed.
        guard source != .managed else { return }
        versionReader(path) { [weak self] version in
            Task { @MainActor in
                guard let self, self.versionGeneration == generation,
                      self.installation?.path == path else { return }
                self.installation?.version = version
            }
        }
    }

    /// Starts the pinned download, or joins the one already running. Progress is published through
    /// `download`, and every caller that joined gets the same completion.
    func install(completion: @escaping InstallCompletion) {
        installWaiters.append(completion)
        guard !installing else { return }
        installing = true
        download = .downloading(progress: 0)
        let installer = installerFactory()
        installer.install(progress: { [weak self] value in
            guard let self, self.installing else { return }
            self.download = .downloading(progress: min(max(value, 0), 1))
        }, completion: { [weak self] result in
            self?.finishInstall(result)
        })
    }

    /// Removes everything inside AkiTTY's cloudflared folder, including older downloaded versions.
    /// Symlinks are unlinked, never followed, and nothing outside the folder is touched.
    func removeManagedCopy() throws {
        if installing { throw RemovalError.downloadInProgress }
        if isManagedCopyInUse { throw RemovalError.inUse }
        let directory = managedDirectoryURL
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            if errno == ENOENT {
                refresh()
                return
            }
            throw RemovalError.filesystem("the folder could not be read.")
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw RemovalError.filesystem("the managed cloudflared path is not a folder.")
        }
        // Earlier entries may have been removed before an error on a later entry.
        defer { refresh() }
        do {
            let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for child in children { try removeItem(at: child) }
        } catch let error as RemovalError {
            throw error
        } catch {
            throw RemovalError.filesystem(error.localizedDescription)
        }
    }

    // MARK: Source

    static func source(for path: String, managedPath: String) -> Installation.Source {
        if path == managedPath { return .managed }
        if path.hasPrefix("/opt/homebrew/") { return .homebrew }
        // Homebrew's /usr/local/bin link points into a Cellar directory.
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        if resolved.pathComponents.contains("Cellar") { return .homebrew }
        return .path
    }

    /// The path the tunnel would launch now.
    func locate() -> String? {
        CloudflaredLocator.locate(pathEnvironment: pathEnvironment(), managedPath: managedPath,
                                  isExecutable: isExecutable)
    }

    // MARK: Version

    /// Parses the version from `<path> --version` output, such as `cloudflared version 2026.12.2 (built ...)`.
    nonisolated static func parseVersion(from output: String) -> String? {
        let pattern = #"\b[0-9]+(?:\.[0-9]+)+\b"#
        guard let range = output.range(of: pattern, options: .regularExpression) else { return nil }
        return String(output[range])
    }

    /// Runs `<path> --version` off the main thread with a minimal environment and bounded output.
    /// A child still running at the timeout is terminated, and the completion always runs on main.
    nonisolated static func readVersion(of path: String, timeout: TimeInterval = 5,
                                       completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let version = runVersion(of: path, timeout: timeout)
            DispatchQueue.main.async { completion(version) }
        }
    }

    private nonisolated static func runVersion(of path: String, timeout: TimeInterval) -> String? {
        guard timeout.isFinite, timeout > 0 else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["--version"]
        // Only what a local binary needs; nothing else from AkiTTY's environment.
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        let reader = output.fileHandleForReading
        defer { try? reader.close() }
        let flags = fcntl(reader.fileDescriptor, F_GETFL)
        guard flags >= 0, fcntl(reader.fileDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }
        do {
            try process.run()
        } catch {
            return nil
        }
        try? output.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let limit = 4096
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        var timedOut = false
        while data.count < limit {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                timedOut = true
                break
            }
            let running = process.isRunning
            let count = read(reader.fileDescriptor, &buffer, min(buffer.count, limit - data.count))
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
                continue
            }
            if count < 0 && errno == EINTR { continue }
            if count == 0 || errno == EAGAIN || errno == EWOULDBLOCK {
                if !running { break }
                usleep(20_000)
                continue
            }
            timedOut = true
            break
        }
        if timedOut || process.isRunning {
            if process.isRunning {
                process.terminate()
                let grace = ProcessInfo.processInfo.systemUptime + 0.5
                while process.isRunning && ProcessInfo.processInfo.systemUptime < grace {
                    usleep(10_000)
                }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
            }
            return nil
        }
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        return parseVersion(from: String(decoding: data, as: UTF8.self))
    }

    // MARK: Files

    private func finishInstall(_ result: Result<String, CloudflaredInstallError>) {
        guard installing else { return }
        installing = false
        refresh()
        switch result {
        case .success:
            download = .idle
        case .failure(let error):
            download = .failed(message: error.errorDescription ?? "Could not install cloudflared.")
        }
        let waiters = installWaiters
        installWaiters.removeAll()
        for waiter in waiters { waiter(result) }
    }

    private func removeItem(at url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return }
            throw RemovalError.filesystem("could not read \(url.lastPathComponent).")
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            let children: [URL]
            do {
                children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            } catch {
                throw RemovalError.filesystem(error.localizedDescription)
            }
            for child in children { try removeItem(at: child) }
            if rmdir(url.path) != 0 {
                throw RemovalError.filesystem("could not remove \(url.lastPathComponent).")
            }
        default:
            // unlink also removes symlinks themselves without touching their target.
            if unlink(url.path) != 0 {
                throw RemovalError.filesystem("could not remove \(url.lastPathComponent).")
            }
        }
    }

    private static func managedCopyExists(in directory: URL) -> Bool {
        var root = stat()
        // A symlinked managed folder is not followed; removals refuse it instead.
        guard lstat(directory.path, &root) == 0, (root.st_mode & S_IFMT) == S_IFDIR else { return false }
        guard let children = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return false
        }
        for child in children {
            var info = stat()
            guard lstat(child.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            var binary = stat()
            if lstat(child.appendingPathComponent("cloudflared").path, &binary) == 0,
               (binary.st_mode & S_IFMT) == S_IFREG { return true }
        }
        return false
    }
}

import CryptoKit
import Darwin
import Foundation
import Security

/// One pinned cloudflared release. Version, URL, size and SHA-256 are fixed in the app;
/// nothing is taken from the network or the user's environment.
struct CloudflaredRelease: Equatable {
    let version: String
    let url: URL
    let sha256: String
    let size: Int64
}

extension CloudflaredRelease {
    private static let version = "2026.12.2"

    static let pinned: CloudflaredRelease = {
        let base = "https://github.com/cloudflare/cloudflared/releases/download/\(version)/"
        #if arch(arm64)
        return CloudflaredRelease(version: version,
                                  url: URL(string: base + "cloudflared-darwin-arm64.tgz")!,
                                  sha256: "9a01239dc2fbdb1af4b7ea7230db612069ae2e6a2ca4466ee70e18b04b7156e3",
                                  size: 20_120_113)
        #elseif arch(x86_64)
        return CloudflaredRelease(version: version,
                                  url: URL(string: base + "cloudflared-darwin-amd64.tgz")!,
                                  sha256: "f64432dc7b116f78f70853900cc2bb2fd8bc2d9b38acd704b23dcdce2cacfa97",
                                  size: 22_082_726)
        #else
        fatalError("cloudflared is only pinned for arm64 and x86_64")
        #endif
    }()
}

enum CloudflaredInstallError: Error, Equatable, LocalizedError {
    case download(String)
    case checksumMismatch
    case badArchive
    case badSignature
    case filesystem(String)

    var errorDescription: String? {
        switch self {
        case .download(let message):
            return "Could not download cloudflared: \(message)"
        case .checksumMismatch:
            return "The cloudflared download is damaged or does not match the pinned release."
        case .badArchive:
            return "The cloudflared download is not a valid archive."
        case .badSignature:
            return "The cloudflared download failed its Cloudflare signature check."
        case .filesystem(let message):
            return "Could not install cloudflared: \(message)"
        }
    }
}

/// Downloads, verifies and installs the pinned cloudflared build without touching any
/// Homebrew or PATH installation. Every failure removes temporary files and leaves an
/// existing managed binary untouched.
final class CloudflaredInstaller: @unchecked Sendable {
    typealias Fetch = (URL, @escaping (Result<URL, Error>) -> Void) -> Void

    static let maxDownloadBytes: Int64 = 64 * 1024 * 1024
    private static let checksumChunkSize = 1024 * 1024

    private let release: CloudflaredRelease
    private let managedPath: String
    private let fetch: Fetch
    private let verifySignature: (String) -> Bool
    private let queue = DispatchQueue(label: "com.defai.akitty.remote.cloudflared-installer")

    init(release: CloudflaredRelease = .pinned,
         managedPath: String = CloudflaredInstaller.managedPath,
         fetch: @escaping Fetch = CloudflaredInstaller.download,
         verifySignature: @escaping (String) -> Bool = CloudflaredInstaller.isCloudflareSigned) {
        self.release = release
        self.managedPath = managedPath
        self.fetch = fetch
        self.verifySignature = verifySignature
    }

    /// `~/Library/Application Support/Akitty/cloudflared/<version>/cloudflared`.
    static var managedPath: String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent("Akitty", isDirectory: true)
            .appendingPathComponent("cloudflared", isDirectory: true)
            .appendingPathComponent(CloudflaredRelease.pinned.version, isDirectory: true)
            .appendingPathComponent("cloudflared").path
    }

    /// Runs the install on a private queue and reports progress and the final result on the main queue.
    func install(progress: @escaping (Double) -> Void,
                 completion: @escaping (Result<String, CloudflaredInstallError>) -> Void) {
        queue.async { [self] in
            let workDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("akitty-cloudflared-install-\(UUID().uuidString)", isDirectory: true)
            do {
                try createPrivateDirectory(workDirectory)
            } catch {
                deliver(.failure(.filesystem("Could not create a temporary directory.")), to: completion)
                return
            }
            report(0.05, to: progress)
            fetch(release.url) { [self] result in
                queue.async { [self] in
                    let outcome = self.process(fetchResult: result, workDirectory: workDirectory, progress: progress)
                    try? FileManager.default.removeItem(at: workDirectory)
                    self.deliver(outcome, to: completion)
                }
            }
        }
    }

    /// `true` only when `path` is signed with Cloudflare's Developer ID and has the
    /// `cloudflared` identifier. Homebrew builds are signed differently, so this check is
    /// only required for the app-managed download.
    static func isCloudflareSigned(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path) as CFURL
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url, [], &staticCode) == errSecSuccess,
              let staticCode else { return false }
        let requirementText = "identifier \"cloudflared\" and anchor apple generic and certificate leaf[subject.OU] = \"68WVV388M8\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures))
        return SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess
    }

    // MARK: Download

    /// Default fetcher: a URLSession download task that follows redirects, rejects any server
    /// response other than HTTP 200, and cancels downloads that exceed `maxDownloadBytes`.
    static func download(_ url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("akitty-cloudflared-download-\(UUID().uuidString).tgz")
        let delegate = CloudflaredDownloadDelegate(maxBytes: maxDownloadBytes,
                                                   destination: destination,
                                                   completion: completion)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        session.downloadTask(with: url).resume()
    }

    // MARK: Install pipeline

    private func process(fetchResult: Result<URL, Error>, workDirectory: URL,
                         progress: @escaping (Double) -> Void) -> Result<String, CloudflaredInstallError> {
        let downloaded: URL
        switch fetchResult {
        case .failure(let error):
            if let installError = error as? CloudflaredInstallError { return .failure(installError) }
            return .failure(.download(error.localizedDescription))
        case .success(let url):
            downloaded = url
        }
        defer { try? FileManager.default.removeItem(at: downloaded) }

        let archive = workDirectory.appendingPathComponent("cloudflared.tgz")
        do {
            try moveReplacing(from: downloaded, to: archive)
        } catch {
            return .failure(.filesystem("Could not prepare the download."))
        }
        guard let size = fileSize(at: archive), size == release.size,
              let digest = sha256Hex(of: archive), digest == release.sha256.lowercased() else {
            return .failure(.checksumMismatch)
        }
        report(0.65, to: progress)
        guard archiveEntries(at: archive) == ["cloudflared"] else {
            return .failure(.badArchive)
        }
        let extractDirectory = workDirectory.appendingPathComponent("extract", isDirectory: true)
        do {
            try createPrivateDirectory(extractDirectory)
        } catch {
            return .failure(.filesystem("Could not create a temporary directory."))
        }
        guard extract(archive: archive, into: extractDirectory) else {
            return .failure(.badArchive)
        }
        let extracted = extractDirectory.appendingPathComponent("cloudflared")
        guard isRegularFile(atPath: extracted.path) else {
            return .failure(.badArchive)
        }
        guard verifySignature(extracted.path) else {
            return .failure(.badSignature)
        }
        guard chmod(extracted.path, 0o755) == 0 else {
            return .failure(.filesystem("Could not set permissions."))
        }
        report(0.9, to: progress)
        do {
            try installAtomically(extracted: extracted)
        } catch {
            return .failure(.filesystem("Could not install the binary."))
        }
        report(1.0, to: progress)
        return .success(managedPath)
    }

    private func archiveEntries(at archive: URL) -> [String]? {
        guard let output = runTar(["-tzf", archive.path]) else { return nil }
        return output.split(whereSeparator: \.isNewline).map(String.init)
    }

    private func extract(archive: URL, into directory: URL) -> Bool {
        runTar(["-xzf", archive.path, "-C", directory.path, "cloudflared"]) != nil
    }

    private func runTar(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func fileSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    private func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: Self.checksumChunkSize), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", Int($0)) }.joined()
    }

    private func isRegularFile(atPath path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    private func moveReplacing(from source: URL, to destination: URL) throws {
        guard source != destination else { return }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: source, to: destination)
    }

    private func installAtomically(extracted: URL) throws {
        let destination = URL(fileURLWithPath: managedPath)
        let directory = destination.deletingLastPathComponent()
        try createPrivateDirectory(directory)
        let staging = directory.appendingPathComponent(".cloudflared-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: extracted, to: staging)
            guard rename(staging.path, destination.path) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            guard chmod(destination.path, 0o755) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// Creates any missing directory components with mode 0700.
    private func createPrivateDirectory(_ directory: URL) throws {
        let fileManager = FileManager.default
        var missing: [URL] = []
        var current = directory.standardizedFileURL
        while !fileManager.fileExists(atPath: current.path) {
            missing.append(current)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        for url in missing.reversed() {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    private func report(_ value: Double, to progress: @escaping (Double) -> Void) {
        DispatchQueue.main.async { progress(value) }
    }

    private func deliver(_ result: Result<String, CloudflaredInstallError>,
                         to completion: @escaping (Result<String, CloudflaredInstallError>) -> Void) {
        DispatchQueue.main.async { completion(result) }
    }
}

private final class CloudflaredDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let maxBytes: Int64
    private let destination: URL
    private let completion: (Result<URL, Error>) -> Void
    private let lock = NSLock()
    private var exceeded = false
    private var finished = false

    init(maxBytes: Int64, destination: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        self.maxBytes = maxBytes
        self.destination = destination
        self.completion = completion
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > maxBytes || totalBytesWritten > maxBytes {
            lock.lock()
            exceeded = true
            lock.unlock()
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else {
            try? FileManager.default.removeItem(at: location)
            finish(.failure(CloudflaredInstallError.download("The server returned an unexpected response.")), session: session)
            return
        }
        if response.expectedContentLength > maxBytes {
            try? FileManager.default.removeItem(at: location)
            finish(.failure(CloudflaredInstallError.download("The download is larger than expected.")), session: session)
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(destination), session: session)
        } catch {
            finish(.failure(CloudflaredInstallError.download(error.localizedDescription)), session: session)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let alreadyFinished = finished
        let wasExceeded = exceeded
        lock.unlock()
        if alreadyFinished { return }
        if wasExceeded {
            finish(.failure(CloudflaredInstallError.download("The download is larger than expected.")), session: session)
        } else if let error {
            finish(.failure(CloudflaredInstallError.download(error.localizedDescription)), session: session)
        } else {
            finish(.failure(CloudflaredInstallError.download("The download did not complete.")), session: session)
        }
    }

    private func finish(_ result: Result<URL, CloudflaredInstallError>, session: URLSession) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        session.finishTasksAndInvalidate()
        completion(result.mapError { $0 as Error })
    }
}

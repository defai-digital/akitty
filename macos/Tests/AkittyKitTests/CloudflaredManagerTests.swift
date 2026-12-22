import CryptoKit
import Darwin
import XCTest
@testable import AkittyKit

private final class FetchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ((Result<URL, Error>) -> Void)?
    private var count = 0
    var onStart: (() -> Void)?

    func store(_ completion: @escaping (Result<URL, Error>) -> Void) {
        lock.lock()
        count += 1
        stored = completion
        lock.unlock()
        onStart?()
    }

    var fetchCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func complete(with archive: URL, root: URL, fail error: CloudflaredInstallError? = nil) {
        lock.lock()
        let completion = stored
        stored = nil
        lock.unlock()
        if let error {
            completion?(.failure(error))
            return
        }
        let copy = root.appendingPathComponent("download-\(UUID().uuidString).tgz")
        do {
            try FileManager.default.copyItem(at: archive, to: copy)
            completion?(.success(copy))
        } catch {
            completion?(.failure(error))
        }
    }
}

@MainActor final class CloudflaredManagerTests: XCTestCase {
    private let fakeScript = Data("#!/bin/sh\necho fake-cloudflared\n".utf8)

    // MARK: Fixtures

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("akitty-cloudflared-manager-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func writeExecutable(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func managedPath(in root: URL) -> URL {
        root.appendingPathComponent("Akitty/cloudflared/\(CloudflaredRelease.pinned.version)/cloudflared")
    }

    @discardableResult
    private func runTar(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: errorData, as: UTF8.self))
        return String(decoding: data, as: UTF8.self)
    }

    private func makeStandardArchive(root: URL) throws -> URL {
        let payload = root.appendingPathComponent("payload", isDirectory: true)
        try writeExecutable(fakeScript, to: payload.appendingPathComponent("cloudflared"))
        let archive = root.appendingPathComponent("fixture.tgz")
        try runTar(["-czf", archive.path, "-C", payload.path, "cloudflared"])
        return archive
    }

    private func makeRelease(archive: URL, version: String = CloudflaredRelease.pinned.version) throws -> CloudflaredRelease {
        let data = try Data(contentsOf: archive)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", Int($0)) }.joined()
        return CloudflaredRelease(version: version,
                                  url: URL(string: "https://example.invalid/cloudflared-\(version).tgz")!,
                                  sha256: digest, size: Int64(data.count))
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, timeout: TimeInterval = 2) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: Source detection

    func testSourceDetectionOrderHomebrewThenPathThenManaged() throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        try writeExecutable(fakeScript, to: managed)
        let custom = "/tmp/akitty-custom-path/bin/cloudflared"
        var versionRequests: [String] = []
        let versionReader: CloudflaredManager.VersionReader = { path, completion in
            versionRequests.append(path)
            completion("2026.1.2")
        }

        var executables: Set<String> = ["/opt/homebrew/bin/cloudflared", custom, managed.path]
        let manager = CloudflaredManager(pathEnvironment: { "/tmp/akitty-custom-path/bin" },
                                         managedPath: managed.path,
                                         isExecutable: { executables.contains($0) },
                                         versionReader: versionReader)
        manager.refresh()
        XCTAssertEqual(manager.installation?.path, "/opt/homebrew/bin/cloudflared")
        XCTAssertEqual(manager.installation?.source, .homebrew)
        XCTAssertEqual(versionRequests, ["/opt/homebrew/bin/cloudflared"])

        executables = [custom, managed.path]
        manager.refresh()
        XCTAssertEqual(manager.installation?.path, custom)
        XCTAssertEqual(manager.installation?.source, .path)
        XCTAssertEqual(versionRequests.last, custom)

        executables = [managed.path]
        manager.refresh()
        XCTAssertEqual(manager.installation?.path, managed.path)
        XCTAssertEqual(manager.installation?.source, .managed)
        XCTAssertEqual(manager.installation?.version, CloudflaredRelease.pinned.version,
                       "managed copies use the pinned version without running a subprocess")
        XCTAssertFalse(versionRequests.contains(managed.path))
    }

    func testSourceDetectionRecognizesHomebrewCellarSymlink() throws {
        let root = try makeRoot()
        let cellar = root.appendingPathComponent("prefix/Cellar/cloudflared/2026.12.2/bin/cloudflared")
        try writeExecutable(fakeScript, to: cellar)
        let linkDirectory = root.appendingPathComponent("prefix/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: linkDirectory, withIntermediateDirectories: true)
        let link = linkDirectory.appendingPathComponent("cloudflared")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: cellar.path)
        let managed = managedPath(in: root)

        let homebrewManager = CloudflaredManager(pathEnvironment: { linkDirectory.path },
                                                 managedPath: managed.path,
                                                 isExecutable: { $0.hasPrefix(root.path) && FileManager.default.isExecutableFile(atPath: $0) },
                                                 versionReader: { _, completion in completion(nil) })
        homebrewManager.refresh()
        XCTAssertEqual(homebrewManager.installation?.path, link.path,
                       "the user-facing symlink path is kept for display")
        XCTAssertEqual(homebrewManager.installation?.source, .homebrew)

        // A standalone binary on PATH that is not under /opt/homebrew or a Cellar is reported as PATH.
        let plainDirectory = root.appendingPathComponent("plain/bin", isDirectory: true)
        let plain = plainDirectory.appendingPathComponent("cloudflared")
        let plainRoot = root.appendingPathComponent("plain-other", isDirectory: true)
        try writeExecutable(fakeScript, to: plainRoot.appendingPathComponent("bin/cloudflared"))
        try FileManager.default.createDirectory(at: plainDirectory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: plainRoot.appendingPathComponent("bin/cloudflared"), to: plain)
        let pathManager = CloudflaredManager(pathEnvironment: { plainDirectory.path },
                                             managedPath: managed.path,
                                             isExecutable: { $0 == plain.path },
                                             versionReader: { _, completion in completion(nil) })
        pathManager.refresh()
        XCTAssertEqual(pathManager.installation?.path, plain.path)
        XCTAssertEqual(pathManager.installation?.source, .path)
    }

    // MARK: Version

    func testVersionParsing() {
        XCTAssertEqual(CloudflaredManager.parseVersion(from: "cloudflared version 2026.12.2 (built 2025-12-01-0000 UTC)"),
                       "2026.12.2")
        XCTAssertEqual(CloudflaredManager.parseVersion(from: "cloudflared version 2024.8.3\n"), "2024.8.3")
        XCTAssertNil(CloudflaredManager.parseVersion(from: "cloudflared version dev"))
        XCTAssertNil(CloudflaredManager.parseVersion(from: "cloudflared"))
        XCTAssertNil(CloudflaredManager.parseVersion(from: ""))
    }

    func testVersionReaderRunsBinaryAndParsesOutput() async throws {
        let root = try makeRoot()
        let script = root.appendingPathComponent("cloudflared")
        try writeExecutable(Data("#!/bin/sh\necho 'cloudflared version 2026.12.2 (built test)'\n".utf8), to: script)
        let finished = expectation(description: "version finished")
        var value: String? = "unset"
        CloudflaredManager.readVersion(of: script.path, timeout: 5) { version in
            value = version
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(value, "2026.12.2")
    }

    func testVersionReaderTimesOutAndTerminatesChild() async throws {
        let root = try makeRoot()
        let pidFile = root.appendingPathComponent("pid")
        let script = root.appendingPathComponent("slow")
        let body = "#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec /bin/sleep 30\n"
        try writeExecutable(Data(body.utf8), to: script)
        let finished = expectation(description: "timeout finished")
        var value: String? = "unset"
        let started = Date()
        CloudflaredManager.readVersion(of: script.path, timeout: 0.3) { version in
            value = version
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertNil(value)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "the timeout must not wait for the child")
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(Int32(text))
        var alive = true
        for _ in 0..<50 {
            if kill(pid, 0) != 0 {
                alive = false
                break
            }
            usleep(10_000)
        }
        XCTAssertFalse(alive, "a timed-out cloudflared process must be terminated")
    }

    func testLateVersionResultForOldPathIsIgnored() async throws {
        let root = try makeRoot()
        let first = root.appendingPathComponent("one/cloudflared")
        let second = root.appendingPathComponent("two/cloudflared")
        let managed = managedPath(in: root)
        var executables: Set<String> = [first.path]
        var pending: [String: (String?) -> Void] = [:]
        var requested: [String] = []
        let manager = CloudflaredManager(pathEnvironment: { "\(root.path)/one:\(root.path)/two" },
                                         managedPath: managed.path,
                                         isExecutable: { executables.contains($0) },
                                         versionReader: { path, completion in
            requested.append(path)
            pending[path] = completion
        })
        manager.refresh()
        XCTAssertEqual(manager.installation?.path, first.path)
        XCTAssertEqual(requested, [first.path])
        let firstCompletion = try XCTUnwrap(pending[first.path])

        executables = [second.path]
        manager.refresh()
        XCTAssertEqual(manager.installation?.path, second.path)
        XCTAssertNil(manager.installation?.version)

        firstCompletion("1.2.3")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(manager.installation?.path, second.path)
        XCTAssertNil(manager.installation?.version, "a late result for the old path must be ignored")

        let secondCompletion = try XCTUnwrap(pending[second.path])
        secondCompletion("4.5.6")
        await waitUntil { manager.installation?.version == "4.5.6" }
        XCTAssertEqual(manager.installation?.version, "4.5.6")
    }

    // MARK: Download sharing

    func testSecondCallerJoinsRunningDownloadAndBothSucceed() async throws {
        let root = try makeRoot()
        let archive = try makeStandardArchive(root: root)
        let release = try makeRelease(archive: archive)
        let managed = managedPath(in: root)
        let box = FetchBox()
        let started = expectation(description: "fetch started")
        box.onStart = { DispatchQueue.main.async { started.fulfill() } }
        let manager = CloudflaredManager(pathEnvironment: { nil },
                                         managedPath: managed.path,
                                         isExecutable: { $0 == managed.path },
                                         versionReader: { _, completion in completion("should-not-run") },
                                         installerFactory: {
            CloudflaredInstaller(release: release, managedPath: managed.path,
                                 fetch: { _, completion in box.store(completion) },
                                 verifySignature: { _ in true })
        })
        var progress: [Double] = []
        let cancellable = manager.$download.sink { state in
            if case .downloading(let value) = state { progress.append(value) }
        }
        defer { cancellable.cancel() }

        var first: Result<String, CloudflaredInstallError>?
        var second: Result<String, CloudflaredInstallError>?
        var finished = 0
        let bothFinished = expectation(description: "both callers finished")
        manager.install { result in
            first = result
            finished += 1
            if finished == 2 { bothFinished.fulfill() }
        }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(box.fetchCount, 1)
        XCTAssertTrue(manager.isDownloading)

        manager.install { result in
            second = result
            finished += 1
            if finished == 2 { bothFinished.fulfill() }
        }
        XCTAssertEqual(box.fetchCount, 1, "a second caller joins the running download")
        XCTAssertTrue(manager.isDownloading)

        box.complete(with: archive, root: root)
        await fulfillment(of: [bothFinished], timeout: 15)
        guard let first, case .success(let firstPath) = first else {
            return XCTFail("first caller did not succeed: \(String(describing: first))")
        }
        guard let second, case .success(let secondPath) = second else {
            return XCTFail("second caller did not succeed: \(String(describing: second))")
        }
        XCTAssertEqual(firstPath, managed.path)
        XCTAssertEqual(secondPath, managed.path)
        XCTAssertEqual(manager.download, .idle)
        XCTAssertFalse(manager.isDownloading)
        XCTAssertEqual(manager.installation, CloudflaredManager.Installation(path: managed.path,
                                                                             source: .managed,
                                                                             version: CloudflaredRelease.pinned.version))
        XCTAssertTrue(manager.hasManagedCopy)
        XCTAssertTrue(manager.hasCurrentManagedCopy)
        XCTAssertEqual(progress.last ?? 0, 1.0, accuracy: 0.0001)
        XCTAssertEqual(progress.first ?? -1, 0, accuracy: 0.0001)
    }

    func testJoinedInstallFailureReachesEveryCallerAndReportsMessage() async throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        let box = FetchBox()
        let started = expectation(description: "fetch started")
        box.onStart = { DispatchQueue.main.async { started.fulfill() } }
        let manager = CloudflaredManager(pathEnvironment: { nil },
                                         managedPath: managed.path,
                                         isExecutable: { _ in false },
                                         versionReader: { _, completion in completion(nil) },
                                         installerFactory: {
            CloudflaredInstaller(release: CloudflaredRelease(version: CloudflaredRelease.pinned.version,
                                                             url: URL(string: "https://example.invalid/cloudflared.tgz")!,
                                                             sha256: String(repeating: "0", count: 64), size: 1),
                                 managedPath: managed.path,
                                 fetch: { _, completion in box.store(completion) },
                                 verifySignature: { _ in true })
        })
        let bothFinished = expectation(description: "both callers finished")
        var errors: [CloudflaredInstallError] = []
        for _ in 0..<2 {
            manager.install { result in
                if case .failure(let error) = result { errors.append(error) }
                if errors.count == 2 { bothFinished.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(box.fetchCount, 1)
        box.complete(with: root, root: root, fail: .download("offline"))
        await fulfillment(of: [bothFinished], timeout: 15)
        XCTAssertEqual(errors, [.download("offline"), .download("offline")])
        XCTAssertEqual(manager.download, .failed(message: CloudflaredInstallError.download("offline").errorDescription!))
        XCTAssertFalse(manager.isDownloading)
        XCTAssertFalse(manager.hasManagedCopy)
    }

    func testFailedDownloadRefreshesCopiesAddedDuringTheDownload() async throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        let box = FetchBox()
        let started = expectation(description: "fetch started")
        box.onStart = { DispatchQueue.main.async { started.fulfill() } }
        let manager = CloudflaredManager(pathEnvironment: { nil }, managedPath: managed.path,
                                         isExecutable: { $0 == managed.path && FileManager.default.isExecutableFile(atPath: $0) },
                                         installerFactory: {
            CloudflaredInstaller(managedPath: managed.path, fetch: { _, completion in box.store(completion) })
        })
        let finished = expectation(description: "download finished")
        manager.install { _ in finished.fulfill() }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertFalse(manager.hasManagedCopy)
        try writeExecutable(fakeScript, to: managed)
        box.complete(with: root, root: root, fail: .download("offline"))
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertTrue(manager.hasManagedCopy)
        XCTAssertEqual(manager.installation?.path, managed.path)
    }

    // MARK: Removal

    func testNonExecutableManagedCopyCanBeDownloadedAgain() throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        try writeExecutable(fakeScript, to: managed)
        let manager = CloudflaredManager(pathEnvironment: { nil }, managedPath: managed.path,
                                         isExecutable: { $0 == managed.path && FileManager.default.isExecutableFile(atPath: $0) })
        manager.refresh()
        XCTAssertEqual(manager.installation?.path, managed.path)
        XCTAssertTrue(manager.hasCurrentManagedCopy)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: managed.path)
        manager.refresh()
        XCTAssertNil(manager.installation)
        XCTAssertFalse(manager.hasCurrentManagedCopy, "Settings should offer a fresh download")
        XCTAssertTrue(manager.hasManagedCopy, "Settings should still offer removal")
    }

    func testRemoveManagedCopyRefusesAnOlderCopyInUseThroughPATH() throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        let support = managed.deletingLastPathComponent().deletingLastPathComponent()
        let older = support.appendingPathComponent("2024.1.0/cloudflared")
        try writeExecutable(fakeScript, to: older)
        let aliasDirectory = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: aliasDirectory, withIntermediateDirectories: true)
        let alias = aliasDirectory.appendingPathComponent("cloudflared")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: older)
        var runningPath: String? = alias.path
        let manager = CloudflaredManager(pathEnvironment: { aliasDirectory.path }, managedPath: managed.path,
                                         isExecutable: { $0 == alias.path && FileManager.default.isExecutableFile(atPath: $0) },
                                         versionReader: { _, completion in completion("2024.1.0") },
                                         pathsInUse: { runningPath.map { [$0] } ?? [] })
        manager.refresh()
        XCTAssertEqual(manager.installation?.path, alias.path)
        XCTAssertTrue(manager.isManagedCopyInUse)
        XCTAssertThrowsError(try manager.removeManagedCopy()) { error in
            XCTAssertEqual(error as? CloudflaredManager.RemovalError, .inUse)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: older.path))

        runningPath = nil
        try manager.removeManagedCopy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: older.path))
        XCTAssertNil(manager.installation)
    }

    func testRemovalFailureRefreshesTheInstallationAfterPartialRemoval() throws {
        let root = try makeRoot()
        let support = root.appendingPathComponent("Akitty/cloudflared")
        for version in ["2024.1.0", "2026.12.2"] {
            try writeExecutable(fakeScript, to: support.appendingPathComponent("\(version)/cloudflared"))
        }
        let folders = try FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)
        // Hold the binary in the second folder in place so removing it fails after the first is gone.
        let managed = folders[0].appendingPathComponent("cloudflared")
        let remaining = folders[1].appendingPathComponent("cloudflared")
        try XCTSkipIf(chflags(remaining.path, UInt32(UF_IMMUTABLE)) != 0, "File flags unavailable")
        defer { _ = chflags(remaining.path, 0) }
        let manager = CloudflaredManager(pathEnvironment: { nil }, managedPath: managed.path,
                                         isExecutable: { $0 == managed.path && FileManager.default.isExecutableFile(atPath: $0) })
        manager.refresh()
        XCTAssertEqual(manager.installation?.path, managed.path)

        XCTAssertThrowsError(try manager.removeManagedCopy())
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: remaining.path))
        XCTAssertNil(manager.installation)
        XCTAssertTrue(manager.hasManagedCopy)
    }

    func testRemoveManagedCopyRemovesOldVersionsAndKeepsOutsideFiles() throws {
        let root = try makeRoot()
        let support = root.appendingPathComponent("Akitty/cloudflared", isDirectory: true)
        let current = support.appendingPathComponent("\(CloudflaredRelease.pinned.version)/cloudflared")
        let old = support.appendingPathComponent("2024.1.0/cloudflared")
        try writeExecutable(fakeScript, to: current)
        try writeExecutable(fakeScript, to: old)
        try FileManager.default.createDirectory(at: support.appendingPathComponent("2024.1.0/extra"),
                                                withIntermediateDirectories: true)
        let sibling = root.appendingPathComponent("Akitty/keep.txt")
        let other = root.appendingPathComponent("outside.txt")
        try Data("keep".utf8).write(to: sibling)
        try Data("outside".utf8).write(to: other)

        let manager = CloudflaredManager(pathEnvironment: { nil },
                                         managedPath: current.path,
                                         isExecutable: { $0 == current.path && FileManager.default.isExecutableFile(atPath: $0) },
                                         versionReader: { _, completion in completion(nil) },
                                         pathsInUse: { [] })
        manager.refresh()
        XCTAssertEqual(manager.installation?.source, .managed)
        XCTAssertTrue(manager.hasManagedCopy)

        try manager.removeManagedCopy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: current.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: support.path),
                      "the managed cloudflared folder itself is kept")
        XCTAssertEqual(try String(contentsOf: sibling, encoding: .utf8), "keep")
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "outside")
        XCTAssertFalse(manager.hasManagedCopy)
        XCTAssertFalse(manager.hasCurrentManagedCopy)
        XCTAssertNil(manager.installation)
    }

    func testOldVersionOnlyCountsAsManagedCopyAndIsRemoved() throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        let support = managed.deletingLastPathComponent().deletingLastPathComponent()
        let old = support.appendingPathComponent("2023.1.0/cloudflared")
        try writeExecutable(fakeScript, to: old)
        let manager = CloudflaredManager(pathEnvironment: { nil },
                                         managedPath: managed.path,
                                         isExecutable: { _ in false },
                                         versionReader: { _, completion in completion(nil) })
        XCTAssertTrue(manager.hasManagedCopy, "an older downloaded version still counts as a managed copy")
        manager.refresh()
        XCTAssertNil(manager.installation)
        XCTAssertTrue(manager.hasManagedCopy)
        try manager.removeManagedCopy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(manager.hasManagedCopy)
    }

    func testHomebrewTakesPrecedenceButManagedCopyStillCountsAndCanBeRemoved() throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        try writeExecutable(fakeScript, to: managed)
        let manager = CloudflaredManager(pathEnvironment: { nil },
                                         managedPath: managed.path,
                                         isExecutable: { $0 == "/opt/homebrew/bin/cloudflared" || $0 == managed.path },
                                         versionReader: { _, completion in completion("2026.12.2") },
                                         pathsInUse: { ["/opt/homebrew/bin/cloudflared"] })
        manager.refresh()
        XCTAssertEqual(manager.installation?.path, "/opt/homebrew/bin/cloudflared")
        XCTAssertEqual(manager.installation?.source, .homebrew)
        XCTAssertTrue(manager.hasManagedCopy, "Homebrew taking precedence does not hide AkiTTY's managed copy")
        XCTAssertFalse(manager.isManagedCopyInUse, "the share is using Homebrew, not the managed copy")

        // The active share uses the Homebrew copy, so removing the managed copy is allowed.
        try manager.removeManagedCopy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        XCTAssertFalse(manager.hasManagedCopy)
    }

    func testRemoveManagedCopyDoesNotFollowSymlinks() throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        let support = managed.deletingLastPathComponent().deletingLastPathComponent()
        let oldDirectory = support.appendingPathComponent("2024.1.0", isDirectory: true)
        try writeExecutable(fakeScript, to: managed)
        try writeExecutable(fakeScript, to: oldDirectory.appendingPathComponent("cloudflared"))
        let outsideDirectory = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: true)
        let marker = outsideDirectory.appendingPathComponent("marker.txt")
        let outsideFile = root.appendingPathComponent("outside-file.txt")
        try Data("precious".utf8).write(to: marker)
        try Data("precious".utf8).write(to: outsideFile)
        let directoryLink = support.appendingPathComponent("link-dir")
        let fileLink = support.appendingPathComponent("link-file")
        let nestedLink = oldDirectory.appendingPathComponent("link-nested")
        try FileManager.default.createSymbolicLink(atPath: directoryLink.path, withDestinationPath: outsideDirectory.path)
        try FileManager.default.createSymbolicLink(atPath: fileLink.path, withDestinationPath: outsideFile.path)
        try FileManager.default.createSymbolicLink(atPath: nestedLink.path, withDestinationPath: outsideDirectory.path)

        let manager = CloudflaredManager(pathEnvironment: { nil },
                                         managedPath: managed.path,
                                         isExecutable: { $0 == managed.path },
                                         versionReader: { _, completion in completion(nil) })
        try manager.removeManagedCopy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directoryLink.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileLink.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nestedLink.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path),
                      "a symlink inside the managed folder must not remove its target")
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "precious")
        XCTAssertFalse(manager.hasManagedCopy)
    }

    func testRemoveManagedCopyRefusesSymlinkedManagedFolder() throws {
        let root = try makeRoot()
        let realDirectory = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: realDirectory, withIntermediateDirectories: true)
        let marker = realDirectory.appendingPathComponent("marker.txt")
        try Data("precious".utf8).write(to: marker)
        let container = root.appendingPathComponent("Akitty", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let support = container.appendingPathComponent("cloudflared")
        try FileManager.default.createSymbolicLink(atPath: support.path, withDestinationPath: realDirectory.path)
        let managed = support.appendingPathComponent("\(CloudflaredRelease.pinned.version)/cloudflared")
        let manager = CloudflaredManager(pathEnvironment: { nil },
                                         managedPath: managed.path,
                                         isExecutable: { _ in false },
                                         versionReader: { _, completion in completion(nil) })
        XCTAssertThrowsError(try manager.removeManagedCopy())
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "precious")
        XCTAssertTrue(FileManager.default.fileExists(atPath: support.path))
    }

    func testRemoveManagedCopyRefusesWhileShareUsesManagedCopy() throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        try writeExecutable(fakeScript, to: managed)
        var inUse = true, homebrew = false
        let manager = CloudflaredManager(pathEnvironment: { nil },
                                         managedPath: managed.path,
                                         isExecutable: { $0 == managed.path || (homebrew && $0 == "/opt/homebrew/bin/cloudflared") },
                                         versionReader: { _, completion in completion(nil) },
                                         pathsInUse: { inUse ? [managed.path] : [] })
        manager.refresh()
        XCTAssertTrue(manager.isManagedCopyInUse)
        XCTAssertThrowsError(try manager.removeManagedCopy()) { error in
            XCTAssertEqual(error as? CloudflaredManager.RemovalError, .inUse)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: managed.path))

        // Installing Homebrew's copy mid-share does not free the one the share is running.
        homebrew = true
        manager.refresh()
        XCTAssertEqual(manager.installation?.source, .homebrew)
        XCTAssertThrowsError(try manager.removeManagedCopy())

        inUse = false
        XCTAssertFalse(manager.isManagedCopyInUse)
        try manager.removeManagedCopy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
    }

    func testRemovingAnAlreadyMissingFolderClearsTheInstallation() throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        try writeExecutable(fakeScript, to: managed)
        let manager = CloudflaredManager(pathEnvironment: { nil }, managedPath: managed.path,
                                         isExecutable: { $0 == managed.path && FileManager.default.isExecutableFile(atPath: $0) })
        manager.refresh()
        XCTAssertNotNil(manager.installation)
        try FileManager.default.removeItem(at: manager.managedDirectoryURL)
        try manager.removeManagedCopy()
        XCTAssertNil(manager.installation)
        XCTAssertFalse(manager.hasManagedCopy)
    }

    func testRemoveManagedCopyRefusesWhileDownloading() async throws {
        let root = try makeRoot()
        let managed = managedPath(in: root)
        try writeExecutable(fakeScript, to: managed)
        let box = FetchBox()
        let started = expectation(description: "fetch started")
        box.onStart = { DispatchQueue.main.async { started.fulfill() } }
        let manager = CloudflaredManager(pathEnvironment: { nil },
                                         managedPath: managed.path,
                                         isExecutable: { $0 == managed.path },
                                         versionReader: { _, completion in completion(nil) },
                                         installerFactory: {
            CloudflaredInstaller(release: CloudflaredRelease(version: CloudflaredRelease.pinned.version,
                                                             url: URL(string: "https://example.invalid/cloudflared.tgz")!,
                                                             sha256: String(repeating: "0", count: 64), size: 1),
                                 managedPath: managed.path,
                                 fetch: { _, completion in box.store(completion) },
                                 verifySignature: { _ in true })
        })
        manager.refresh()
        manager.install { _ in }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertTrue(manager.isDownloading)
        XCTAssertThrowsError(try manager.removeManagedCopy()) { error in
            XCTAssertEqual(error as? CloudflaredManager.RemovalError, .downloadInProgress)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: managed.path))
        box.complete(with: root, root: root, fail: .download("offline"))
        await waitUntil { !manager.isDownloading }
        XCTAssertFalse(manager.isDownloading)
        try manager.removeManagedCopy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
    }

    // MARK: Help links

    func testHelpLinksUseReleaseTagAndFallBackToMain() {
        XCTAssertEqual(HelpLinks.remoteControl(version: "2.8.0").absoluteString,
                       "https://github.com/defai-digital/akitty/blob/v2.8.0/docs/REMOTE_CONTROL.md")
        XCTAssertEqual(HelpLinks.userGuide(version: "2.8.0").absoluteString,
                       "https://github.com/defai-digital/akitty/blob/v2.8.0/docs/USER_GUIDE.md")
        XCTAssertEqual(HelpLinks.releaseReference(for: "2.8"), "v2.8")
        let invalid: [String?] = [nil, "", "abc", "v2.8.0", "2.8.0-beta", "2.8..0", ".2", "2.", "2.8.0/../main", "2.8.0\n"]
        for version in invalid {
            XCTAssertEqual(HelpLinks.releaseReference(for: version), "main", String(describing: version))
            XCTAssertEqual(HelpLinks.remoteControl(version: version).absoluteString,
                           "https://github.com/defai-digital/akitty/blob/main/docs/REMOTE_CONTROL.md")
            XCTAssertEqual(HelpLinks.userGuide(version: version).absoluteString,
                           "https://github.com/defai-digital/akitty/blob/main/docs/USER_GUIDE.md")
        }
        XCTAssertTrue(HelpLinks.remoteControl.absoluteString.contains("github.com/defai-digital/akitty/blob/"))
        XCTAssertTrue(HelpLinks.remoteControl.absoluteString.hasSuffix("/docs/REMOTE_CONTROL.md"))
        XCTAssertTrue(HelpLinks.userGuide.absoluteString.hasSuffix("/docs/USER_GUIDE.md"))
    }
}

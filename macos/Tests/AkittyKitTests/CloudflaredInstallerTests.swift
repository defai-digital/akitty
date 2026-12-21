import XCTest
import CryptoKit
@testable import AkittyKit

final class CloudflaredInstallerTests: XCTestCase {
    private let fakeScript = Data("#!/bin/sh\necho fake-cloudflared\n".utf8)

    // MARK: Fixtures

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("akitty-cloudflared-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func writeExecutable(_ data: Data, to url: URL) throws {
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    @discardableResult
    private func runTar(_ arguments: [String], file: StaticString = #filePath, line: UInt = #line) throws -> String {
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
        XCTAssertEqual(process.terminationStatus, 0,
                       "tar failed: \(String(decoding: errorData, as: UTF8.self))", file: file, line: line)
        return String(decoding: data, as: UTF8.self)
    }

    private func makeStandardArchive(root: URL) throws -> URL {
        let payload = root.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try writeExecutable(fakeScript, to: payload.appendingPathComponent("cloudflared"))
        let archive = root.appendingPathComponent("fixture.tgz")
        try runTar(["-czf", archive.path, "-C", payload.path, "cloudflared"])
        return archive
    }

    private func makeRelease(archive: URL, version: String = "test-release",
                             sha256: String? = nil, size: Int64? = nil) throws -> CloudflaredRelease {
        let data = try Data(contentsOf: archive)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", Int($0)) }.joined()
        return CloudflaredRelease(version: version,
                                  url: URL(string: "https://example.invalid/cloudflared-\(version).tgz")!,
                                  sha256: sha256 ?? digest,
                                  size: size ?? Int64(data.count))
    }

    private func managedPath(root: URL, release: CloudflaredRelease) -> URL {
        root.appendingPathComponent("managed/cloudflared/\(release.version)/cloudflared")
    }

    private func makeInstaller(root: URL, release: CloudflaredRelease, archive: URL,
                               verify: @escaping (String) -> Bool = { _ in true },
                               fetch: CloudflaredInstaller.Fetch? = nil,
                               onDownload: @escaping (URL) -> Void = { _ in })
        -> (installer: CloudflaredInstaller, managed: URL) {
        let managed = managedPath(root: root, release: release)
        let fetchImplementation: CloudflaredInstaller.Fetch = fetch ?? { _, completion in
            let copy = root.appendingPathComponent("download-\(UUID().uuidString).tgz")
            do {
                try FileManager.default.copyItem(at: archive, to: copy)
                onDownload(copy)
                completion(.success(copy))
            } catch {
                completion(.failure(error))
            }
        }
        let installer = CloudflaredInstaller(release: release, managedPath: managed.path,
                                             fetch: fetchImplementation, verifySignature: verify)
        return (installer, managed)
    }

    private func runInstall(_ installer: CloudflaredInstaller) -> Result<String, CloudflaredInstallError> {
        let finished = expectation(description: "install finished")
        var outcome: Result<String, CloudflaredInstallError>?
        installer.install(progress: { _ in }, completion: { result in
            outcome = result
            finished.fulfill()
        })
        wait(for: [finished], timeout: 15)
        guard let outcome else { return .failure(.filesystem("install did not complete")) }
        return outcome
    }

    private func installTempDirectories() -> Set<String> {
        let directory = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.filter { $0.hasPrefix("akitty-cloudflared-install-") })
    }

    private func assertFailure(_ result: Result<String, CloudflaredInstallError>,
                               _ expected: CloudflaredInstallError,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(let error) = result else {
            XCTFail("expected \(expected), got \(result)", file: file, line: line)
            return
        }
        XCTAssertEqual(error, expected, file: file, line: line)
    }

    // MARK: Release metadata

    func testPinnedReleaseMatchesArchitecture() {
        let release = CloudflaredRelease.pinned
        XCTAssertEqual(release.version, "2026.12.2")
        XCTAssertEqual(release.url.scheme, "https")
        XCTAssertEqual(release.url.host, "github.com")
        XCTAssertEqual(release.url.deletingLastPathComponent().lastPathComponent, "2026.12.2")
        #if arch(arm64)
        XCTAssertEqual(release.size, 20_120_113)
        XCTAssertEqual(release.sha256, "9a01239dc2fbdb1af4b7ea7230db612069ae2e6a2ca4466ee70e18b04b7156e3")
        XCTAssertEqual(release.url.lastPathComponent, "cloudflared-darwin-arm64.tgz")
        #elseif arch(x86_64)
        XCTAssertEqual(release.size, 22_082_726)
        XCTAssertEqual(release.sha256, "f64432dc7b116f78f70853900cc2bb2fd8bc2d9b38acd704b23dcdce2cacfa97")
        XCTAssertEqual(release.url.lastPathComponent, "cloudflared-darwin-amd64.tgz")
        #endif
    }

    func testManagedPathIsVersionedUnderApplicationSupport() {
        let path = CloudflaredInstaller.managedPath
        XCTAssertTrue(path.hasSuffix("/Akitty/cloudflared/2026.12.2/cloudflared"), path)
        XCTAssertTrue(path.hasPrefix("/"), path)
    }

    // MARK: Install

    func testInstallSucceedsAndWritesExecutable() throws {
        let root = try makeRoot()
        let archive = try makeStandardArchive(root: root)
        let release = try makeRelease(archive: archive, version: "test-success")
        let managed = managedPath(root: root, release: release)
        let before = installTempDirectories()
        var verifiedPath: String?
        var downloadedPath: URL?
        var progressValues: [Double] = []
        let (installer, _) = makeInstaller(root: root, release: release, archive: archive,
                                           verify: { path in
                                               verifiedPath = path
                                               return true
                                           },
                                           onDownload: { downloadedPath = $0 })
        let finished = expectation(description: "install finished")
        var outcome: Result<String, CloudflaredInstallError>?
        installer.install(progress: { progressValues.append($0) }, completion: { result in
            outcome = result
            finished.fulfill()
        })
        wait(for: [finished], timeout: 15)

        guard case .success(let installedPath)? = outcome else {
            return XCTFail("expected success, got \(String(describing: outcome))")
        }
        XCTAssertEqual(installedPath, managed.path)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: managed.path))
        XCTAssertEqual(try Data(contentsOf: managed), fakeScript)
        let attributes = try FileManager.default.attributesOfItem(atPath: managed.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        let parent = managed.deletingLastPathComponent()
        let parentAttributes = try FileManager.default.attributesOfItem(atPath: parent.path)
        XCTAssertEqual((parentAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(verifiedPath.map { ($0 as NSString).lastPathComponent }, "cloudflared")
        XCTAssertNotEqual(verifiedPath, managed.path, "the signature check runs before the move")
        if let downloadedPath {
            XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedPath.path),
                           "the downloaded archive is removed")
        }
        XCTAssertEqual(progressValues.last ?? 0, 1.0, accuracy: 0.0001)
        XCTAssertEqual(installTempDirectories().subtracting(before), [])
    }

    func testInstallReplacesExistingManagedBinary() throws {
        let root = try makeRoot()
        let firstArchive = try makeStandardArchive(root: root)
        let firstRelease = try makeRelease(archive: firstArchive, version: "test-replace")
        let (firstInstaller, managed) = makeInstaller(root: root, release: firstRelease, archive: firstArchive)
        guard case .success = runInstall(firstInstaller) else { return XCTFail("first install failed") }

        let replacementRoot = root.appendingPathComponent("replacement", isDirectory: true)
        let payload = replacementRoot.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        let replacement = Data("#!/bin/sh\necho replacement-cloudflared\n".utf8)
        try writeExecutable(replacement, to: payload.appendingPathComponent("cloudflared"))
        let secondArchive = replacementRoot.appendingPathComponent("fixture.tgz")
        try runTar(["-czf", secondArchive.path, "-C", payload.path, "cloudflared"])
        let secondRelease = try makeRelease(archive: secondArchive, version: firstRelease.version)
        let secondInstaller = CloudflaredInstaller(release: secondRelease, managedPath: managed.path,
                                                   fetch: { _, completion in
            let copy = root.appendingPathComponent("download-\(UUID().uuidString).tgz")
            do {
                try FileManager.default.copyItem(at: secondArchive, to: copy)
                completion(.success(copy))
            } catch {
                completion(.failure(error))
            }
        }, verifySignature: { _ in true })
        guard case .success = runInstall(secondInstaller) else { return XCTFail("second install failed") }
        XCTAssertEqual(try Data(contentsOf: managed), replacement)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: managed.path))
    }

    func testChecksumMismatchFailsAndCleansUp() throws {
        let root = try makeRoot()
        let archive = try makeStandardArchive(root: root)
        let release = try makeRelease(archive: archive, version: "test-checksum",
                                      sha256: String(repeating: "0", count: 64))
        let before = installTempDirectories()
        var downloadedPath: URL?
        let (installer, managed) = makeInstaller(root: root, release: release, archive: archive,
                                                 onDownload: { downloadedPath = $0 })
        assertFailure(runInstall(installer), .checksumMismatch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        if let downloadedPath {
            XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedPath.path))
        }
        XCTAssertEqual(installTempDirectories().subtracting(before), [])
    }

    func testSizeMismatchFailsAndCleansUp() throws {
        let root = try makeRoot()
        let archive = try makeStandardArchive(root: root)
        let release = try makeRelease(archive: archive, version: "test-size")
        let wrongSize = CloudflaredRelease(version: release.version, url: release.url,
                                           sha256: release.sha256, size: release.size + 1)
        let before = installTempDirectories()
        let (installer, managed) = makeInstaller(root: root, release: wrongSize, archive: archive)
        assertFailure(runInstall(installer), .checksumMismatch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        XCTAssertEqual(installTempDirectories().subtracting(before), [])
    }

    func testArchiveWithTwoEntriesIsRejected() throws {
        let root = try makeRoot()
        let payload = root.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try writeExecutable(fakeScript, to: payload.appendingPathComponent("cloudflared"))
        try Data("extra".utf8).write(to: payload.appendingPathComponent("extra"))
        let archive = root.appendingPathComponent("two.tgz")
        try runTar(["-czf", archive.path, "-C", payload.path, "cloudflared", "extra"])
        let release = try makeRelease(archive: archive, version: "test-two")
        let before = installTempDirectories()
        let (installer, managed) = makeInstaller(root: root, release: release, archive: archive)
        assertFailure(runInstall(installer), .badArchive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        XCTAssertEqual(installTempDirectories().subtracting(before), [])
    }

    func testArchiveWithSymlinkEntryIsRejected() throws {
        let root = try makeRoot()
        let payload = root.appendingPathComponent("symlink-payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try writeExecutable(fakeScript, to: payload.appendingPathComponent("target"))
        try FileManager.default.createSymbolicLink(atPath: payload.appendingPathComponent("cloudflared").path,
                                                   withDestinationPath: "target")
        let archive = root.appendingPathComponent("symlink.tgz")
        try runTar(["-czf", archive.path, "-C", payload.path, "cloudflared"])
        XCTAssertEqual(try runTar(["-tzf", archive.path]).trimmingCharacters(in: .whitespacesAndNewlines),
                       "cloudflared", "the listing looks normal; only lstat catches the symlink")
        let release = try makeRelease(archive: archive, version: "test-symlink")
        let before = installTempDirectories()
        let (installer, managed) = makeInstaller(root: root, release: release, archive: archive)
        assertFailure(runInstall(installer), .badArchive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        XCTAssertEqual(installTempDirectories().subtracting(before), [])
    }

    func testArchiveWithNonCanonicalEntryNamesIsRejected() throws {
        let root = try makeRoot()
        let payload = root.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try writeExecutable(fakeScript, to: payload.appendingPathComponent("cloudflared"))
        let cases: [(name: String, extraArguments: [String], expectedEntry: String)] = [
            ("dot-slash", ["./cloudflared"], "./cloudflared"),
            ("parent", ["-s", ",^cloudflared,../cloudflared,", "cloudflared"], "../cloudflared")
        ]
        let before = installTempDirectories()
        for testCase in cases {
            let archive = root.appendingPathComponent("\(testCase.name).tgz")
            try runTar(["-czf", archive.path, "-C", payload.path] + testCase.extraArguments)
            XCTAssertEqual(try runTar(["-tzf", archive.path]).trimmingCharacters(in: .whitespacesAndNewlines),
                           testCase.expectedEntry)
            let release = try makeRelease(archive: archive, version: "test-\(testCase.name)")
            let (installer, managed) = makeInstaller(root: root, release: release, archive: archive)
            assertFailure(runInstall(installer), .badArchive)
            XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        }
        XCTAssertEqual(installTempDirectories().subtracting(before), [])
    }

    func testSignatureRejectionFailsAndCleansUp() throws {
        let root = try makeRoot()
        let archive = try makeStandardArchive(root: root)
        let release = try makeRelease(archive: archive, version: "test-signature")
        let before = installTempDirectories()
        var downloadedPath: URL?
        let (installer, managed) = makeInstaller(root: root, release: release, archive: archive,
                                                 verify: { _ in false },
                                                 onDownload: { downloadedPath = $0 })
        assertFailure(runInstall(installer), .badSignature)
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        if let downloadedPath {
            XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedPath.path))
        }
        XCTAssertEqual(installTempDirectories().subtracting(before), [])
    }

    func testDownloadFailureIsReported() throws {
        let root = try makeRoot()
        let archive = try makeStandardArchive(root: root)
        let release = try makeRelease(archive: archive, version: "test-download")
        let failingFetch: CloudflaredInstaller.Fetch = { _, completion in
            completion(.failure(CloudflaredInstallError.download("offline")))
        }
        let before = installTempDirectories()
        let (installer, managed) = makeInstaller(root: root, release: release, archive: archive,
                                                 fetch: failingFetch)
        assertFailure(runInstall(installer), .download("offline"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        XCTAssertEqual(installTempDirectories().subtracting(before), [])
    }

    // MARK: Locator

    func testManagedPathIsLastCandidateAndHomebrewTakesPrecedence() {
        let fixed = ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared"]
        let managed = "/managed-test/Library/Application Support/Akitty/cloudflared/2026.12.2/cloudflared"
        let candidates = CloudflaredLocator.candidates(pathEnvironment: "/usr/bin:/bin", managedPath: managed)
        XCTAssertEqual(candidates, fixed + ["/usr/bin/cloudflared", "/bin/cloudflared", managed])
        XCTAssertEqual(candidates.last, managed)
        XCTAssertEqual(CloudflaredLocator.candidates(pathEnvironment: nil, managedPath: managed), fixed + [managed])
        XCTAssertEqual(CloudflaredLocator.candidates(pathEnvironment: "/opt/custom:/usr/bin",
                                                     managedPath: "/opt/custom/cloudflared"),
                       fixed + ["/opt/custom/cloudflared", "/usr/bin/cloudflared"],
                       "a duplicate managed path keeps its earlier PATH position")

        XCTAssertEqual(CloudflaredLocator.locate(pathEnvironment: nil, managedPath: managed,
                                                 isExecutable: { _ in true }),
                       "/opt/homebrew/bin/cloudflared")
        XCTAssertEqual(CloudflaredLocator.locate(pathEnvironment: nil, managedPath: managed,
                                                 isExecutable: { $0 == managed }),
                       managed)
    }

    // MARK: Real signature (opt-in)

    func testRealCloudflaredSignature() throws {
        guard let signedPath = ProcessInfo.processInfo.environment["AKITTY_CLOUDFLARED_SIGNED_PATH"],
              !signedPath.isEmpty else {
            throw XCTSkip("Set AKITTY_CLOUDFLARED_SIGNED_PATH to a Cloudflare-signed cloudflared binary.")
        }
        XCTAssertTrue(CloudflaredInstaller.isCloudflareSigned(signedPath))
        XCTAssertFalse(CloudflaredInstaller.isCloudflareSigned("/bin/ls"),
                       "an Apple-signed binary is not a Cloudflare-signed cloudflared")
    }
}

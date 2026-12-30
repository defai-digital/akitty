import XCTest
@testable import AkittyKit

@MainActor final class RemoteTunnelSetupTests: XCTestCase {
    private let label = "akitty-abc123"
    private let host = "akitty-abc123.example.com"

    private func token() -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["a": "account", "t": "tunnel", "s": "c2VjcmV0"], options: [.sortedKeys])
        return data.base64EncodedString()
    }

    private func makeSettings(store: SetupTokenStore = SetupTokenStore()) throws -> (RemoteNamedTunnelSettings, UserDefaults, String, SetupTokenStore) {
        let suite = "akitty-setup-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = RemoteNamedTunnelSettings(defaults: defaults, store: store)
        return (settings, defaults, suite, store)
    }

    private func makeSetup(root: URL, runner: ScriptedCommands, settings: RemoteNamedTunnelSettings,
                           sleep: @escaping (TimeInterval) async -> Void = { _ in try? await Task.sleep(nanoseconds: 600_000_000_000) },
                           installed: Bool = true) -> RemoteTunnelSetup {
        RemoteTunnelSetup(locate: { installed ? "/usr/bin/cloudflared" : nil },
                          managedPath: { "/tmp/managed/cloudflared" },
                          isSigned: { _ in true },
                          runner: runner,
                          settings: settings,
                          scratchRoot: root,
                          makeLabel: { self.label },
                          sleep: sleep)
    }

    func testSetupSavesTheExpandedHostAndDeletesTheCertificate() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, defaults, suite, store) = try makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let runner = ScriptedCommands(scripts: [
            .init(writeCertificate: true),
            .init(stdout: #"{"id":"tun-1","extra":true}"#),
            .init(stderr: "INF Added CNAME \(host). which will route to this tunnel\n"),
            .init(stdout: token() + "\n")
        ])
        let setup = makeSetup(root: root, runner: runner, settings: settings)
        setup.start()
        try await waitUntil { settings.hostname == self.host }
        XCTAssertEqual(setup.phase, .idle)
        XCTAssertEqual(store.token, token())
        XCTAssertEqual(settings.tunnel?.usesAnyPort, true)
        try settings.save(hostname: "phone.example.com", token: "")
        XCTAssertEqual(settings.tunnel?.usesAnyPort, true, "the same tunnel under another name")
        try settings.save(hostname: "phone.example.com", token: token())
        XCTAssertEqual(settings.tunnel?.usesAnyPort, false, "a pasted token can belong to a dashboard route")
        let homes = runner.specs.map(\.home)
        XCTAssertEqual(Set(homes).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: homes[0]))
        let flat = runner.specs.flatMap(\.arguments)
        XCTAssertFalse(flat.contains("--overwrite-dns"))
        XCTAssertFalse(flat.contains { $0.contains(token()) })
        XCTAssertEqual(runner.specs.map(\.arguments), [
            RemoteTunnelSetup.loginArguments(),
            RemoteTunnelSetup.createArguments(certificate: homes[0] + "/.cloudflared/cert.pem",
                                              credentials: homes[0] + "/credentials.json", label: label),
            RemoteTunnelSetup.routeArguments(certificate: homes[0] + "/.cloudflared/cert.pem", id: "tun-1", label: label),
            RemoteTunnelSetup.tokenArguments(certificate: homes[0] + "/.cloudflared/cert.pem", id: "tun-1")
        ])
        XCTAssertEqual(runner.specs.first?.arguments, ["tunnel", "login"])
    }

    func testEachStepFailsWithItsOwnSentence() async throws {
        // login refused
        try await expectFailure(scripts: [.init(status: 1)], message: RemoteTunnelSetup.loginRefused, saved: false)
        // login exits 0 but writes no certificate
        try await expectFailure(scripts: [.init(status: 0)], message: RemoteTunnelSetup.loginRefused, saved: false)
        // create fails
        try await expectFailure(scripts: [.init(writeCertificate: true), .init(status: 1)],
                                message: RemoteTunnelSetup.createFailed, saved: false, deletes: true)
        // route fails before a CNAME line
        try await expectFailure(scripts: [.init(writeCertificate: true), .init(stdout: #"{"id":"tun-1"}"#), .init(status: 1)],
                                message: RemoteTunnelSetup.dnsFailed, saved: false, deletes: true)
        // token is not a tunnel token
        try await expectFailure(scripts: [.init(writeCertificate: true), .init(stdout: #"{"id":"tun-1"}"#),
                                          .init(stderr: "Added CNAME \(host) which will route to this tunnel"),
                                          .init(stdout: "not-a-token")],
                                message: RemoteTunnelSetup.tokenFailed, saved: false, hostInError: host)
    }

    func testWrongHostInTheCNAMELineIsAFailure() async throws {
        try await expectFailure(scripts: [
            .init(writeCertificate: true),
            .init(stdout: #"{"id":"tun-1"}"#),
            .init(stderr: "Added CNAME other.example.com which will route to this tunnel")
        ], message: RemoteTunnelSetup.dnsFailed, saved: false, hostInError: "other.example.com", deletes: true)
    }

    func testSaveFailureNamesTheHost() async throws {
        let store = SetupTokenStore()
        store.failWrites = true
        try await expectFailure(scripts: [
            .init(writeCertificate: true),
            .init(stdout: #"{"id":"tun-1"}"#),
            .init(stderr: "Added CNAME \(host) which will route to this tunnel"),
            .init(stdout: token())
        ], message: RemoteTunnelSetup.saveFailed, saved: false, hostInError: host, store: store)
    }

    func testCancelAtEachStepSavesNothingAndRemovesTheDirectory() async throws {
        let prefixes: [[ScriptedCommands.Script]] = [
            [],
            [.init(writeCertificate: true)],
            [.init(writeCertificate: true), .init(stdout: #"{"id":"tun-9"}"#)],
            [.init(writeCertificate: true), .init(stdout: #"{"id":"tun-9"}"#),
             .init(stderr: "Added CNAME \(host) which will route to this tunnel")]
        ]
        for (index, prefix) in prefixes.enumerated() {
            let root = temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let (settings, defaults, suite, store) = try makeSettings()
            defer { defaults.removePersistentDomain(forName: suite) }
            let runner = ScriptedCommands(scripts: prefix + [.init(hang: true)])
            let setup = makeSetup(root: root, runner: runner, settings: settings)
            setup.start()
            try await waitUntil { runner.specs.count == prefix.count + 1 }
            setup.cancel()
            try await waitUntil {
                !FileManager.default.fileExists(atPath: runner.specs[0].home) && setup.phase != .cleaning
            }
            XCTAssertNil(settings.hostname)
            XCTAssertNil(store.token)
            let flat = runner.specs.flatMap(\.arguments)
            XCTAssertFalse(flat.contains("--overwrite-dns"))
            XCTAssertFalse(flat.contains { $0.contains(self.token()) })
            if index == 0 {
                XCTAssertEqual(setup.phase, .idle)
                XCTAssertFalse(runner.specs.contains { $0.arguments.contains("delete") })
            } else if index == 1 {
                XCTAssertEqual(setup.phase, .idle)
                XCTAssertTrue(runner.specs.contains { $0.arguments.contains("delete") && $0.arguments.contains(self.label) })
            } else if index == 2 {
                XCTAssertEqual(setup.phase, .idle)
                XCTAssertTrue(runner.specs.contains { $0.arguments.contains("delete") && $0.arguments.contains("tun-9") })
            } else {
                guard case .failed(let text) = setup.phase else {
                    return XCTFail("cancel after DNS should name the host, got \(setup.phase)")
                }
                XCTAssertTrue(text.contains(self.host), text)
                XCTAssertTrue(runner.specs.contains { $0.arguments.contains("delete") && $0.arguments.contains("tun-9") })
            }
        }
    }

    func testCancelDeletesTheTunnelOnlyAfterCreateHasExited() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, defaults, suite, _) = try makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let runner = ScriptedCommands(scripts: [.init(writeCertificate: true), .init(hang: true, exitsLate: true)])
        let setup = makeSetup(root: root, runner: runner, settings: settings)
        setup.start()
        try await waitUntil { runner.specs.count == 2 }
        setup.cancel()
        XCTAssertEqual(setup.phase, .cleaning)
        XCTAssertEqual(runner.specs.count, 2, "delete must not overtake create")
        try XCTUnwrap(runner.lateExit)()
        try await waitUntil { setup.phase == .idle }
        XCTAssertTrue(runner.specs.last?.arguments.contains("delete") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runner.specs[0].home))
    }

    func testCancelDuringTimeoutWaitsForCreateExit() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, defaults, suite, _) = try makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let runner = ScriptedCommands(scripts: [.init(writeCertificate: true), .init(hang: true, exitsLate: true)])
        let setup = makeSetup(root: root, runner: runner, settings: settings, sleep: { _ in await Task.yield() })
        setup.start()
        try await waitUntil { runner.lateExit != nil }
        setup.cancel()
        XCTAssertEqual(setup.phase, .cleaning)
        XCTAssertEqual(runner.specs.count, 2, "delete must not overtake create")
        try XCTUnwrap(runner.lateExit)()
        try await waitUntil { setup.phase == .idle }
        XCTAssertTrue(runner.specs.last?.arguments.contains("delete") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runner.specs[0].home))
    }

    func testReleasingSetupTerminatesItsChildAndRemovesTheDirectory() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, defaults, suite, _) = try makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let runner = ScriptedCommands(scripts: [.init(hang: true, exitsLate: true)])
        var setup: RemoteTunnelSetup? = makeSetup(root: root, runner: runner, settings: settings)
        weak let released = setup
        setup?.start()
        let home = try XCTUnwrap(runner.specs.first?.home)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home))

        setup = nil
        XCTAssertNil(released)
        XCTAssertNotNil(runner.lateExit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home))
    }

    func testLateOutputFromAnOldStepCannotCorruptTheCurrentStep() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, defaults, suite, _) = try makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let runner = ScriptedCommands(scripts: [
            .init(writeCertificate: true), .init(hang: true, exitsLate: true),
            .init(writeCertificate: true), .init(hang: true, exitsLate: true)
        ])
        let setup = makeSetup(root: root, runner: runner, settings: settings)
        setup.start()
        setup.stopForTermination()
        setup.start()
        XCTAssertEqual(runner.lateOutputHandlers.count, 2)

        runner.lateOutputHandlers[0](#"{"id":"wrong"}"#, "")
        runner.lateOutputHandlers[1](#"{"id":"tun-2"}"#, "")
        try XCTUnwrap(runner.finishLateStep)()

        XCTAssertTrue(runner.specs.contains {
            $0.arguments.contains("route") && $0.arguments.contains("tun-2")
        }, "only the current step's JSON reaches tunnel creation: \(setup.phase) \(runner.specs.map(\.arguments))")
    }

    func testTerminationDuringCleanupResetsSetupAndTerminatesTheChild() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, defaults, suite, _) = try makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let runner = ScriptedCommands(scripts: [
            .init(writeCertificate: true), .init(status: 1), .init(hang: true, exitsLate: true),
            .init(hang: true, exitsLate: true)
        ])
        let setup = makeSetup(root: root, runner: runner, settings: settings)
        setup.start()
        XCTAssertEqual(setup.phase, .cleaning)
        XCTAssertEqual(runner.specs.count, 3)

        setup.stopForTermination()
        XCTAssertEqual(setup.phase, .idle)
        let lateExit = try XCTUnwrap(runner.lateExit, "termination uses the handle's SIGKILL fallback")
        lateExit()
        XCTAssertEqual(setup.phase, .idle, "a late cleanup exit cannot restore the old failure")

        setup.start()
        XCTAssertEqual(runner.specs.count, 4, "a later start is not blocked by stale cleanup state")
        XCTAssertEqual(runner.specs.last?.arguments, RemoteTunnelSetup.loginArguments())
    }

    func testLoginTimeoutIsDistinct() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, defaults, suite, _) = try makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let runner = ScriptedCommands(scripts: [.init(hang: true)])
        let setup = makeSetup(root: root, runner: runner, settings: settings, sleep: { _ in await Task.yield() })
        setup.start()
        try await waitUntil {
            if case .failed(let message) = setup.phase { return message == RemoteTunnelSetup.loginTimedOut }
            return false
        }
        XCTAssertNil(settings.hostname)
    }

    func testSweepRemovesACrashedDirectoryAndKeepsALiveOne() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = root.appendingPathComponent("akitty-cloudflared-setup-stale", isDirectory: true)
        let live = root.appendingPathComponent("akitty-cloudflared-setup-live", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try Data("cert".utf8).write(to: stale.appendingPathComponent("cert.pem"))
        try Data("42".utf8).write(to: live.appendingPathComponent("cloudflared.pid"))
        RemoteTunnelSetup.sweepStaleDirectories(in: root, isLiveCloudflared: { $0 == 42 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
    }

    func testRunnerDeliversAllOutputWithTheExitAndReportsAFailedLaunch() async {
        let runner = CloudflaredCommandRunner()
        func run(_ executable: String, _ arguments: [String]) async -> (out: Data, err: Data, status: Int32) {
            var out = Data(), err = Data()
            let status: Int32 = await withCheckedContinuation { continuation in
                _ = runner.run(RemoteCommandSpec(executable: executable, arguments: arguments, home: "/tmp"),
                               stdout: { out.append($0) }, stderr: { err.append($0) },
                               exited: { continuation.resume(returning: $0) })
            }
            return (out, err, status)
        }
        // More than a pipe holds, on both streams.
        let large = await run("/bin/sh", ["-c", "head -c 300000 /dev/zero; head -c 300000 /dev/zero >&2; exit 3"])
        XCTAssertEqual(large.out.count, 300_000)
        XCTAssertEqual(large.err.count, 300_000)
        XCTAssertEqual(large.status, 3)
        let oversized = await run("/bin/sh", ["-c", "head -c 1048577 /dev/zero; exit 0"])
        XCTAssertNotEqual(oversized.status, 0)
        XCTAssertTrue(oversized.out.isEmpty)
        let missing = await run("/nonexistent/cloudflared", [])
        XCTAssertNotEqual(missing.status, 0)
    }

    func testRunnerFinishesWhenADescendantInheritsTheOutputPipes() async throws {
        let root = temporaryRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pidFile = root.appendingPathComponent("child.pid")
        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
                kill(pid, SIGKILL)
            }
        }
        let script = "sleep 10 & echo $! > \"$HOME/child.pid\"; printf done; printf warning >&2; exit 3"
        let spec = RemoteCommandSpec(executable: "/bin/sh", arguments: ["-c", script], home: root.path)
        let finished = expectation(description: "exit and final output arrive without waiting for sleep")
        let handle = CloudflaredCommandRunner().run(spec, stdout: { data in
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "done")
        }, stderr: { data in
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "warning")
        }, exited: { status in
            XCTAssertEqual(status, 3)
            finished.fulfill()
        })
        defer { handle.terminate() }
        await fulfillment(of: [finished], timeout: 2)
    }

    func testArgumentsNeverIncludeOverwriteOrAToken() {
        let arguments = [
            RemoteTunnelSetup.loginArguments(),
            RemoteTunnelSetup.createArguments(certificate: "/tmp/cert.pem", credentials: "/tmp/credentials.json", label: label),
            RemoteTunnelSetup.routeArguments(certificate: "/tmp/cert.pem", id: "id", label: label),
            RemoteTunnelSetup.tokenArguments(certificate: "/tmp/cert.pem", id: "id"),
            RemoteTunnelSetup.deleteArguments(certificate: "/tmp/cert.pem", id: "id")
        ].flatMap { $0 }
        XCTAssertFalse(arguments.contains("--overwrite-dns"))
        XCTAssertFalse(arguments.contains { $0.contains(token()) })
        XCTAssertFalse(arguments.contains("id") && arguments.contains(token()))
    }

    private func expectFailure(scripts: [ScriptedCommands.Script], message: String, saved: Bool,
                               hostInError: String? = nil, deletes: Bool = false,
                               store: SetupTokenStore = SetupTokenStore()) async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "akitty-setup-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = RemoteNamedTunnelSettings(defaults: defaults, store: store)
        let runner = ScriptedCommands(scripts: scripts)
        let setup = makeSetup(root: root, runner: runner, settings: settings)
        setup.start()
        try await waitUntil {
            if case .failed = setup.phase { return true }
            return false
        }
        guard case .failed(let text) = setup.phase else { return XCTFail("expected failure") }
        XCTAssertTrue(text.hasPrefix(message), text)
        if let hostInError {
            XCTAssertTrue(text.contains(hostInError), text)
            XCTAssertTrue(text.contains("Cloudflare dashboard"), text)
        }
        XCTAssertEqual(settings.hostname != nil, saved)
        if let home = runner.specs.first?.home {
            try await waitUntil { !FileManager.default.fileExists(atPath: home) }
        }
        if deletes {
            XCTAssertTrue(runner.specs.contains { $0.arguments.contains("delete") })
        }
        XCTAssertFalse(runner.specs.flatMap(\.arguments).contains("--overwrite-dns"))
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("akitty-setup-test-\(UUID().uuidString)", isDirectory: true)
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<50 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out waiting")
    }
}

private final class SetupTokenStore: RemoteTunnelTokenStore, @unchecked Sendable {
    var token: String?
    var failWrites = false
    func read() throws -> String { token ?? "" }
    func write(_ token: String) throws {
        if failWrites { throw RemoteNamedTunnelSettings.InputError.token }
        self.token = token
    }
    func remove() throws { token = nil }
}

private final class ScriptedCommands: RemoteCommandRunning, @unchecked Sendable {
    struct Script {
        var status: Int32 = 0
        var stdout = ""
        var stderr = ""
        var hang = false
        var exitsLate = false
        var writeCertificate = false
    }

    private let lock = NSLock()
    private var scripts: [Script]
    private(set) var specs: [RemoteCommandSpec] = []
    /// Ends a terminated `exitsLate` child when the test calls it.
    private(set) var lateExit: (() -> Void)?
    private(set) var finishLateStep: (() -> Void)?
    private(set) var lateOutputHandlers: [(String, String) -> Void] = []

    init(scripts: [Script]) { self.scripts = scripts }

    final class Handle: RemoteCommandHandle, @unchecked Sendable {
        let processIdentifier: Int32 = 0
        var onTerminate: (() -> Void)?
        func terminate() { onTerminate?() }
    }

    func run(_ spec: RemoteCommandSpec, stdout: @escaping (Data) -> Void, stderr: @escaping (Data) -> Void,
             exited: @escaping (Int32) -> Void) -> any RemoteCommandHandle {
        lock.lock()
        let script = scripts.isEmpty ? Script(status: 1) : scripts.removeFirst()
        specs.append(spec)
        lock.unlock()
        let handle = Handle()
        if script.writeCertificate {
            let directory = URL(fileURLWithPath: spec.home).appendingPathComponent(".cloudflared", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: directory.appendingPathComponent("cert.pem").path, contents: Data("cert".utf8))
        }
        if script.hang {
            if script.exitsLate { finishLateStep = { exited(script.status) } }
            lateOutputHandlers.append { out, err in
                if !out.isEmpty { stdout(Data(out.utf8)) }
                if !err.isEmpty { stderr(Data(err.utf8)) }
            }
            handle.onTerminate = { [weak self] in
                if script.exitsLate { self?.lateExit = { exited(script.status) } } else { exited(143) }
            }
        } else {
            if !script.stdout.isEmpty { stdout(Data(script.stdout.utf8)) }
            if !script.stderr.isEmpty { stderr(Data(script.stderr.utf8)) }
            exited(script.status)
        }
        return handle
    }
}

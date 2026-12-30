import XCTest
import AppKit
import Darwin
import Network
@testable import AkittyKit

private enum ProbeError: Error {
    case socket(Int32)
    case connect(Int32)
    case bind(Int32)
    case listen(Int32)
    case write(Int32)
    case name(Int32)
}

private final class InMemoryTokenStore: RemoteTunnelTokenStore, @unchecked Sendable {
    struct Failure: LocalizedError {
        var errorDescription: String? { "The token is not saved." }
    }

    private let lock = NSLock()
    private var stored: String?

    init(token: String? = nil) {
        stored = token
    }

    var token: String? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func read() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let stored else { throw Failure() }
        return stored
    }

    func write(_ token: String) throws {
        lock.lock()
        stored = token
        lock.unlock()
    }

    func remove() throws {
        lock.lock()
        stored = nil
        lock.unlock()
    }
}

private final class ResultBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    func store(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    var current: Value? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class ScheduledWork: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [@Sendable () -> Void] = []
    private var recordedDelays: [TimeInterval] = []

    func after(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        lock.lock()
        recordedDelays.append(delay)
        pending.append(work)
        lock.unlock()
    }

    var delays: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recordedDelays
    }

    var hasPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !pending.isEmpty
    }

    func runAll() {
        lock.lock()
        let work = pending
        pending.removeAll()
        lock.unlock()
        for block in work { block() }
    }
}

private final class ProcessIdentity: @unchecked Sendable {
    private let lock = NSLock()
    private var alive = true
    private var value: String?

    init(startTime: String?) {
        value = startTime
    }

    var exists: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return alive
        }
        set {
            lock.lock()
            alive = newValue
            lock.unlock()
        }
    }

    var startTime: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }
}

private final class SignalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(pid: pid_t, number: Int32)] = []

    func record(_ pid: pid_t, _ number: Int32) {
        lock.lock()
        entries.append((pid, number))
        lock.unlock()
    }

    var signals: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map(\.number)
    }
}

private final class UpgradeDelegate: RemoteLoopbackServerDelegate, @unchecked Sendable {
    let opened = DispatchSemaphore(value: 0)

    func handle(request: RemoteHTTPRequest) -> Data {
        Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }

    func shouldUpgrade(request: RemoteHTTPRequest) -> Bool { true }

    func didOpenWebSocket(id: ConnectionID) { opened.signal() }

    func didReceiveText(id: ConnectionID, _ text: String) {}
    func didReceiveBinary(id: ConnectionID, _ data: Data) {}

    func didCloseWebSocket(id: ConnectionID) {}
}

private final class RawClient {
    private var fd: Int32

    init(port: UInt16) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ProbeError.socket(errno) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw ProbeError.connect(code)
        }
        fd = descriptor
    }

    deinit {
        close()
    }

    func send(_ text: String) throws {
        let bytes = [UInt8](text.utf8)
        var offset = 0
        while offset < bytes.count {
            let sent = bytes[offset...].withUnsafeBytes { buffer -> Int in
                Darwin.send(fd, buffer.baseAddress, buffer.count, 0)
            }
            guard sent > 0 else { throw ProbeError.write(errno) }
            offset += sent
        }
    }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }
}

@MainActor
final class RemoteNamedTunnelTests: XCTestCase {
    private func makeToken(account: String = "account", tunnel: String = "tunnel",
                           secret: String = "c2VjcmV0") -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["a": account, "t": tunnel, "s": secret], options: [.sortedKeys])
        return data.base64EncodedString()
    }

    private func allSubviews(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(allSubviews)
    }

    private func buttons(in panel: RemoteControlPanel) -> [NSButton] {
        guard let content = panel.contentView else { return [] }
        return allSubviews(content).compactMap { $0 as? NSButton }
    }

    private func bindLoopback(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("Loopback socket unavailable.") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            if port == 0 {
                throw XCTSkip("Loopback TCP bind is not permitted in this environment (errno \(code)).")
            }
            throw ProbeError.bind(code)
        }
        return fd
    }

    private func occupiedLoopbackPort() throws -> (descriptor: Int32, port: UInt16) {
        let descriptor = try bindLoopback(port: 0)
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(descriptor, $0, &length)
            }
        }
        guard named == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw ProbeError.name(code)
        }
        let port = UInt16(bigEndian: address.sin_port)
        guard Darwin.listen(descriptor, 1) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw ProbeError.listen(code)
        }
        return (descriptor, port)
    }

    private func freeLoopbackPort() throws -> UInt16 {
        let occupied = try occupiedLoopbackPort()
        Darwin.close(occupied.descriptor)
        return occupied.port
    }

    private func start(_ server: RemoteLoopbackServer, port: UInt16? = nil) async -> Result<UInt16, Error> {
        await withCheckedContinuation { continuation in
            server.start(port: port) { result in
                continuation.resume(returning: result)
            }
        }
    }

    // MARK: Arguments and matching

    func testCloudflaredArgumentsUseTokenFileAndNoToken() {
        let token = makeToken()
        let path = "/private/var/folders/example/akitty-cloudflared-123/token"
        let arguments = CloudflaredTunnel.arguments(port: RemoteNamedTunnel.servicePort, tokenFile: path)
        XCTAssertEqual(arguments, ["tunnel", "--no-autoupdate", "--grace-period", "1s", "--url",
                                   "http://127.0.0.1:\(RemoteNamedTunnel.servicePort)", "run", "--token-file", path])
        XCTAssertTrue(arguments.contains(path))
        XCTAssertFalse(arguments.contains { $0.contains(token) })
    }

    func testCloudflaredArgumentsUnchangedForQuickTunnel() {
        let arguments = CloudflaredTunnel.arguments(port: 43210, tokenFile: nil)
        XCTAssertEqual(arguments, ["tunnel", "--no-autoupdate", "--grace-period", "1s", "--url",
                                   "http://127.0.0.1:43210"])
    }

    func testCloudflaredRegisteredLineMatcher() {
        XCTAssertTrue(CloudflaredTunnel.isTunnelRegistered(
            "2026-12-21T07:00:00Z INF Registered tunnel connection connIndex=0 event=0 ip=198.41.200.13"))
        XCTAssertTrue(CloudflaredTunnel.isTunnelRegistered(
            "2026-12-23T01:02:03Z INF Registered tunnel connection connIndex=0 connection=abc location=nrt01 protocol=quic"))
        XCTAssertTrue(CloudflaredTunnel.isTunnelRegistered(
            "2026-12-23T01:02:03Z inf connection connIndex=0 registered"))
        XCTAssertFalse(CloudflaredTunnel.isTunnelRegistered(
            "2026-12-23T01:02:03Z INF Starting tunnel tunnelID=abc"))
        XCTAssertFalse(CloudflaredTunnel.isTunnelRegistered(
            "2026-12-23T01:02:03Z INF Initial protocol quic"))
        XCTAssertFalse(CloudflaredTunnel.isTunnelRegistered(
            "2026-12-21T07:00:00Z INF |  https://brave-cat.trycloudflare.com  |"))
        XCTAssertFalse(CloudflaredTunnel.isTunnelRegistered(""))
    }

    func testCloudflaredTokenRejectedMatcher() {
        XCTAssertTrue(CloudflaredTunnel.isTokenRejected("Provided Tunnel token is not valid."))
        XCTAssertTrue(CloudflaredTunnel.isTokenRejected(
            "ERR Register tunnel error from server side error=\"Unauthorized: Invalid tunnel secret\""))
        XCTAssertTrue(CloudflaredTunnel.isTokenRejected("invalid token"))
        XCTAssertTrue(CloudflaredTunnel.isTokenRejected("Provided tunnel credentials are invalid"))
        XCTAssertFalse(CloudflaredTunnel.isTokenRejected("INF Starting tunnel tunnelID=abc"))
        XCTAssertFalse(CloudflaredTunnel.isTokenRejected("INF Initial protocol quic"))
        XCTAssertFalse(CloudflaredTunnel.isTokenRejected(""))
    }

    func testTokenRejectedErrorDescription() {
        XCTAssertEqual(RemoteTunnelError.tokenRejected.errorDescription,
                       "Cloudflare did not accept the tunnel token. Paste a new token in Settings → Remote Control.")
    }

    // MARK: Orphan processes

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("akitty-orphans-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeCloudflaredScript(_ body: String, to root: URL) throws -> String {
        let script = root.appendingPathComponent("cloudflared")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    private func spawnSleep() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        return process
    }

    private func stopProcess(_ process: Process) {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    private func recordExists(_ pid: pid_t, in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(String(pid)).path)
    }

    func testOrphanRecordDirectoryIsOutsideManagedCloudflaredFolder() {
        let managed = CloudflaredManager.managedDirectory(for: CloudflaredInstaller.managedPath).standardizedFileURL
        let records = CloudflaredOrphans.directory.standardizedFileURL
        XCTAssertFalse(records.pathComponents.starts(with: managed.pathComponents),
                       "removing the downloaded cloudflared copy must not delete orphan records")
        XCTAssertEqual(records.path, managed.deletingLastPathComponent()
            .appendingPathComponent("run/cloudflared", isDirectory: true).path)
    }

    func testStartTimeFormatIsSecondsAndMicroseconds() throws {
        let value = try XCTUnwrap(CloudflaredOrphans.startTime(getpid()))
        XCTAssertNotNil(value.range(of: #"^[0-9]+\.[0-9]{6}$"#, options: .regularExpression), value)
    }

    func testSweepTerminatesOrphanedCloudflaredAndRemovesRecord() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pid: pid_t = 4242
        CloudflaredOrphans.record(pid: pid, in: directory, startTime: { _ in "100.000001" })
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let signals = SignalLog()
        let scheduled = ScheduledWork()

        CloudflaredOrphans.sweep(in: directory,
                                 processExists: { _ in true },
                                 executableName: { _ in "cloudflared" },
                                 parentPID: { _ in 1 },
                                 startTime: { _ in "100.000001" },
                                 signal: { signals.record($0, $1) },
                                 after: { scheduled.after($0, $1) })
        XCTAssertEqual(signals.signals, [SIGTERM])
        XCTAssertTrue(recordExists(pid, in: directory), "the record is kept until the process is gone")
        XCTAssertEqual(scheduled.delays, [3])
        scheduled.runAll()
        XCTAssertEqual(signals.signals, [SIGTERM, SIGKILL])
        XCTAssertFalse(recordExists(pid, in: directory))
    }

    func testSweepLeavesProcessWithLiveParentAndKeepsRecord() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pid: pid_t = 4242
        CloudflaredOrphans.record(pid: pid, in: directory, startTime: { _ in "100.000001" })
        let signals = SignalLog()
        let scheduled = ScheduledWork()

        CloudflaredOrphans.sweep(in: directory,
                                 processExists: { _ in true },
                                 executableName: { _ in "cloudflared" },
                                 parentPID: { _ in 4242 },
                                 startTime: { _ in "100.000001" },
                                 signal: { signals.record($0, $1) },
                                 after: { scheduled.after($0, $1) })
        XCTAssertTrue(signals.signals.isEmpty)
        XCTAssertFalse(scheduled.hasPending)
        XCTAssertTrue(recordExists(pid, in: directory))
    }

    func testSweepDoesNotSignalReusedPidAndRemovesRecord() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pid: pid_t = 4242
        CloudflaredOrphans.record(pid: pid, in: directory, startTime: { _ in "100.000001" })
        let signals = SignalLog()
        let scheduled = ScheduledWork()

        CloudflaredOrphans.sweep(in: directory,
                                 processExists: { _ in true },
                                 executableName: { _ in "sleep" },
                                 parentPID: { _ in 1 },
                                 startTime: { _ in "100.000001" },
                                 signal: { signals.record($0, $1) },
                                 after: { scheduled.after($0, $1) })
        XCTAssertTrue(signals.signals.isEmpty)
        XCTAssertFalse(scheduled.hasPending)
        XCTAssertFalse(recordExists(pid, in: directory))
    }

    func testSweepRemovesRecordWhenStartTimeMismatchesWithoutSignal() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pid: pid_t = 4242
        CloudflaredOrphans.record(pid: pid, in: directory, startTime: { _ in "100.000001" })
        let signals = SignalLog()
        let scheduled = ScheduledWork()

        CloudflaredOrphans.sweep(in: directory,
                                 processExists: { _ in true },
                                 executableName: { _ in "cloudflared" },
                                 parentPID: { _ in 1 },
                                 startTime: { _ in "200.000002" },
                                 signal: { signals.record($0, $1) },
                                 after: { scheduled.after($0, $1) })
        XCTAssertTrue(signals.signals.isEmpty)
        XCTAssertFalse(scheduled.hasPending)
        XCTAssertFalse(recordExists(pid, in: directory))
    }

    func testSweepRemovesEmptyAndUnreadableRecordsWithoutSignal() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let emptyPID: pid_t = 4242
        let unreadablePID: pid_t = 4243
        FileManager.default.createFile(atPath: directory.appendingPathComponent(String(emptyPID)).path, contents: Data())
        FileManager.default.createFile(atPath: directory.appendingPathComponent(String(unreadablePID)).path,
                                       contents: Data([0xff, 0xfe]))
        let signals = SignalLog()
        let scheduled = ScheduledWork()

        CloudflaredOrphans.sweep(in: directory,
                                 processExists: { _ in true },
                                 executableName: { _ in "cloudflared" },
                                 parentPID: { _ in 1 },
                                 startTime: { _ in "100.000001" },
                                 signal: { signals.record($0, $1) },
                                 after: { scheduled.after($0, $1) })
        XCTAssertTrue(signals.signals.isEmpty)
        XCTAssertFalse(scheduled.hasPending)
        XCTAssertFalse(recordExists(emptyPID, in: directory))
        XCTAssertFalse(recordExists(unreadablePID, in: directory))
    }

    func testSweepKillsSurvivingProcessAfterGraceAndRemovesRecord() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = ProcessIdentity(startTime: "100.000001")
        let pid: pid_t = 4242
        CloudflaredOrphans.record(pid: pid, in: directory, startTime: { _ in identity.startTime })
        let signals = SignalLog()
        let scheduled = ScheduledWork()

        CloudflaredOrphans.sweep(in: directory,
                                 processExists: { _ in identity.exists },
                                 executableName: { _ in "cloudflared" },
                                 parentPID: { _ in 1 },
                                 startTime: { _ in identity.startTime },
                                 signal: { signals.record($0, $1) },
                                 after: { scheduled.after($0, $1) })
        XCTAssertEqual(signals.signals, [SIGTERM])
        XCTAssertTrue(recordExists(pid, in: directory))

        scheduled.runAll()
        XCTAssertEqual(signals.signals, [SIGTERM, SIGKILL])
        XCTAssertFalse(recordExists(pid, in: directory))
    }

    func testSweepRemovesRecordWithoutKillWhenProcessExitsAfterSIGTERM() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = ProcessIdentity(startTime: "100.000001")
        let pid: pid_t = 4242
        CloudflaredOrphans.record(pid: pid, in: directory, startTime: { _ in identity.startTime })
        let signals = SignalLog()
        let scheduled = ScheduledWork()

        CloudflaredOrphans.sweep(in: directory,
                                 processExists: { _ in identity.exists },
                                 executableName: { _ in "cloudflared" },
                                 parentPID: { _ in 1 },
                                 startTime: { _ in identity.startTime },
                                 signal: { signals.record($0, $1) },
                                 after: { scheduled.after($0, $1) })
        XCTAssertEqual(signals.signals, [SIGTERM])
        XCTAssertTrue(recordExists(pid, in: directory))

        identity.exists = false
        scheduled.runAll()
        XCTAssertEqual(signals.signals, [SIGTERM])
        XCTAssertFalse(recordExists(pid, in: directory))
    }

    func testSweepKeepsRecordWhenParentCannotBeRead() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pid: pid_t = 4242
        CloudflaredOrphans.record(pid: pid, in: directory, startTime: { _ in "100.000001" })
        let signals = SignalLog()
        let scheduled = ScheduledWork()

        CloudflaredOrphans.sweep(in: directory,
                                 processExists: { _ in true },
                                 executableName: { _ in "cloudflared" },
                                 parentPID: { _ in nil },
                                 startTime: { _ in "100.000001" },
                                 signal: { signals.record($0, $1) },
                                 after: { scheduled.after($0, $1) })
        XCTAssertTrue(signals.signals.isEmpty)
        XCTAssertFalse(scheduled.hasPending)
        XCTAssertTrue(recordExists(pid, in: directory))
    }

    func testSweepRemovesRecordForDeadPid() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        CloudflaredOrphans.record(pid: 999_999, in: directory)
        var checkedExecutable = false
        var checkedStartTime = false
        var signalled = false
        CloudflaredOrphans.sweep(in: directory,
                                 processExists: { _ in false },
                                 executableName: { _ in checkedExecutable = true; return "cloudflared" },
                                 parentPID: { _ in 1 },
                                 startTime: { _ in checkedStartTime = true; return "100.000001" },
                                 signal: { _, _ in signalled = true })
        XCTAssertFalse(recordExists(999_999, in: directory))
        XCTAssertFalse(checkedExecutable)
        XCTAssertFalse(checkedStartTime)
        XCTAssertFalse(signalled)
    }

    func testSweepIgnoresJunkRecordNames() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let names = ["abc", "0", "-3", "1.5", "999999999999999999999"]
        for name in names {
            FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: Data())
        }
        var called = false
        CloudflaredOrphans.sweep(in: directory,
                                 processExists: { _ in called = true; return false },
                                 executableName: { _ in called = true; return nil },
                                 parentPID: { _ in called = true; return 1 },
                                 startTime: { _ in called = true; return nil },
                                 signal: { _, _ in called = true })
        XCTAssertFalse(called)
        for name in names {
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path), name)
        }
    }

    func testSweepWithRealChecksDoesNotSignalSleepProcess() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let process = try spawnSleep()
        defer { stopProcess(process) }
        let pid = process.processIdentifier
        CloudflaredOrphans.record(pid: pid, in: directory)
        let recorded = try String(contentsOf: directory.appendingPathComponent(String(pid)), encoding: .utf8)
        XCTAssertEqual(recorded, CloudflaredOrphans.startTime(pid))
        XCTAssertNotNil(CloudflaredOrphans.startTime(pid))
        XCTAssertTrue(CloudflaredOrphans.processExists(pid))
        XCTAssertEqual(CloudflaredOrphans.executableName(pid), "sleep")
        XCTAssertEqual(CloudflaredOrphans.parentPID(pid), getpid())

        CloudflaredOrphans.sweep(in: directory)
        usleep(100_000)
        XCTAssertTrue(process.isRunning, "sleep is not cloudflared")
        XCTAssertTrue(recordExists(pid, in: directory), "a live parent keeps the record")
    }

    // MARK: Named tunnel parsing

    func testNamedTunnelHostnameNormalization() {
        XCTAssertEqual(RemoteNamedTunnel.normalizedHostname("terminal.example.com"), "terminal.example.com")
        XCTAssertEqual(RemoteNamedTunnel.normalizedHostname("  HTTPS://Terminal.Example.COM/  "), "terminal.example.com")
        XCTAssertEqual(RemoteNamedTunnel.normalizedHostname("a-b.example.co.uk"), "a-b.example.co.uk")
        XCTAssertEqual(RemoteNamedTunnel.normalizedHostname(String(repeating: "a", count: 63) + ".example.com"),
                       String(repeating: "a", count: 63) + ".example.com")

        let rejected = [
            "", " ", "localhost", "example", "trycloudflare.com", "terminal.trycloudflare.com",
            "https://trycloudflare.com/", "https://terminal.trycloudflare.com",
            "-bad.example.com", "bad-.example.com", "a..b.com", "terminal.example.com/path",
            "http://terminal.example.com", "127.0.0.1", "terminal.123",
            String(repeating: "a", count: 64) + ".example.com"
        ]
        for hostname in rejected {
            XCTAssertNil(RemoteNamedTunnel.normalizedHostname(hostname), hostname)
        }
    }

    func testNamedTunnelTokenExtraction() {
        let token = makeToken()
        XCTAssertEqual(RemoteNamedTunnel.token(in: token), token)
        XCTAssertEqual(RemoteNamedTunnel.token(in: "cloudflared service install \(token)"), token)
        XCTAssertEqual(RemoteNamedTunnel.token(in: "sudo cloudflared tunnel run --token='\(token)'"), token)
        XCTAssertNil(RemoteNamedTunnel.token(in: "garbage"))
        XCTAssertNil(RemoteNamedTunnel.token(in: ""))
        XCTAssertNil(RemoteNamedTunnel.token(in: "https://abc.trycloudflare.com"))
        XCTAssertNil(RemoteNamedTunnel.token(in: Data("not json".utf8).base64EncodedString()))
        XCTAssertNil(RemoteNamedTunnel.token(in: Data("{\"a\":\"x\"}".utf8).base64EncodedString()))
        XCTAssertNil(RemoteNamedTunnel.token(in: Data("{\"a\":\"x\",\"t\":\"y\",\"s\":\"\"}".utf8).base64EncodedString()))
    }

    func testNamedRouteUsesSharedConstants() {
        let temporary = RemoteRoute.temporary
        XCTAssertNil(temporary.port)
        XCTAssertEqual(temporary.readyTimeout, 1800)
        XCTAssertEqual(temporary.unreachableMessage,
                       "Cloudflare did not publish the tunnel address within 30 minutes. Try again.")

        let named = RemoteRoute.named("terminal.example.com")
        XCTAssertEqual(named.port, RemoteNamedTunnel.servicePort)
        XCTAssertEqual(named.readyTimeout, 60)
        XCTAssertEqual(named.unreachableMessage,
                       "terminal.example.com did not answer. In the Cloudflare dashboard, check that this tunnel publishes it with the service http://127.0.0.1:47831.")
        XCTAssertEqual(named.portInUseMessage,
                       "Port 47831 is in use by another app. Remote Control needs it for terminal.example.com.")
        XCTAssertNil(temporary.portInUseMessage)
        let created = RemoteRoute.named("terminal.example.com", anyPort: true)
        XCTAssertNil(created.port, "a tunnel AkiTTY created takes any free port")
        XCTAssertNil(created.portInUseMessage)
        XCTAssertFalse(created.unreachableMessage.contains("47831"), created.unreachableMessage)
    }

    // MARK: Settings

    func testSettingsSaveRemoveAndEmptyTokenKeepsSavedToken() throws {
        let suite = "AkittyKitTests.RemoteNamedTunnel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryTokenStore()
        let settings = RemoteNamedTunnelSettings(defaults: defaults, store: store)
        XCTAssertNil(settings.hostname)
        XCTAssertNil(settings.tunnel)

        let token = makeToken()
        try settings.save(hostname: "https://Terminal.Example.com/", token: "cloudflared service install \(token)")
        XCTAssertEqual(settings.hostname, "terminal.example.com")
        XCTAssertEqual(store.token, token)
        XCTAssertEqual(settings.tunnel?.hostname, "terminal.example.com")
        XCTAssertEqual(try settings.tunnel?.readToken(), token)

        // A blank token keeps the saved one, so the host name can be corrected without it.
        try settings.save(hostname: "other.example.com", token: "   ")
        XCTAssertEqual(settings.hostname, "other.example.com")
        XCTAssertEqual(store.token, token)

        XCTAssertThrowsError(try settings.save(hostname: "bad host", token: token)) {
            XCTAssertEqual($0 as? RemoteNamedTunnelSettings.InputError, .hostname)
        }
        XCTAssertThrowsError(try settings.save(hostname: "ok.example.com", token: "garbage")) {
            XCTAssertEqual($0 as? RemoteNamedTunnelSettings.InputError, .token)
        }

        try settings.remove()
        XCTAssertNil(settings.hostname)
        XCTAssertNil(store.token)
        XCTAssertNil(settings.tunnel)

        try settings.save(hostname: "saved.example.com", token: token)
        let reloaded = RemoteNamedTunnelSettings(defaults: defaults, store: InMemoryTokenStore(token: token))
        XCTAssertEqual(reloaded.hostname, "saved.example.com")
    }

    // MARK: Named tunnel token read

    /// A keychain prompt must not block Stop: the token is read off the tunnel's queue.
    func testStopDuringNamedTokenReadReturnsAtOnceAndStartsNothing() {
        let readStarted = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        // Other test processes create their own folders beside this one, so look for this token only.
        let token = UUID().uuidString
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: {
            readStarted.signal()
            _ = releaseRead.wait(timeout: .now() + 5)
            return token
        })
        let temporary = FileManager.default.temporaryDirectory
        let tunnel = CloudflaredTunnel(named: named)
        let callbacks = ResultBox<Int>()
        tunnel.start(port: RemoteNamedTunnel.servicePort, ready: { _ in
            callbacks.store(1)
        }, exited: { _ in
            callbacks.store(1)
        })
        XCTAssertEqual(readStarted.wait(timeout: .now() + 2), .success)
        let startedAt = Date()
        tunnel.stop()
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1,
                          "stop must not wait for the keychain read")
        XCTAssertNil(callbacks.current)
        releaseRead.signal()
        usleep(200_000)
        XCTAssertNil(callbacks.current, "a stopped tunnel must not start after the token read finishes")
        let written = ((try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? []).filter {
            guard $0.hasPrefix("akitty-cloudflared-") else { return false }
            let file = temporary.appendingPathComponent($0).appendingPathComponent("token")
            return (try? String(contentsOf: file, encoding: .utf8)) == token
        }
        XCTAssertEqual(written, [], "a stopped tunnel must not write its token file")
        tunnel.stop()
    }

    func testNamedStartupTokenIsDiscardedAfterReachability() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("sleep 30", to: root)
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: { "token" })
        let tunnel = CloudflaredTunnel(named: named, startupTimeout: 0.05,
                                       locateBinary: { binary }, temporaryRoot: root)
        defer { tunnel.stop() }
        let ready = expectation(description: "named tunnel reports its existing address")
        let result = ResultBox<Result<URL, Error>>()
        tunnel.start(port: 47831, ready: {
            result.store($0)
            ready.fulfill()
        }, exited: { _ in })
        await fulfillment(of: [ready], timeout: 2)
        guard case .success = try XCTUnwrap(result.current) else {
            return XCTFail("the running named tunnel should report its address")
        }
        func tokenDirectories() -> [String] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            return names.filter { name in
                name.hasPrefix("akitty-cloudflared-")
                    && FileManager.default.fileExists(atPath: root.appendingPathComponent(name).appendingPathComponent("token").path)
            }
        }
        XCTAssertEqual(tokenDirectories().count, 1, "a slow wrapper can still need its token after the startup timeout")
        tunnel.discardStartupSecrets()
        for _ in 0..<50 {
            if tokenDirectories().isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(tokenDirectories(), [], "confirmed reachability discards the token")
    }

    func testNamedTimeoutRejectsAnUnterminatedTokenError() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("printf 'tunnel token is not valid'; sleep 30", to: root)
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: { "token" })
        let tunnel = CloudflaredTunnel(named: named, startupTimeout: 0.2,
                                       locateBinary: { binary }, temporaryRoot: root)
        defer { tunnel.stop() }
        let ready = expectation(description: "an unterminated rejection fails before named success")
        let result = ResultBox<Result<URL, Error>>()
        tunnel.start(port: 47831, ready: {
            result.store($0)
            ready.fulfill()
        }, exited: { _ in })
        await fulfillment(of: [ready], timeout: 2)
        guard case .failure(let error) = try XCTUnwrap(result.current) else {
            return XCTFail("a token rejection must not become a successful named tunnel")
        }
        XCTAssertEqual(error as? RemoteTunnelError, .tokenRejected)
    }

    func testQuickTimeoutPreservesABufferedTunnelURL() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("printf 'https://brave-cat.trycloudflare.com'; sleep 30", to: root)
        let tunnel = CloudflaredTunnel(startupTimeout: 0.2, locateBinary: { binary }, temporaryRoot: root)
        defer { tunnel.stop() }
        let ready = expectation(description: "a buffered quick-tunnel URL beats the timeout error")
        let result = ResultBox<Result<URL, Error>>()
        tunnel.start(port: 47831, ready: {
            result.store($0)
            ready.fulfill()
        }, exited: { _ in })
        await fulfillment(of: [ready], timeout: 2)
        guard case .success(let url) = try XCTUnwrap(result.current) else {
            return XCTFail("a complete URL without a newline must not time out")
        }
        XCTAssertEqual(url.host, "brave-cat.trycloudflare.com")
    }

    func testNamedTunnelReportsTokenRejectionAfterAddressFallback() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("sleep 0.25; echo 'invalid token' >&2; exit 1", to: root)
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: { "token" })
        let tunnel = CloudflaredTunnel(named: named, startupTimeout: 0.05,
                                       locateBinary: { binary }, temporaryRoot: root)
        defer { tunnel.stop() }
        let ready = expectation(description: "the address is available for probing")
        let exited = expectation(description: "the saved token was rejected")
        let reason = ResultBox<RemoteTunnelError>()
        tunnel.start(port: 47831, ready: { result in
            if case .failure(let error) = result { XCTFail(error.localizedDescription) }
            ready.fulfill()
        }, exited: {
            reason.store($0)
            exited.fulfill()
        })
        await fulfillment(of: [ready, exited], timeout: 2, enforceOrder: true)
        XCTAssertEqual(reason.current, .tokenRejected)
    }

    func testNamedTimeoutKeepsAPartialRegistrationForLaterCompletion() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("printf 'Registered tunnel '; sleep 0.15; echo 'connection'; sleep 30", to: root)
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: { "token" })
        let tunnel = CloudflaredTunnel(named: named, startupTimeout: 0.05,
                                       locateBinary: { binary }, temporaryRoot: root)
        defer { tunnel.stop() }
        let registered = expectation(description: "the completed registration line is not truncated")
        tunnel.observeRegistration { registered.fulfill() }
        tunnel.start(port: 47831, ready: { _ in }, exited: { _ in })
        await fulfillment(of: [registered], timeout: 2)
    }

    func testNamedTimeoutReportsALiveProcessWithClosedOutput() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("exec 1>&- 2>&-; sleep 30", to: root)
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: { "token" })
        let tunnel = CloudflaredTunnel(named: named, startupTimeout: 0.05,
                                       locateBinary: { binary }, temporaryRoot: root)
        defer { tunnel.stop() }
        let ready = expectation(description: "a live named tunnel does not hang when its output closes")
        tunnel.start(port: 47831, ready: { _ in
            ready.fulfill()
        }, exited: { _ in })
        await fulfillment(of: [ready], timeout: 2)
    }

    func testQuickTimeoutUsesTheExitStatusWhenTheProcessAlreadyExited() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("sleep 30 & echo $! > \"$HOME/child.pid\"; exit 1", to: root)
        let tunnel = CloudflaredTunnel(startupTimeout: 0.2, locateBinary: { binary }, temporaryRoot: root)
        defer {
            tunnel.stop()
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] {
                let file = root.appendingPathComponent(name).appendingPathComponent("child.pid")
                guard let text = try? String(contentsOf: file, encoding: .utf8),
                      let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
                kill(pid, SIGKILL)
            }
        }
        let ready = expectation(description: "an exited quick tunnel reports its status")
        let result = ResultBox<Result<URL, Error>>()
        tunnel.start(port: 47831, ready: {
            result.store($0)
            ready.fulfill()
        }, exited: { _ in })
        await fulfillment(of: [ready], timeout: 2)
        guard case .failure(let error) = try XCTUnwrap(result.current) else {
            return XCTFail("an exited quick tunnel must fail")
        }
        XCTAssertEqual(error as? RemoteTunnelError, .exited(1))
    }

    func testStopRemovesTheTokenButKeepsTheHomeUntilCloudflaredExits() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("echo $$ > \"$HOME/cloudflared.pid\"; trap '' TERM; while :; do sleep 1; done", to: root)
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: { "token" })
        let tunnel = CloudflaredTunnel(named: named, startupTimeout: 5,
                                       locateBinary: { binary }, temporaryRoot: root)
        defer { tunnel.stop() }
        tunnel.start(port: 47831, ready: { _ in }, exited: { _ in })
        var home: URL?
        var pid: Int32?
        for _ in 0..<50 {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix("akitty-cloudflared-") {
                let directory = root.appendingPathComponent(name)
                guard let text = try? String(contentsOf: directory.appendingPathComponent("cloudflared.pid"), encoding: .utf8),
                      let child = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
                home = directory
                pid = child
            }
            if pid != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let runningHome = try XCTUnwrap(home)
        let child = try XCTUnwrap(pid)

        tunnel.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: runningHome.appendingPathComponent("token").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: runningHome.path), "a live child keeps its HOME and TMPDIR")
        kill(child, SIGKILL)
        for _ in 0..<50 {
            if !FileManager.default.fileExists(atPath: runningHome.path) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: runningHome.path), "exit completes directory cleanup")
    }

    func testReleasingATunnelStopsItsChildAndCleansUpWithoutAnExplicitStop() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("echo $$ > \"$HOME/cloudflared.pid\"; trap '' TERM; while :; do sleep 1; done", to: root)
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: { "token" })
        var tunnel: CloudflaredTunnel? = CloudflaredTunnel(named: named, startupTimeout: 5,
                                                           locateBinary: { binary }, temporaryRoot: root)
        weak let released = tunnel
        tunnel?.start(port: 47831, ready: { _ in }, exited: { _ in })
        var home: URL?
        var pid: Int32?
        for _ in 0..<50 {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix("akitty-cloudflared-") {
                let directory = root.appendingPathComponent(name)
                guard let text = try? String(contentsOf: directory.appendingPathComponent("cloudflared.pid"), encoding: .utf8),
                      let child = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
                home = directory
                pid = child
            }
            if pid != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let runningHome = try XCTUnwrap(home)
        let child = try XCTUnwrap(pid)

        tunnel = nil
        XCTAssertNil(released)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runningHome.appendingPathComponent("token").path))
        kill(child, SIGKILL)
        for _ in 0..<50 {
            if !FileManager.default.fileExists(atPath: runningHome.path) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: runningHome.path))
    }

    func testNamedStartupTimeoutFinishesWhenADescendantHoldsThePipeOpen() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("echo 'tunnel token is not valid' >&2; sleep 30 & echo $! > \"$HOME/child.pid\"; exit 1", to: root)
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: { "token" })
        let tunnel = CloudflaredTunnel(named: named, startupTimeout: 0.2,
                                       locateBinary: { binary }, temporaryRoot: root)
        defer {
            tunnel.stop()
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] {
                let file = root.appendingPathComponent(name).appendingPathComponent("child.pid")
                guard let text = try? String(contentsOf: file, encoding: .utf8),
                      let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
                kill(pid, SIGKILL)
            }
        }
        let ready = expectation(description: "an exited parent cannot wait forever for an inherited pipe")
        let result = ResultBox<Result<URL, Error>>()
        tunnel.start(port: 47831, ready: {
            result.store($0)
            ready.fulfill()
        }, exited: { _ in })
        await fulfillment(of: [ready], timeout: 1)
        guard case .failure(let error) = try XCTUnwrap(result.current) else {
            return XCTFail("an exited cloudflared parent must report its failure")
        }
        XCTAssertEqual(error as? RemoteTunnelError, .tokenRejected, "the final drain preserves unread stderr")
    }

    func testExitAfterReadinessFinishesWhenADescendantHoldsThePipeOpen() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("echo 'Registered tunnel connection'; sleep 30 & echo $! > \"$HOME/child.pid\"; exit 1", to: root)
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: { "token" })
        let tunnel = CloudflaredTunnel(named: named, startupTimeout: 5,
                                       locateBinary: { binary }, temporaryRoot: root)
        defer {
            tunnel.stop()
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] {
                let file = root.appendingPathComponent(name).appendingPathComponent("child.pid")
                guard let text = try? String(contentsOf: file, encoding: .utf8),
                      let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
                kill(pid, SIGKILL)
            }
        }
        let ready = expectation(description: "named tunnel becomes ready")
        let exited = expectation(description: "exit is reported despite the inherited pipe")
        let status = ResultBox<RemoteTunnelError>()
        tunnel.start(port: 47831, ready: { _ in
            ready.fulfill()
        }, exited: {
            status.store($0)
            exited.fulfill()
        })
        await fulfillment(of: [ready], timeout: 2)
        await fulfillment(of: [exited], timeout: 2)
        XCTAssertEqual(status.current, .exited(1))
    }

    func testTokenRejectionIsNotLostWhenCloudflaredExitsImmediately() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try writeCloudflaredScript("printf 'tunnel token is not valid' >&2; exit 1", to: root)
        let named = RemoteNamedTunnel(hostname: "terminal.example.com", readToken: { "token" })
        for _ in 0..<12 {
            let tunnel = CloudflaredTunnel(named: named, startupTimeout: 1,
                                           locateBinary: { binary }, temporaryRoot: root)
            let ready = expectation(description: "rejected token reports an error")
            let result = ResultBox<Result<URL, Error>>()
            tunnel.start(port: 47831, ready: {
                result.store($0)
                ready.fulfill()
            }, exited: { _ in })
            await fulfillment(of: [ready], timeout: 2)
            guard case .failure(let error) = try XCTUnwrap(result.current) else {
                return XCTFail("an invalid token must fail")
            }
            XCTAssertEqual(error as? RemoteTunnelError, .tokenRejected)
            tunnel.stop()
        }
    }

    // MARK: Loopback server fixed port

    func testFixedPortInUseReportsFailureWithinTwoSeconds() async throws {
        let occupied = try occupiedLoopbackPort()
        defer { Darwin.close(occupied.descriptor) }
        let server = RemoteLoopbackServer()
        defer { server.stop() }
        let box = ResultBox<Result<UInt16, Error>>()
        let finished = expectation(description: "start reports failure")
        let startedAt = Date()
        server.start(port: occupied.port) { result in
            box.store(result)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2)
        guard case .failure = try XCTUnwrap(box.current) else {
            return XCTFail("a busy fixed port must fail")
        }
    }

    func testFixedPortFreeWorksAndCanRestartWithPhoneConnected() async throws {
        let port = try freeLoopbackPort()
        let firstDelegate = UpgradeDelegate()
        let first = RemoteLoopbackServer(delegate: firstDelegate)
        let firstResult = await start(first, port: port)
        guard case .success(let firstPort) = firstResult else {
            first.stop()
            return XCTFail("the free fixed port must start: \(firstResult)")
        }
        XCTAssertEqual(firstPort, port)

        let phone = try RawClient(port: port)
        defer { phone.close() }
        try phone.send("GET / HTTP/1.1\r\nHost: terminal.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
        XCTAssertEqual(firstDelegate.opened.wait(timeout: .now() + 2), .success)

        let second = RemoteLoopbackServer()
        first.stop()
        let secondResult = await start(second, port: port)
        defer {
            second.stop()
            first.stop()
        }
        guard case .success(let secondPort) = secondResult else {
            return XCTFail("the port must be reusable right after stop: \(secondResult)")
        }
        XCTAssertEqual(secondPort, port)
    }

    func testAddressInUseMatchesOnlyEADDRINUSE() {
        XCTAssertTrue(RemoteLoopbackServer.isAddressInUse(NWError.posix(.EADDRINUSE)))
        XCTAssertFalse(RemoteLoopbackServer.isAddressInUse(NWError.posix(.EACCES)))
        let addressInUse = NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXErrorCode.EADDRINUSE.rawValue))
        XCTAssertTrue(RemoteLoopbackServer.isAddressInUse(addressInUse))
        let permissionDenied = NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXErrorCode.EACCES.rawValue))
        XCTAssertFalse(RemoteLoopbackServer.isAddressInUse(permissionDenied))
        XCTAssertFalse(RemoteLoopbackServer.isAddressInUse(
            NSError(domain: "test", code: Int(POSIXErrorCode.EADDRINUSE.rawValue))))
    }

    // MARK: Panel

    func testPublishingPanelShowsNamedHostnameAndHidesCloudflareDetail() throws {
        _ = NSApplication.shared
        let panel = RemoteControlPanel()
        defer { panel.close() }
        panel.namedHostname = "terminal.example.com"
        panel.orderFrontRegardless()
        let since = Date().addingTimeInterval(-65)
        panel.render(.publishingAddress(since: since))
        XCTAssertTrue(panel.publishElapsedText.hasPrefix("Waiting for terminal.example.com to answer… 1:05"),
                      panel.publishElapsedText)
        let detail = allSubviews(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTextField }.first {
            $0.stringValue == RemoteControlPanel.publishingDetail
        }
        XCTAssertEqual(detail?.isHidden, true)
        let plain = RemoteControlPanel.publishingText(since: since, now: Date())
        XCTAssertTrue(plain.hasPrefix("Waiting for Cloudflare to publish the address… 1:05"), plain)
        let named = RemoteControlPanel.publishingText(since: since, now: Date(), hostname: "terminal.example.com")
        XCTAssertTrue(named.hasPrefix("Waiting for terminal.example.com to answer… 1:05"), named)
    }

    func testFailedNamedPanelOffersTemporaryAddressOnlyWhenCloudflaredIsInstalled() throws {
        _ = NSApplication.shared
        let panel = RemoteControlPanel()
        defer { panel.close() }
        var clicks = 0
        panel.onUseTemporaryAddress = { clicks += 1 }
        panel.namedHostname = "terminal.example.com"
        panel.render(.failed("terminal.example.com did not answer."), download: .idle)
        let temporary = try XCTUnwrap(buttons(in: panel).first { $0.title == "Use Temporary Address" })
        XCTAssertFalse(temporary.isHidden)
        XCTAssertNotNil(buttons(in: panel).first { $0.title == "Retry" })
        temporary.performClick(nil)
        XCTAssertEqual(clicks, 1)

        panel.render(.failed(RemoteTunnelError.notInstalledMessage), download: .idle)
        XCTAssertTrue(buttons(in: panel).first { $0.title == "Use Temporary Address" }?.isHidden ?? true)

        panel.namedHostname = nil
        panel.render(.failed("something else"), download: .idle)
        XCTAssertTrue(buttons(in: panel).first { $0.title == "Use Temporary Address" }?.isHidden ?? true)
    }

    func testStaleTokenFilesAreRemovedAndNewOnesKept() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("akitty-cloudflared-\(UUID().uuidString)/token")
        let new = root.appendingPathComponent("akitty-cloudflared-\(UUID().uuidString)/token")
        let other = root.appendingPathComponent("akitty-cloudflared-other/token")
        for file in [old, new, other] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("secret".utf8).write(to: file)
        }
        for file in [old, other] {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: file.path)
        }
        CloudflaredTunnel.sweepStaleTokens(in: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.deletingLastPathComponent().path), "an empty stale directory is removed too")
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.path), "a tunnel that is starting still needs its token")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testCopyLinkCopiesThePairingLinkAsConcealed() throws {
        _ = NSApplication.shared
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let panel = RemoteControlPanel(pairingPasteboard: pasteboard)
        defer { panel.close() }
        panel.render(.waitingForScan(qrURL: URL(string: "https://tunnel.example/#pair")!))
        try XCTUnwrap(buttons(in: panel).first { $0.title == "Copy Link" }).performClick(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), "https://tunnel.example/#pair")
        XCTAssertEqual(pasteboard.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")), true)
    }

    func testOwnAddressHintWaitsThirtySecondsAndSkipsABackgroundShare() throws {
        _ = NSApplication.shared
        let panel = RemoteControlPanel()
        defer { panel.close() }
        let quiet = Date().addingTimeInterval(-31)

        panel.render(.publishingAddress(since: Date()))
        XCTAssertFalse(panel.showsOwnAddressHint)

        panel.render(.publishingAddress(since: quiet))
        XCTAssertTrue(panel.showsOwnAddressHint)
        XCTAssertFalse(buttons(in: panel).first { $0.title == "Set Up Your Own Address…" }?.isHidden ?? true)

        panel.namedHostname = "terminal.example.com"
        panel.render(.publishingAddress(since: quiet))
        XCTAssertFalse(panel.showsOwnAddressHint)

        panel.namedHostname = nil
        panel.render(.publishingAddress(since: quiet))
        for problem in [RemoteWaitProblem.notConnected, .dnsUnreachable, .notAnswering] {
            panel.apply(waitProblem: problem)
            XCTAssertFalse(panel.showsOwnAddressHint, "\(problem)")
        }
        panel.apply(waitProblem: .unpublished)
        XCTAssertTrue(panel.showsOwnAddressHint)

        panel.ownAddress = { ("mine.example.com", false) }
        panel.render(.publishingAddress(since: quiet))
        let use = buttons(in: panel).first { $0.title == "Use mine.example.com Now" }
        XCTAssertEqual(use?.isHidden, false)
        XCTAssertFalse(panel.showsOwnAddressHint)

        panel.ownAddress = { ("mine.example.com", true) }
        panel.render(.publishingAddress(since: quiet))
        XCTAssertFalse(panel.showsOwnAddressHint)
        XCTAssertTrue(buttons(in: panel).first { $0.title == "Use mine.example.com Now" }?.isHidden ?? true)
        XCTAssertTrue(allSubviews(try XCTUnwrap(panel.contentView)).contains {
            ($0 as? NSTextField)?.stringValue == RemoteControlPanel.ownAddressBusyDetail
        }, "the panel says why this phone waits for a temporary address")

        panel.ownAddress = { (nil, false) }
        panel.render(.failed(RemoteRoute.temporary.unreachableMessage))
        XCTAssertTrue(panel.showsOwnAddressHint)

        panel.backgroundTitle = "Workspace"
        panel.ownAddress = { ("mine.example.com", false) }
        panel.render(.publishingAddress(since: quiet))
        XCTAssertFalse(panel.showsOwnAddressHint)
        XCTAssertTrue(buttons(in: panel).first { $0.title == "Use mine.example.com Now" }?.isHidden ?? true)
        panel.render(.failed(RemoteRoute.temporary.unreachableMessage))
        XCTAssertFalse(panel.showsOwnAddressHint)
    }
}

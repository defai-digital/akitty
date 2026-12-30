import XCTest
import AppKit
import Darwin
@testable import AkittyKit

private enum RawSocketError: Error {
    case socket(Int32)
    case connect(Int32)
    case write(Int32)
    case read(Int32)
    case eof
    case badResponse
}

private final class RawSocket: @unchecked Sendable {
    private var fd: Int32
    private let queue = DispatchQueue(label: "akitty.tests.remote.socket")
    private var inbox: [UInt8] = []
    private var channel: RemoteSecureChannel?

    init(port: UInt16) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw RawSocketError.socket(errno) }
        fd = descriptor
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            fd = -1
            throw RawSocketError.connect(code)
        }
    }

    deinit {
        if fd >= 0 { Darwin.close(fd) }
    }

    func disconnect() {
        queue.sync {
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
        }
    }

    func writeSync(_ data: Data) throws {
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let sent = bytes[offset...].withUnsafeBytes { buffer -> Int in
                Darwin.send(fd, buffer.baseAddress, buffer.count, 0)
            }
            guard sent > 0 else { throw RawSocketError.write(errno) }
            offset += sent
        }
    }

    func readChunkSync() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = bytes.withUnsafeMutableBytes { buffer in
            Darwin.recv(fd, buffer.baseAddress, buffer.count, 0)
        }
        if count < 0 { throw RawSocketError.read(errno) }
        if count == 0 { throw RawSocketError.eof }
        return Data(bytes[0..<count])
    }

    func sendText(_ text: String) async throws {
        let frame: Data
        if let channel {
            frame = Self.clientFrame(opcode: 2, payload: try XCTUnwrap(channel.seal(Data(text.utf8))))
        } else {
            frame = Self.clientFrame(opcode: 1, payload: Data(text.utf8))
        }
        try await sendFrame(frame)
    }

    /// Swap nonces so that `sendText` and `readFrame` carry the encrypted protocol from here on.
    func secure(fragment: String) throws {
        let nonce = RemoteTestPhone.makeNonce()
        try writeSync(Self.clientFrame(opcode: 1, payload: RemoteTestPhone.keyMessage(nonce: nonce)))
        let reply = try readFrameSync()
        XCTAssertEqual(reply.0, 1)
        channel = try RemoteTestPhone.channel(fragment: fragment, phoneNonce: nonce, reply: reply.1)
    }

    func sendFrame(_ frame: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.writeSync(frame)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func readFrame() async throws -> (opcode: UInt8, payload: Data) {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(UInt8, Data), Error>) in
            queue.async {
                do {
                    let frame = try self.readFrameSync()
                    continuation.resume(returning: frame)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func readFrameSync() throws -> (UInt8, Data) {
        while inbox.count < 2 { inbox.append(contentsOf: try readChunkSync()) }
        let first = inbox[0], second = inbox[1]
        let opcode = first & 0x0f
        let masked = second & 0x80 != 0
        var length = Int(second & 0x7f)
        var offset = 2
        if length == 126 {
            while inbox.count < offset + 2 { inbox.append(contentsOf: try readChunkSync()) }
            length = Int(inbox[2]) << 8 | Int(inbox[3])
            offset = 4
        } else if length == 127 {
            while inbox.count < offset + 8 { inbox.append(contentsOf: try readChunkSync()) }
            var value: UInt64 = 0
            for index in 0..<8 { value = value << 8 | UInt64(inbox[offset + index]) }
            guard value <= UInt64(Int.max) else { throw RawSocketError.badResponse }
            length = Int(value)
            offset = 10
        }
        var mask: [UInt8] = []
        if masked {
            while inbox.count < offset + 4 { inbox.append(contentsOf: try readChunkSync()) }
            mask = Array(inbox[offset..<(offset + 4)])
            offset += 4
        }
        while inbox.count < offset + length { inbox.append(contentsOf: try readChunkSync()) }
        var payload = Array(inbox[offset..<(offset + length)])
        if masked {
            for index in payload.indices { payload[index] ^= mask[index & 3] }
        }
        inbox.removeFirst(offset + length)
        // Callers see the message as the text it was before sealing.
        if opcode == 2, let channel { return (1, try XCTUnwrap(channel.open(Data(payload)))) }
        return (opcode, Data(payload))
    }

    static func clientFrame(opcode: UInt8, payload: Data, mask: [UInt8] = [0x12, 0x34, 0x56, 0x78]) -> Data {
        var frame = Data([0x80 | opcode])
        let count = payload.count
        if count <= 125 {
            frame.append(0x80 | UInt8(count))
        } else if count <= 65535 {
            frame.append(0x80 | 126)
            frame.append(UInt8(count >> 8))
            frame.append(UInt8(count & 0xff))
        } else {
            frame.append(0x80 | 127)
            let value = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
            }
        }
        frame.append(contentsOf: mask)
        let bytes = [UInt8](payload)
        for index in bytes.indices { frame.append(bytes[index] ^ mask[index & 3]) }
        return frame
    }
}

private struct RawHTTPResponse {
    let status: Int
    let headers: [String: String]
    let body: Data

    init(_ data: Data) throws {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else { throw RawSocketError.badResponse }
        let head = String(decoding: data[..<separator.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { throw RawSocketError.badResponse }
        let parts = first.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let status = Int(parts[1]) else { throw RawSocketError.badResponse }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        self.status = status
        self.headers = headers
        body = Data(data[separator.upperBound...])
    }
}

private final class FakeTunnel: RemoteTunnel {
    var port: UInt16?
    var starts = 0
    var stops = 0
    var terminationStops = 0
    var onStop: (() -> Void)?
    private var exited: ((RemoteTunnelError) -> Void)?
    let url: URL
    private let startError: RemoteTunnelError?

    init(url: URL = URL(string: "https://test-tunnel.trycloudflare.com")!, startError: RemoteTunnelError? = nil) {
        self.url = url
        self.startError = startError
    }

    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (RemoteTunnelError) -> Void) {
        starts += 1
        self.port = port
        self.exited = exited
        if let startError {
            ready(.failure(startError))
        } else {
            ready(.success(url))
        }
    }

    func stop() {
        stops += 1
        onStop?()
    }

    func stopForTermination() {
        terminationStops += 1
        onStop?()
    }

    func exit(_ status: Int32) {
        exited?(.exited(status))
    }
}

private final class RegisteringTunnel: RemoteTunnel {
    private var handler: (() -> Void)?
    private var exited: ((RemoteTunnelError) -> Void)?

    func observeRegistration(_ handler: @escaping () -> Void) { self.handler = handler }
    func register() { handler?() }

    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (RemoteTunnelError) -> Void) {
        self.exited = exited
        ready(.success(URL(string: "https://test-tunnel.trycloudflare.com")!))
    }

    func stop() {}
    func stopForTermination() {}
}

private final class PauseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resume: (() -> Void)?
    private var pending = false

    func pause(_: TimeInterval) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if pending {
                pending = false
                lock.unlock()
                cont.resume()
                return
            }
            resume = { cont.resume() }
            lock.unlock()
        }
    }

    func fire() {
        lock.lock()
        let resume = self.resume
        self.resume = nil
        if resume == nil { pending = true }
        lock.unlock()
        resume?()
    }
}

private final class ImmediateReadiness: RemoteTunnelReadiness {
    func waitUntilReachable(host: String, timeout: TimeInterval, progress: @escaping (RemoteTunnelWait) -> Void, completion: @escaping (Bool) -> Void) {
        completion(true)
    }

    func cancel() {}
}

private final class HoldingReadiness: RemoteTunnelReadiness {
    private(set) var host: String?
    private(set) var timeout: TimeInterval?
    private(set) var cancels = 0
    var onWait: (() -> Void)?
    private var completion: ((Bool) -> Void)?
    private var cancelledCompletion: ((Bool) -> Void)?

    var isWaiting: Bool { completion != nil }

    private(set) var progress: ((RemoteTunnelWait) -> Void)?

    func waitUntilReachable(host: String, timeout: TimeInterval, progress: @escaping (RemoteTunnelWait) -> Void, completion: @escaping (Bool) -> Void) {
        self.host = host
        self.timeout = timeout
        self.progress = progress
        self.completion = completion
        onWait?()
    }

    func report(_ wait: RemoteTunnelWait) {
        progress?(wait)
    }

    func complete(_ reachable: Bool) {
        let callback = completion
        completion = nil
        callback?(reachable)
    }

    func cancel() {
        cancels += 1
        cancelledCompletion = completion
        completion = nil
    }

    /// Delivers a result even though the session cancelled the wait, to prove late results are ignored.
    func completeAfterCancel(_ reachable: Bool) {
        let callback = cancelledCompletion
        cancelledCompletion = nil
        callback?(reachable)
    }
}

private final class InputLog: @unchecked Sendable {
    var result: RemoteInputResult = .sent
    var values: [String] = []
    var pastes: [Bool] = []
    var onInput: (() -> Void)?
}

private final class OnceFlag: @unchecked Sendable {
    var value = false
}

private final class TestClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_700_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

private func sendRawHTTP(port: UInt16, raw: String) async throws -> RawHTTPResponse {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RawHTTPResponse, Error>) in
        DispatchQueue.global().async {
            do {
                let socket = try RawSocket(port: port)
                try socket.writeSync(Data(raw.utf8))
                var response = Data()
                while true {
                    do {
                        response.append(try socket.readChunkSync())
                    } catch RawSocketError.eof {
                        break
                    }
                }
                continuation.resume(returning: try RawHTTPResponse(response))
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

private func openRawWebSocket(port: UInt16, raw: String) async throws -> (socket: RawSocket, response: RawHTTPResponse) {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(RawSocket, RawHTTPResponse), Error>) in
        DispatchQueue.global().async {
            do {
                let socket = try RawSocket(port: port)
                try socket.writeSync(Data(raw.utf8))
                var header = Data()
                let separator = Data("\r\n\r\n".utf8)
                while header.range(of: separator) == nil {
                    header.append(try socket.readChunkSync())
                }
                let response = try RawHTTPResponse(header)
                if response.status == 101, let fragment = RemoteTestPhone.fragment(forUpgrade: raw) {
                    try socket.secure(fragment: fragment)
                }
                continuation.resume(returning: (socket, response))
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

private func readJSON(_ socket: RawSocket) async throws -> [String: Any] {
    let frame = try await socket.readFrame()
    XCTAssertEqual(frame.opcode, 1)
    let raw = try JSONSerialization.jsonObject(with: frame.payload)
    return try XCTUnwrap(raw as? [String: Any])
}

private func readClose(_ socket: RawSocket) async throws -> (code: UInt16, reason: String) {
    let frame = try await socket.readFrame()
    XCTAssertEqual(frame.opcode, 8)
    let payload = [UInt8](frame.payload)
    guard payload.count >= 2 else { throw RawSocketError.badResponse }
    let code = UInt16(payload[0]) << 8 | UInt16(payload[1])
    return (code: code, reason: String(decoding: payload.dropFirst(2), as: UTF8.self))
}

/// Reads the next non-`panes` message; pane-list updates accompany title changes.
private func readScreen(_ socket: RawSocket) async throws -> [String: Any] {
    while true {
        let message = try await readJSON(socket)
        if message["t"] as? String == "panes" { continue }
        return message
    }
}

private func httpRequest(_ method: String, _ path: String, host: String,
                         headers: [(String, String)] = [], body: String = "") -> String {
    var lines = ["\(method) \(path) HTTP/1.1", "Host: \(host)"]
    for (name, value) in headers { lines.append("\(name): \(value)") }
    if method == "POST" { lines.append("Content-Length: \(body.utf8.count)") }
    return lines.joined(separator: "\r\n") + "\r\n\r\n" + body
}

private func upgradeRequest(host: String, origin: String?, cookie: String?) -> String {
    var lines = ["GET /ws HTTP/1.1", "Host: \(host)", "Upgrade: websocket", "Connection: Upgrade",
                 "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version: 13"]
    if let origin { lines.append("Origin: \(origin)") }
    if let cookie { lines.append("Cookie: \(RemotePairing.cookieName)=\(cookie)") }
    return lines.joined(separator: "\r\n") + "\r\n\r\n"
}

private func makeSnapshot(title: String, offset: Int = 0, agent: Bool = false) throws -> Snapshot {
    let controlField = agent ? "\"control\": {\"owner\": \"agent:test\", \"agent\": true, \"audit_seq\": 1}," : ""
    let json = """
    {
      "changed": true,
      "revision": 1,
      "cols": 4,
      "rows": 1,
      "title": "\(title)",
      \(controlField)
      "cells": [[0, 0, "A", 1122867, 4478310, 0]],
      "lines": ["A   "],
      "cursor": {"row": 0, "col": 1, "visible": true},
      "bracketed_paste": false,
      "app_cursor": false,
      "mouse_mode": false,
      "mouse_sgr": false,
      "mouse_drag": false,
      "mouse_motion": false,
      "focus_reporting": false,
      "alternate": false,
      "offset": \(offset),
      "history": \(max(offset, 0)),
      "clipboard": [],
      "exited": false
    }
    """
    return try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
}

private func makeTwoRowSnapshot(title: String, firstRowText: String) throws -> Snapshot {
    let json = """
    {
      "changed": true,
      "revision": 1,
      "cols": 4,
      "rows": 2,
      "title": "\(title)",
      "cells": [[0, 0, "\(firstRowText)", 1122867, 4478310, 0], [1, 0, "Z", 1, 2, 0]],
      "lines": ["\(firstRowText)   ", "Z   "],
      "cursor": {"row": 0, "col": 1, "visible": true},
      "bracketed_paste": false,
      "app_cursor": false,
      "mouse_mode": false,
      "mouse_sgr": false,
      "mouse_drag": false,
      "mouse_motion": false,
      "focus_reporting": false,
      "alternate": false,
      "offset": 0,
      "history": 0,
      "clipboard": [],
      "exited": false
    }
    """
    return try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
}

@MainActor
final class RemoteShareTests: XCTestCase {
    private let tunnelHost = "test-tunnel.trycloudflare.com"
    private var tunnelOrigin: String { "https://\(tunnelHost)" }
    private let indexHTML = Data("<!doctype html><title>remote</title>".utf8)
    private let remoteJS = Data("console.log('remote');".utf8)

    private var bundledAssets: [String: Data] {
        ["index.html": indexHTML, "remote.js": remoteJS]
    }

    private func waitForState(_ session: RemoteShareSession, timeout: TimeInterval = 5,
                              _ predicate: @escaping (RemoteShareSession.State) -> Bool) async {
        if predicate(session.state) { return }
        let expected = expectation(description: "session state")
        let flag = OnceFlag()
        let previous = session.onChange
        session.onChange = { state in
            previous?(state)
            if !flag.value, predicate(state) {
                flag.value = true
                expected.fulfill()
            }
        }
        await fulfillment(of: [expected], timeout: timeout)
        session.onChange = previous
    }

    private func isWaitingForScan(_ state: RemoteShareSession.State) -> Bool {
        if case .waitingForScan = state { return true }
        return false
    }

    private func waitForReadiness(_ readiness: HoldingReadiness) async {
        if readiness.host != nil { return }
        let expected = expectation(description: "readiness requested")
        readiness.onWait = { expected.fulfill() }
        await fulfillment(of: [expected], timeout: 5)
        readiness.onWait = nil
    }

    private func startWaitingSession(tunnel: FakeTunnel,
                                     now: @escaping () -> Date = Date.init,
                                     input: @escaping (String, Bool) -> RemoteInputResult = { _, _ in .sent },
                                     history: @escaping () -> String? = { nil }) async throws
        -> (session: RemoteShareSession, qrURL: URL, port: UInt16) {
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: input,
                                         history: history, now: now, readiness: ImmediateReadiness())
        session.start()
        await waitForState(session, isWaitingForScan)
        guard case .waitingForScan(let qrURL) = session.state else {
            XCTFail("expected waitingForScan")
            throw RawSocketError.badResponse
        }
        return (session, qrURL, try XCTUnwrap(tunnel.port))
    }

    private func startWaitingMultiSession(tunnel: FakeTunnel,
                                          panes: [RemoteSharedPane],
                                          now: @escaping () -> Date = Date.init)
        async throws -> (session: RemoteShareSession, qrURL: URL, port: UInt16) {
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, panes: panes,
                                         now: now, readiness: ImmediateReadiness())
        session.start()
        await waitForState(session, isWaitingForScan)
        guard case .waitingForScan(let qrURL) = session.state else {
            XCTFail("expected waitingForScan")
            throw RawSocketError.badResponse
        }
        return (session, qrURL, try XCTUnwrap(tunnel.port))
    }

    private func pairPhone(port: UInt16, token: String) async throws -> (cookie: String, ticket: String, code: String) {
        let pairHeaders = [("Content-Type", "application/json"), ("Origin", tunnelOrigin)]
        let paired = try await sendRawHTTP(port: port, raw: httpRequest("POST", "/pair", host: tunnelHost,
                                                                          headers: pairHeaders, body: "{\"token\":\"\(try RemoteTestPhone.pairingToken(token))\"}"))
        XCTAssertEqual(paired.status, 200)
        let cookieHeader = try XCTUnwrap(paired.headers["set-cookie"])
        let cookie = try XCTUnwrap(cookieHeader.components(separatedBy: ";").first?
            .split(separator: "=", maxSplits: 1).last.map(String.init))
        RemoteTestPhone.remember(cookie: cookie, fragment: token)
        let pairBody = try XCTUnwrap(JSONSerialization.jsonObject(with: paired.body) as? [String: Any])
        return (cookie: cookie, ticket: try XCTUnwrap(pairBody["ticket"] as? String),
                code: try XCTUnwrap(pairBody["code"] as? String))
    }

    private func connectPhone(port: UInt16, cookie: String, ticket: String) async throws -> (socket: RawSocket, code: String) {
        let (socket, upgrade) = try await openRawWebSocket(port: port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: cookie))
        XCTAssertEqual(upgrade.status, 101)
        try await socket.sendText("{\"t\":\"hello\",\"ticket\":\"\(ticket)\",\"v\":2}")
        let pending = try await readJSON(socket)
        XCTAssertEqual(pending["t"] as? String, "pending")
        return (socket: socket, code: try XCTUnwrap(pending["code"] as? String))
    }

    private struct LiveConnection {
        let session: RemoteShareSession
        let tunnel: FakeTunnel
        let socket: RawSocket
        let port: UInt16
        let code: String
        let cookie: String
        let ticket: String
        let resumeToken: String
    }

    private func connectLiveDetailed(now: @escaping () -> Date = Date.init,
                                     input: @escaping (String, Bool) -> RemoteInputResult = { _, _ in .sent },
                                     history: @escaping () -> String? = { nil }) async throws -> LiveConnection {
        let tunnel = FakeTunnel()
        let (session, qrURL, port) = try await startWaitingSession(tunnel: tunnel, now: now, input: input, history: history)
        let token = try XCTUnwrap(qrURL.fragment)
        let paired = try await pairPhone(port: port, token: token)
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }
        session.allow()
        await waitForState(session) { $0 == .live }
        let resumeMessage = try await readJSON(connected.socket)
        XCTAssertEqual(resumeMessage["t"] as? String, "resume")
        let resumeToken = try XCTUnwrap(resumeMessage["token"] as? String)
        XCTAssertEqual(resumeToken.utf8.count, 43)
        let panesMessage = try await readJSON(connected.socket)
        XCTAssertEqual(panesMessage["t"] as? String, "panes")
        XCTAssertEqual(panesMessage["active"] as? String, "1")
        let items = try XCTUnwrap(panesMessage["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?["id"] as? String, "1")
        return LiveConnection(session: session, tunnel: tunnel, socket: connected.socket, port: port,
                              code: connected.code, cookie: paired.cookie, ticket: paired.ticket, resumeToken: resumeToken)
    }

    private func connectLive(now: @escaping () -> Date = Date.init,
                             input: @escaping (String, Bool) -> RemoteInputResult = { _, _ in .sent },
                             history: @escaping () -> String? = { nil }) async throws
        -> (session: RemoteShareSession, tunnel: FakeTunnel, socket: RawSocket, port: UInt16, code: String) {
        let live = try await connectLiveDetailed(now: now, input: input, history: history)
        return (session: live.session, tunnel: live.tunnel, socket: live.socket, port: live.port, code: live.code)
    }

    private func waitForReconnecting(_ session: RemoteShareSession) async {
        await waitForState(session) {
            if case .reconnecting = $0 { return true }
            return false
        }
    }

    func testLoopbackHTTPPairingWebSocketAndStop() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let log = InputLog()
        let assets = ["index.html": indexHTML, "remote.js": remoteJS]
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { text, paste in
            log.values.append(text)
            log.pastes.append(paste)
            log.onInput?()
            return log.result
        }, history: { nil }, readiness: ImmediateReadiness())
        defer { session.stop() }
        session.start()
        await waitForState(session, isWaitingForScan)
        guard case .waitingForScan(let qrURL) = session.state else {
            return XCTFail("expected waitingForScan")
        }
        let port = try XCTUnwrap(tunnel.port)
        XCTAssertEqual(qrURL.scheme, "https")
        XCTAssertEqual(qrURL.host, tunnelHost)
        let fragment = try XCTUnwrap(qrURL.fragment)
        let token = try RemoteTestPhone.pairingToken(fragment)
        XCTAssertNotEqual(token, fragment, "the phone must not send the QR secret")
        XCTAssertEqual(token.utf8.count, 43)
        XCTAssertTrue(token.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
                || byte == 0x2d || byte == 0x5f
        })

        let wrongHost = try await sendRawHTTP(port: port, raw: httpRequest("GET", "/", host: "evil.trycloudflare.com"))
        XCTAssertEqual(wrongHost.status, 403)

        let index = try await sendRawHTTP(port: port, raw: httpRequest("GET", "/", host: tunnelHost))
        XCTAssertEqual(index.status, 200)
        XCTAssertEqual(index.headers["content-type"], "text/html; charset=utf-8")
        XCTAssertEqual(index.body, indexHTML)
        let csp = try XCTUnwrap(index.headers["content-security-policy"])
        XCTAssertTrue(csp.contains("default-src 'none'"))
        XCTAssertTrue(csp.contains("frame-ancestors 'none'"))

        let script = try await sendRawHTTP(port: port, raw: httpRequest("GET", "/remote.js", host: tunnelHost))
        XCTAssertEqual(script.status, 200)
        XCTAssertEqual(script.headers["content-type"], "text/javascript; charset=utf-8")
        XCTAssertEqual(script.body, remoteJS)

        let pairHeaders = [("Content-Type", "application/json"), ("Origin", tunnelOrigin)]
        let wrongToken = String(repeating: "a", count: 43)
        let rejected = try await sendRawHTTP(port: port, raw: httpRequest("POST", "/pair", host: tunnelHost, headers: pairHeaders,
                                                                          body: "{\"token\":\"\(wrongToken)\"}"))
        XCTAssertEqual(rejected.status, 401)
        let rejectedBody = try XCTUnwrap(JSONSerialization.jsonObject(with: rejected.body) as? [String: Any])
        XCTAssertEqual(rejectedBody["error"] as? String, "invalid or expired")

        let paired = try await sendRawHTTP(port: port, raw: httpRequest("POST", "/pair", host: tunnelHost, headers: pairHeaders,
                                                                        body: "{\"token\":\"\(token)\"}"))
        XCTAssertEqual(paired.status, 200)
        let cookieHeader = try XCTUnwrap(paired.headers["set-cookie"])
        XCTAssertTrue(cookieHeader.hasPrefix("__Host-akitty-remote="))
        XCTAssertTrue(cookieHeader.contains("HttpOnly"))
        XCTAssertTrue(cookieHeader.contains("Secure"))
        XCTAssertTrue(cookieHeader.contains("SameSite=Strict"))
        XCTAssertTrue(cookieHeader.contains("Path=/"))
        let cookie = try XCTUnwrap(cookieHeader.components(separatedBy: ";").first?
            .split(separator: "=", maxSplits: 1).last.map(String.init))
        let pairBody = try XCTUnwrap(JSONSerialization.jsonObject(with: paired.body) as? [String: Any])
        let ticket = try XCTUnwrap(pairBody["ticket"] as? String)
        let code = try XCTUnwrap(pairBody["code"] as? String)
        XCTAssertEqual(ticket.utf8.count, 43)
        XCTAssertEqual(code.count, 6)
        XCTAssertTrue(code.allSatisfy { $0.isNumber })
        RemoteTestPhone.remember(cookie: cookie, fragment: fragment)
        XCTAssertTrue(isWaitingForScan(session.state), "pairing does not approve the phone before hello")

        let secondPair = try await sendRawHTTP(port: port, raw: httpRequest("POST", "/pair", host: tunnelHost, headers: pairHeaders,
                                                                            body: "{\"token\":\"\(token)\"}"))
        XCTAssertEqual(secondPair.status, 401)

        let noCookie = try await sendRawHTTP(port: port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: nil))
        XCTAssertTrue(noCookie.status == 401 || noCookie.status == 403)
        let wrongOrigin = try await sendRawHTTP(port: port, raw: upgradeRequest(host: tunnelHost, origin: "https://evil.example", cookie: cookie))
        XCTAssertEqual(wrongOrigin.status, 403)

        let (socket, upgrade) = try await openRawWebSocket(port: port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: cookie))
        XCTAssertEqual(upgrade.status, 101)
        XCTAssertEqual(upgrade.headers["sec-websocket-accept"], "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")

        let conflict = try await sendRawHTTP(port: port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: cookie))
        XCTAssertEqual(conflict.status, 409)

        try await socket.sendText("{\"t\":\"hello\",\"ticket\":\"\(ticket)\",\"v\":2}")
        let pending = try await readJSON(socket)
        XCTAssertEqual(pending["t"] as? String, "pending")
        XCTAssertEqual(pending["code"] as? String, code)
        await waitForState(session) { $0 == .awaitingApproval(code: code) }
        XCTAssertEqual(session.state, .awaitingApproval(code: code))

        try await socket.sendText("{\"t\":\"input\",\"data\":\"pre\"}")
        try await socket.sendText("{\"t\":\"ping\"}")
        let pongBeforeAllow = try await readJSON(socket)
        XCTAssertEqual(pongBeforeAllow["t"] as? String, "pong")
        XCTAssertTrue(log.values.isEmpty, "input is ignored until the Mac allows the phone")

        let first = try makeSnapshot(title: "first")
        session.updateScreen(first, appearance: .standard)
        session.allow()
        await waitForState(session) { $0 == .live }
        let resumeMessage = try await readJSON(socket)
        XCTAssertEqual(resumeMessage["t"] as? String, "resume")
        XCTAssertEqual((resumeMessage["token"] as? String)?.utf8.count, 43)
        let panesMessage = try await readJSON(socket)
        XCTAssertEqual(panesMessage["t"] as? String, "panes")
        XCTAssertEqual(panesMessage["active"] as? String, "1")
        let paneItems = try XCTUnwrap(panesMessage["items"] as? [[String: Any]])
        XCTAssertEqual(paneItems.count, 1)
        XCTAssertEqual(paneItems.first?["id"] as? String, "1")
        XCTAssertEqual(paneItems.first?["title"] as? String, "first")
        let firstFrame = try await readJSON(socket)
        XCTAssertEqual(firstFrame["t"] as? String, "screen")
        XCTAssertEqual(firstFrame["pane"] as? String, "1")
        XCTAssertEqual((firstFrame["seq"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual(firstFrame["title"] as? String, "first")
        XCTAssertEqual((firstFrame["cols"] as? NSNumber)?.intValue, 4)
        XCTAssertEqual((firstFrame["rows"] as? NSNumber)?.intValue, 1)

        let inputExpectation = expectation(description: "input forwarded")
        log.onInput = { inputExpectation.fulfill() }
        try await socket.sendText("{\"t\":\"input\",\"data\":\"echo hi\\r\"}")
        await fulfillment(of: [inputExpectation], timeout: 5)
        log.onInput = nil
        XCTAssertEqual(log.values, ["echo hi\r"])
        XCTAssertEqual(log.pastes, [false])

        log.result = .agentControls
        try await socket.sendText("{\"t\":\"input\",\"data\":\"blocked\"}")
        let notice = try await readJSON(socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "An agent controls this terminal. Input was not sent.")
        XCTAssertEqual(log.values, ["echo hi\r", "blocked"])
        XCTAssertEqual(log.pastes, [false, false])
        log.result = .sent

        let second = try makeSnapshot(title: "second")
        session.updateScreen(second, appearance: .standard)
        let secondPanes = try await readJSON(socket)
        XCTAssertEqual(secondPanes["t"] as? String, "panes")
        let secondItems = try XCTUnwrap(secondPanes["items"] as? [[String: Any]])
        XCTAssertEqual(secondItems.first?["title"] as? String, "second")
        try await socket.sendText("{\"t\":\"ping\"}")
        let pongWhileInFlight = try await readJSON(socket)
        XCTAssertEqual(pongWhileInFlight["t"] as? String, "pong", "a newer frame waits for the ack")

        try await socket.sendText("{\"t\":\"ack\",\"seq\":999}")
        try await socket.sendText("{\"t\":\"ping\"}")
        let pongAfterWrongAck = try await readJSON(socket)
        XCTAssertEqual(pongAfterWrongAck["t"] as? String, "pong", "acks for other seqs are ignored")

        try await socket.sendText("{\"t\":\"ack\",\"seq\":1}")
        let secondFrame = try await readJSON(socket)
        XCTAssertEqual(secondFrame["t"] as? String, "screen")
        XCTAssertEqual((secondFrame["seq"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual(secondFrame["title"] as? String, "second")

        let stopExpectation = expectation(description: "tunnel stopped")
        tunnel.onStop = { stopExpectation.fulfill() }
        session.stop()
        XCTAssertEqual(session.state, .ended(.stopped))
        let end = try await readJSON(socket)
        XCTAssertEqual(end["t"] as? String, "end")
        XCTAssertEqual(end["reason"] as? String, "stopped")
        await fulfillment(of: [stopExpectation], timeout: 5)
        XCTAssertEqual(tunnel.stops, 1)
        session.stop()
        XCTAssertEqual(tunnel.stops, 1, "stopping twice is idempotent")
    }

    /// Some CI and agent sandboxes deny network binds; skip rather than report a false failure.
    private func requireLoopbackBind() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("Loopback socket unavailable.") }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            throw XCTSkip("Loopback TCP bind is not permitted in this environment (errno \(errno)).")
        }
    }

    func testRowDeltaAndResyncLoopback() async throws {
        try requireLoopbackBind()
        let (session, _, socket, _, _) = try await connectLive()
        defer { session.stop() }

        session.updateScreen(try makeTwoRowSnapshot(title: "one", firstRowText: "A"), appearance: .standard)
        let first = try await readScreen(socket)
        XCTAssertEqual(first["t"] as? String, "screen")
        XCTAssertEqual((first["seq"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((first["base"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((first["cells"] as? [[Any]])?.count, 2)

        try await socket.sendText("{\"t\":\"ack\",\"seq\":1}")
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong")

        session.updateScreen(try makeTwoRowSnapshot(title: "two", firstRowText: "B"), appearance: .standard)
        let delta = try await readScreen(socket)
        XCTAssertEqual(delta["t"] as? String, "screen")
        XCTAssertEqual((delta["seq"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((delta["base"] as? NSNumber)?.intValue, 1)
        let changed = (delta["changed"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue }
        XCTAssertEqual(changed, [0])
        XCTAssertEqual(delta["lines"] as? [String], ["B   "])
        XCTAssertEqual(delta["title"] as? String, "two")
        let deltaCells = try XCTUnwrap(delta["cells"] as? [[Any]])
        XCTAssertEqual(deltaCells.count, 1)
        XCTAssertEqual(deltaCells[0][2] as? String, "B")

        try await socket.sendText("{\"t\":\"resync\"}")
        let full = try await readScreen(socket)
        XCTAssertEqual(full["t"] as? String, "screen")
        XCTAssertEqual((full["seq"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual((full["base"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((full["cells"] as? [[Any]])?.count, 2)
        XCTAssertEqual(full["lines"] as? [String], ["B   ", "Z   "])
    }

    func testUnchangedScreenSendsNoFrameLoopback() async throws {
        try requireLoopbackBind()
        let (session, _, socket, _, _) = try await connectLive()
        defer { session.stop() }

        let snapshot = try makeTwoRowSnapshot(title: "steady", firstRowText: "A")
        session.updateScreen(snapshot, appearance: .standard)
        let first = try await readScreen(socket)
        XCTAssertEqual(first["t"] as? String, "screen")
        try await socket.sendText("{\"t\":\"ack\",\"seq\":1}")

        session.updateScreen(snapshot, appearance: .standard)
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "an unchanged screen sends no frame")

        session.updateScreen(try makeTwoRowSnapshot(title: "steady", firstRowText: "B"), appearance: .standard)
        let next = try await readScreen(socket)
        XCTAssertEqual(next["t"] as? String, "screen")
        XCTAssertEqual((next["seq"] as? NSNumber)?.intValue, 2, "a skipped frame consumes no sequence")
        XCTAssertEqual((next["base"] as? NSNumber)?.intValue, 1)
    }

    func testMissingRemoteJSFailsWithoutStartingTunnel() async throws {
        let tunnel = FakeTunnel()
        let index = indexHTML
        let session = RemoteShareSession(tunnel: tunnel,
                                         assets: { $0 == "index.html" ? index : nil },
                                         input: { _, _ in .sent },
                                         history: { nil },
                                         readiness: ImmediateReadiness())
        defer { session.stop() }
        session.start()
        let message = "This build does not include the Remote Control phone page."
        await waitForState(session) { $0 == .failed(message) }
        XCTAssertEqual(session.state, .failed(message))
        XCTAssertEqual(tunnel.starts, 0)
        XCTAssertNil(tunnel.port)
        XCTAssertEqual(tunnel.stops, 0)
    }

    func testScrollbackSnapshotPausesPhoneAndSendsOneNotice() async throws {
        try requireLoopbackBind()
        let (session, _, socket, _, _) = try await connectLive()
        defer { session.stop() }

        session.updateScreen(try makeSnapshot(title: "live"), appearance: .standard)
        let first = try await readScreen(socket)
        XCTAssertEqual(first["t"] as? String, "screen")
        XCTAssertEqual(first["title"] as? String, "live")
        try await socket.sendText("{\"t\":\"ack\",\"seq\":1}")
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong")

        session.updateScreen(try makeSnapshot(title: "history", offset: 3), appearance: .standard)
        let historyPanes = try await readJSON(socket)
        XCTAssertEqual(historyPanes["t"] as? String, "panes")
        let historyItems = try XCTUnwrap(historyPanes["items"] as? [[String: Any]])
        XCTAssertEqual(historyItems.first?["title"] as? String, "history")
        let notice = try await readJSON(socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "The Mac is showing scrollback. The phone view is paused.")

        session.updateScreen(try makeSnapshot(title: "history2", offset: 1), appearance: .standard)
        let history2Panes = try await readJSON(socket)
        XCTAssertEqual(history2Panes["t"] as? String, "panes")
        let history2Items = try XCTUnwrap(history2Panes["items"] as? [[String: Any]])
        XCTAssertEqual(history2Items.first?["title"] as? String, "history2")
        try await socket.sendText("{\"t\":\"ping\"}")
        let secondPong = try await readJSON(socket)
        XCTAssertEqual(secondPong["t"] as? String, "pong", "no second notice and no screen while paused")

        session.updateScreen(try makeSnapshot(title: "back"), appearance: .standard)
        let resumed = try await readScreen(socket)
        XCTAssertEqual(resumed["t"] as? String, "screen")
        XCTAssertEqual(resumed["title"] as? String, "back")
        XCTAssertEqual((resumed["seq"] as? NSNumber)?.intValue, 2)
    }

    func testExpiryBetweenTimerTicksEndsSession() async throws {
        try requireLoopbackBind()
        let inputClock = TestClock()
        let log = InputLog()
        let (inputSession, _, inputSocket, _, _) = try await connectLive(now: { inputClock.now }, input: { text, _ in
            log.values.append(text)
            return .sent
        })
        defer { inputSession.stop() }
        inputClock.advance(RemotePairing.sessionLifetime + 1)
        try await inputSocket.sendText("{\"t\":\"input\",\"data\":\"x\"}")
        await waitForState(inputSession) { $0 == .ended(.expired) }
        XCTAssertEqual(inputSession.state, .ended(.expired))
        XCTAssertTrue(log.values.isEmpty)

        let screenClock = TestClock()
        let (screenSession, _, _, _, _) = try await connectLive(now: { screenClock.now })
        defer { screenSession.stop() }
        screenClock.advance(RemotePairing.sessionLifetime + 1)
        screenSession.updateScreen(try makeSnapshot(title: "late"), appearance: .standard)
        XCTAssertEqual(screenSession.state, .ended(.expired))
    }

    func testMissingAckResendsFullFrameAndAckResumesDeltas() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let (session, _, socket, _, _) = try await connectLive(now: { clock.now })
        defer { session.stop() }
        session.updateScreen(try makeTwoRowSnapshot(title: "first", firstRowText: "A"), appearance: .standard)
        let first = try await readScreen(socket)
        XCTAssertEqual(first["t"] as? String, "screen")
        XCTAssertEqual((first["seq"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((first["base"] as? NSNumber)?.intValue, 0)

        clock.advance(16)
        session.checkExpiry()
        XCTAssertEqual(session.state, .live)
        let resent = try await readScreen(socket)
        XCTAssertEqual(resent["t"] as? String, "screen")
        XCTAssertEqual((resent["seq"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((resent["base"] as? NSNumber)?.intValue, 0)
        XCTAssertNil(resent["changed"], "a resent frame is full")
        XCTAssertEqual((resent["cells"] as? [[Any]])?.count, 2)

        try await socket.sendText("{\"t\":\"ack\",\"seq\":1}")
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "a late ack for the older seq is ignored")

        session.updateScreen(try makeTwoRowSnapshot(title: "second", firstRowText: "B"), appearance: .standard)
        try await socket.sendText("{\"t\":\"ack\",\"seq\":2}")
        let delta = try await readScreen(socket)
        XCTAssertEqual(delta["t"] as? String, "screen")
        XCTAssertEqual((delta["seq"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual((delta["base"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((delta["changed"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue }, [0])
        XCTAssertEqual(session.state, .live)
    }

    func testNoAckForSixtySecondsAsksThePhoneToReconnect() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let (session, _, socket, _, _) = try await connectLive(now: { clock.now })
        defer { session.stop() }
        session.updateScreen(try makeSnapshot(title: "waiting"), appearance: .standard)
        let screen = try await readScreen(socket)
        XCTAssertEqual(screen["t"] as? String, "screen")
        clock.advance(16)
        session.checkExpiry()
        XCTAssertEqual(session.state, .live)
        let resent = try await readScreen(socket)
        XCTAssertEqual((resent["seq"] as? NSNumber)?.intValue, 2)
        clock.advance(45)
        // Pings keep the owner socket alive for the liveness check while the frame stays unacked.
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong")
        session.checkExpiry()
        guard case .reconnecting = session.state else { return XCTFail("a stalled phone may come back") }
    }

    func testTunnelExitFailsWaitingForScanSession() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, readiness: ImmediateReadiness())
        defer { session.stop() }
        session.start()
        await waitForState(session, isWaitingForScan)
        tunnel.exit(1)
        await waitForState(session) { $0 == .failed("The Cloudflare tunnel stopped. Try again.") }
        XCTAssertEqual(session.state, .failed("The Cloudflare tunnel stopped. Try again."))
    }

    func testStopForTerminationEndsStoppedAndUsesTerminationStop() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, readiness: ImmediateReadiness())
        defer { session.stop() }
        session.start()
        await waitForState(session, isWaitingForScan)
        session.stopForTermination()
        XCTAssertEqual(session.state, .ended(.stopped))
        XCTAssertEqual(tunnel.terminationStops, 1)
        XCTAssertEqual(tunnel.stops, 0)
    }

    func testPairedSessionWithoutHelloExpiresAfterTicketTTL() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let tunnel = FakeTunnel()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, now: { clock.now }, readiness: ImmediateReadiness())
        defer { session.stop() }
        session.start()
        await waitForState(session, isWaitingForScan)
        guard case .waitingForScan(let qrURL) = session.state else {
            return XCTFail("expected waitingForScan")
        }
        let port = try XCTUnwrap(tunnel.port)
        _ = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        XCTAssertTrue(isWaitingForScan(session.state))
        clock.advance(59)
        session.checkExpiry()
        XCTAssertTrue(isWaitingForScan(session.state))
        clock.advance(2)
        session.checkExpiry()
        XCTAssertEqual(session.state, .ended(.expired))
    }

    func testScanDeadlineStopsAtPairingAndTicketTTLGoverns() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let tunnel = FakeTunnel()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, now: { clock.now }, readiness: ImmediateReadiness())
        defer { session.stop() }
        session.start()
        await waitForState(session, isWaitingForScan)
        guard case .waitingForScan(let qrURL) = session.state else {
            return XCTFail("expected waitingForScan")
        }
        let port = try XCTUnwrap(tunnel.port)
        clock.advance(297)
        _ = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        XCTAssertTrue(isWaitingForScan(session.state))
        clock.advance(4)
        session.checkExpiry()
        XCTAssertTrue(isWaitingForScan(session.state), "the QR deadline no longer applies after pairing")
        clock.advance(57)
        session.checkExpiry()
        XCTAssertEqual(session.state, .ended(.expired))
    }

    func testEmptyAndOversizeInputCountAsMalformed() async throws {
        try requireLoopbackBind()
        let (session, _, socket, _, _) = try await connectLive()
        defer { session.stop() }
        for _ in 0..<10 {
            try await socket.sendText("{\"t\":\"input\",\"data\":\"\"}")
        }
        let oversize = String(repeating: "a", count: 4097)
        for _ in 0..<9 {
            try await socket.sendText("{\"t\":\"input\",\"data\":\"\(oversize)\"}")
        }
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong")
        try await socket.sendText("{\"t\":\"input\",\"data\":\"\(oversize)\"}")
        let close = try await socket.readFrame()
        XCTAssertEqual(close.opcode, 8)
        let payload = [UInt8](close.payload)
        XCTAssertGreaterThanOrEqual(payload.count, 2)
        XCTAssertEqual(UInt16(payload[0]) << 8 | UInt16(payload[1]), 1008)
        XCTAssertEqual(String(decoding: payload.dropFirst(2), as: UTF8.self), "malformed")
    }

    /// Stopping a share releases its server at once. The phone must still get the final message and
    /// the close; otherwise it shows "reconnecting" for a share that has ended.
    func testStoppedServerDeliversTheEndAfterItsOwnerReleasesIt() async throws {
        try requireLoopbackBind()
        final class Delegate: RemoteLoopbackServerDelegate, @unchecked Sendable {
            let opened = DispatchSemaphore(value: 0)
            let blocked = DispatchSemaphore(value: 0)
            let unblock = DispatchSemaphore(value: 0)
            var id: ConnectionID?
            func handle(request: RemoteHTTPRequest) -> Data {
                blocked.signal()
                _ = unblock.wait(timeout: .now() + 5)
                return Data("HTTP/1.1 204 No Content\r\n\r\n".utf8)
            }
            func shouldUpgrade(request: RemoteHTTPRequest) -> Bool { true }
            func didOpenWebSocket(id: ConnectionID) { self.id = id; opened.signal() }
            func didReceiveText(id: ConnectionID, _ text: String) {}
            func didReceiveBinary(id: ConnectionID, _ data: Data) {}
            func didCloseWebSocket(id: ConnectionID) {}
        }
        let delegate = Delegate()
        var server: RemoteLoopbackServer? = RemoteLoopbackServer(delegate: delegate)
        weak let released = server
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            server?.start { continuation.resume(with: $0) }
        }
        let (phone, upgrade) = try await openRawWebSocket(
            port: port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: nil))
        XCTAssertEqual(upgrade.status, 101)
        XCTAssertEqual(delegate.opened.wait(timeout: .now() + 2), .success)
        let id = try XCTUnwrap(delegate.id)

        // Hold the server's queue so everything below is still queued when the owner lets go.
        let blocker = try RawSocket(port: port)
        try blocker.writeSync(Data(httpRequest("GET", "/", host: tunnelHost).utf8))
        XCTAssertEqual(delegate.blocked.wait(timeout: .now() + 2), .success)
        server?.send(Data("end".utf8), as: .text, on: id)
        server?.close(id, code: 1000, reason: "")
        server?.stop()
        server = nil
        delegate.unblock.signal()

        let end = try await phone.readFrame()
        XCTAssertEqual(end.opcode, 1)
        XCTAssertEqual(String(decoding: end.payload, as: UTF8.self), "end")
        let close = try await readClose(phone)
        XCTAssertEqual(close.code, 1000)
        do {
            _ = try await phone.readFrame()
            XCTFail("the connection must close")
        } catch RawSocketError.eof {}
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while released != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(released, "a stopped server must not outlive its drain")
    }

    func testReadinessGateKeepsPublishingAddressAndServesReady() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let tunnel = FakeTunnel()
        let readiness = HoldingReadiness()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, now: { clock.now }, readiness: readiness)
        defer { session.stop() }
        session.start()
        await waitForReadiness(readiness)
        XCTAssertEqual(session.state, .publishingAddress(since: clock.now))
        XCTAssertEqual(readiness.host, tunnelHost)
        XCTAssertEqual(readiness.timeout, 1800)
        let port = try XCTUnwrap(tunnel.port)

        let ready = try await sendRawHTTP(port: port, raw: httpRequest("GET", "/ready", host: tunnelHost))
        XCTAssertEqual(ready.status, 204)
        XCTAssertTrue(ready.body.isEmpty)
        XCTAssertEqual(ready.headers["cache-control"], "no-store")
        XCTAssertEqual(ready.headers["x-content-type-options"], "nosniff")
        XCTAssertTrue(ready.headers["content-security-policy"]?.contains("default-src 'none'") == true)
        let wrongHost = try await sendRawHTTP(port: port, raw: httpRequest("GET", "/ready", host: "evil.trycloudflare.com"))
        XCTAssertEqual(wrongHost.status, 403)

        readiness.complete(true)
        await waitForState(session, isWaitingForScan)
        guard case .waitingForScan(let qrURL) = session.state else {
            return XCTFail("expected waitingForScan")
        }
        XCTAssertEqual(qrURL.host, tunnelHost)
        XCTAssertNotNil(qrURL.fragment)
    }

    func testFailureTextNamesEachWaitProblem() {
        let temporary = RemoteRoute.temporary
        XCTAssertEqual(temporary.failureText(for: .notConnected), RemoteWaitProblem.notConnected.detail)
        XCTAssertEqual(temporary.failureText(for: .dnsUnreachable), RemoteWaitProblem.dnsUnreachable.detail)
        XCTAssertEqual(temporary.failureText(for: .notAnswering), RemoteWaitProblem.notAnswering.detail)
        XCTAssertEqual(temporary.failureText(for: .unpublished), temporary.unreachableMessage)
        XCTAssertEqual(temporary.failureText(for: nil), temporary.unreachableMessage)
        let named = RemoteRoute.named("terminal.example.com")
        XCTAssertEqual(named.failureText(for: .notConnected), RemoteWaitProblem.notConnected.detail)
        XCTAssertEqual(named.failureText(for: .dnsUnreachable), RemoteWaitProblem.dnsUnreachable.detail)
        XCTAssertEqual(named.failureText(for: .notAnswering), named.unreachableMessage)
        XCTAssertEqual(named.failureText(for: .unpublished), named.unreachableMessage)
    }

    func testWaitProblemFollowsRegistrationAndTheProbe() async throws {
        try requireLoopbackBind()
        let gate = PauseGate()
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let tunnel = RegisteringTunnel()
        let readiness = HoldingReadiness()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, now: { now }, readiness: readiness,
                                         pause: { await gate.pause($0) })
        defer { session.stop() }
        session.start()
        await waitForReadiness(readiness)
        XCTAssertNil(session.waitProblem)

        let unpublished = expectation(description: "unpublished")
        session.onWaitProblem = { if session.waitProblem == .unpublished { unpublished.fulfill() } }
        readiness.report(.unpublished)
        await fulfillment(of: [unpublished], timeout: 2)

        now = now.addingTimeInterval(RemoteShareSession.registrationGrace)
        let blocked = expectation(description: "not connected")
        session.onWaitProblem = { if session.waitProblem == .notConnected { blocked.fulfill() } }
        gate.fire()
        await fulfillment(of: [blocked], timeout: 2)

        let restored = expectation(description: "registration")
        session.onWaitProblem = { if session.waitProblem == .unpublished { restored.fulfill() } }
        tunnel.register()
        await fulfillment(of: [restored], timeout: 2)

        let lookup = expectation(description: "dns")
        session.onWaitProblem = { if session.waitProblem == .dnsUnreachable { lookup.fulfill() } }
        readiness.report(.dnsUnreachable)
        await fulfillment(of: [lookup], timeout: 2)

        readiness.complete(true)
        await waitForState(session, isWaitingForScan)
        XCTAssertNil(session.waitProblem)
    }

    func testReadinessFailureFailsSession() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let tunnel = FakeTunnel()
        let readiness = HoldingReadiness()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, now: { clock.now }, readiness: readiness)
        defer { session.stop() }
        session.start()
        await waitForReadiness(readiness)
        XCTAssertEqual(session.state, .publishingAddress(since: clock.now))
        readiness.complete(false)
        let message = "Cloudflare did not publish the tunnel address within 30 minutes. Try again."
        await waitForState(session) { $0 == .failed(message) }
        XCTAssertEqual(session.state, .failed(message))
        XCTAssertEqual(readiness.cancels, 1)
    }

    func testStopDuringPublishingWaitCancelsReadinessAndIgnoresLateResult() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let readiness = HoldingReadiness()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, readiness: readiness)
        session.start()
        await waitForReadiness(readiness)
        guard case .publishingAddress = session.state else {
            return XCTFail("expected publishingAddress, got \(session.state)")
        }
        session.stop()
        XCTAssertEqual(session.state, .ended(.stopped))
        XCTAssertEqual(readiness.cancels, 1)
        XCTAssertEqual(tunnel.stops, 1)
        readiness.completeAfterCancel(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(session.state, .ended(.stopped), "a late readiness result must be ignored")
        XCTAssertEqual(tunnel.stops, 1)
    }

    func testTunnelExitDuringPublishingWaitFailsSession() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let readiness = HoldingReadiness()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, readiness: readiness)
        defer { session.stop() }
        session.start()
        await waitForReadiness(readiness)
        guard case .publishingAddress = session.state else {
            return XCTFail("expected publishingAddress, got \(session.state)")
        }
        tunnel.exit(1)
        let message = "The Cloudflare tunnel stopped. Try again."
        await waitForState(session) { $0 == .failed(message) }
        XCTAssertEqual(session.state, .failed(message))
        XCTAssertEqual(readiness.cancels, 1)
    }

    func testScanDeadlineStartsWhenQRAppears() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let tunnel = FakeTunnel()
        let readiness = HoldingReadiness()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, now: { clock.now }, readiness: readiness)
        defer { session.stop() }
        session.start()
        await waitForReadiness(readiness)
        let started = clock.now
        clock.advance(240)
        XCTAssertEqual(session.state, .publishingAddress(since: started))
        readiness.complete(true)
        await waitForState(session, isWaitingForScan)
        XCTAssertTrue(isWaitingForScan(session.state))

        // A deadline measured from start would expire at t=300; the QR appeared at t=240, so t=540.
        clock.advance(60)
        session.checkExpiry()
        XCTAssertTrue(isWaitingForScan(session.state))
        clock.advance(240)
        session.checkExpiry()
        XCTAssertEqual(session.state, .ended(.expired))
    }

    func testQRTokenLifetimeStartsWhenQRAppears() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let tunnel = FakeTunnel()
        let readiness = HoldingReadiness()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, now: { clock.now }, readiness: readiness)
        defer { session.stop() }
        session.start()
        await waitForReadiness(readiness)
        clock.advance(240)
        readiness.complete(true)
        await waitForState(session, isWaitingForScan)
        guard case .waitingForScan(let qrURL) = session.state else {
            return XCTFail("expected waitingForScan")
        }
        // A token created when sharing started would have expired at t=300.
        clock.advance(60)
        let port = try XCTUnwrap(tunnel.port)
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        XCTAssertEqual(paired.code.count, 6)
        XCTAssertTrue(isWaitingForScan(session.state))
    }

    func testHistoryBeforeAllowIsIgnored() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        var historyCalls = 0
        let (session, qrURL, port) = try await startWaitingSession(tunnel: tunnel, history: {
            historyCalls += 1
            return "secret"
        })
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }

        try await connected.socket.sendText("{\"t\":\"history\"}")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(connected.socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "history is ignored until the Mac allows the phone")
        XCTAssertEqual(historyCalls, 0)
    }

    func testHistoryWhenLiveReturnsText() async throws {
        try requireLoopbackBind()
        let (session, _, socket, _, _) = try await connectLive(history: { "first line\nsecond line" })
        defer { session.stop() }

        try await socket.sendText("{\"t\":\"history\",\"extra\":true}")
        let reply = try await readJSON(socket)
        XCTAssertEqual(reply["t"] as? String, "history")
        XCTAssertEqual(reply["text"] as? String, "first line\nsecond line")
    }

    func testHistoryRateLimitAllowsOnePerTwoSeconds() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let (session, _, socket, _, _) = try await connectLive(now: { clock.now }, history: { "history text" })
        defer { session.stop() }

        try await socket.sendText("{\"t\":\"history\"}")
        let first = try await readJSON(socket)
        XCTAssertEqual(first["t"] as? String, "history")
        XCTAssertEqual(first["text"] as? String, "history text")

        try await socket.sendText("{\"t\":\"history\"}")
        let limited = try await readJSON(socket)
        XCTAssertEqual(limited["t"] as? String, "notice")
        XCTAssertEqual(limited["text"] as? String, "History is limited to one request every 2 seconds.")

        clock.advance(2)
        try await socket.sendText("{\"t\":\"history\"}")
        let second = try await readJSON(socket)
        XCTAssertEqual(second["t"] as? String, "history")
        XCTAssertEqual(second["text"] as? String, "history text")
        XCTAssertEqual(session.state, .live)
    }

    func testHistoryNumbersFollowRepliesAndNoticesWithoutChangingTheRateLimit() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        var calls = 0
        let (session, _, socket, _, _) = try await connectLive(now: { clock.now }, history: {
            calls += 1
            return calls == 1 ? "current" : nil
        })
        defer { session.stop() }
        try await socket.sendText(#"{"t":"history","historyId":1}"#)
        let first = try await readJSON(socket)
        XCTAssertEqual(first["historyId"] as? Int, 1)
        XCTAssertEqual(first["pane"] as? String, "1")
        XCTAssertEqual(first["text"] as? String, "current")
        try await socket.sendText(#"{"t":"history","historyId":2}"#)
        let limited = try await readJSON(socket)
        XCTAssertEqual(limited["t"] as? String, "notice")
        XCTAssertEqual(limited["historyId"] as? Int, 2)
        XCTAssertEqual(limited["text"] as? String, "History is limited to one request every 2 seconds.")
        XCTAssertEqual(calls, 1)
        clock.advance(2)
        try await socket.sendText(#"{"t":"history","historyId":9007199254740991}"#)
        let unavailable = try await readJSON(socket)
        XCTAssertEqual(unavailable["t"] as? String, "notice")
        XCTAssertEqual(unavailable["historyId"] as? Int, 9_007_199_254_740_991)
        XCTAssertEqual(unavailable["text"] as? String, "History is not available.")
        XCTAssertEqual(calls, 2)
    }

    func testHistoryNumbersCoalesceAStalledBurstToTheLastWaitingRetry() async throws {
        try requireLoopbackBind()
        var calls = 0
        let (session, _, socket, _, _) = try await connectLive(history: {
            calls += 1
            return "initial"
        })
        defer { session.stop() }
        // A stalled connection can deliver several five-second retries together.
        for id in 1...4 {
            try await socket.sendText(#"{"t":"history","historyId":\#(id)}"#)
        }
        let first = try await readJSON(socket)
        XCTAssertEqual(first["historyId"] as? Int, 1)
        XCTAssertEqual(first["t"] as? String, "history")
        let limited = try await readJSON(socket)
        XCTAssertEqual(limited["historyId"] as? Int, 2)
        let recent = try await readJSON(socket)
        XCTAssertEqual(recent["t"] as? String, "notice")
        XCTAssertEqual(recent["historyId"] as? Int, 4)
        XCTAssertEqual(recent["text"] as? String, "History is limited to one request every 2 seconds.")
        XCTAssertEqual(calls, 1)
        try await socket.sendText(#"{"t":"ping"}"#)
        let next = try await readJSON(socket)
        XCTAssertEqual(next["t"] as? String, "pong")
    }

    func testInvalidHistoryNumbersDoNotReadHistoryOrConsumeTheNextRequest() async throws {
        try requireLoopbackBind()
        var calls = 0
        let (session, _, socket, _, _) = try await connectLive(history: {
            calls += 1
            return "legacy"
        })
        defer { session.stop() }
        for invalid in ["null", "true", "0", "-1", "1.5", #""2""#, "[]", "{}", "9007199254740992"] {
            try await socket.sendText(#"{"t":"history","historyId":\#(invalid)}"#)
        }
        try await socket.sendText(#"{"t":"ping"}"#)
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong")
        XCTAssertEqual(calls, 0)
        try await socket.sendText(#"{"t":"history"}"#)
        let legacy = try await readJSON(socket)
        XCTAssertEqual(legacy["t"] as? String, "history")
        XCTAssertNil(legacy["historyId"])
        XCTAssertEqual(legacy["text"] as? String, "legacy")
    }

    func testRapidHistoryRequestsAreRateLimitedNotMalformed() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let (session, _, socket, _, _) = try await connectLive(now: { clock.now }, history: { "text" })
        defer { session.stop() }

        try await socket.sendText("{\"t\":\"history\"}")
        for _ in 0..<10 {
            try await socket.sendText("{\"t\":\"history\"}")
        }
        let first = try await readJSON(socket)
        XCTAssertEqual(first["t"] as? String, "history")
        XCTAssertEqual(first["text"] as? String, "text")
        let notice = try await readJSON(socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "History is limited to one request every 2 seconds.")
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "early history requests stay silent and are not malformed")
        XCTAssertEqual(session.state, .live)

        clock.advance(2)
        try await socket.sendText("{\"t\":\"history\"}")
        let second = try await readJSON(socket)
        XCTAssertEqual(second["t"] as? String, "history")
        XCTAssertEqual(second["text"] as? String, "text")

        try await socket.sendText("{\"t\":\"history\"}")
        let secondNotice = try await readJSON(socket)
        XCTAssertEqual(secondNotice["t"] as? String, "notice")
        XCTAssertEqual(secondNotice["text"] as? String, "History is limited to one request every 2 seconds.")
    }

    func testHistoryUnavailableNotice() async throws {
        try requireLoopbackBind()
        let (session, _, socket, _, _) = try await connectLive(history: { nil })
        defer { session.stop() }

        try await socket.sendText("{\"t\":\"history\"}")
        let notice = try await readJSON(socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "History is not available.")
    }

    func testHistoryTextIsTrimmedToNewestBytesAtCharacterBoundary() async throws {
        try requireLoopbackBind()
        let ending = "E\u{0301}ND"
        let long = String(repeating: "😀", count: 5000) + ending
        XCTAssertGreaterThan(long.utf8.count, 16_384)
        let (session, _, socket, _, _) = try await connectLive(history: { long })
        defer { session.stop() }

        try await socket.sendText("{\"t\":\"history\"}")
        let reply = try await readJSON(socket)
        XCTAssertEqual(reply["t"] as? String, "history")
        let text = try XCTUnwrap(reply["text"] as? String)
        XCTAssertLessThanOrEqual(text.utf8.count, 16_384)
        XCTAssertNotNil(String(data: Data(text.utf8), encoding: .utf8))
        XCTAssertTrue(text.hasSuffix(ending), "the newest text is kept")
        XCTAssertEqual(text, String(repeating: "😀", count: 4094) + ending)
        XCTAssertFalse(text.unicodeScalars.contains("\u{FFFD}"))
    }

    func testHistoryTrimDoesNotSplitCombiningSequence() async throws {
        try requireLoopbackBind()
        let long = String(repeating: "a", count: 100) + "E\u{0301}" + String(repeating: "b", count: 16_382)
        let (session, _, socket, _, _) = try await connectLive(history: { long })
        defer { session.stop() }

        try await socket.sendText("{\"t\":\"history\"}")
        let reply = try await readJSON(socket)
        let text = try XCTUnwrap(reply["text"] as? String)
        XCTAssertEqual(text, String(repeating: "b", count: 16_382))
        XCTAssertFalse(text.contains("\u{0301}"))
    }

    func testPasteAndTypedInputForwardPasteFlag() async throws {
        try requireLoopbackBind()
        let log = InputLog()
        let (session, _, socket, _, _) = try await connectLive(input: { text, paste in
            log.values.append(text)
            log.pastes.append(paste)
            log.onInput?()
            return log.result
        })
        defer { session.stop() }

        let pasted = expectation(description: "paste forwarded")
        log.onInput = { pasted.fulfill() }
        try await socket.sendText("{\"t\":\"paste\",\"data\":\"echo pasted\\nsecond line\"}")
        await fulfillment(of: [pasted], timeout: 5)
        log.onInput = nil
        XCTAssertEqual(log.values, ["echo pasted\nsecond line"])
        XCTAssertEqual(log.pastes, [true])

        let typed = expectation(description: "typed input forwarded")
        log.onInput = { typed.fulfill() }
        try await socket.sendText("{\"t\":\"input\",\"data\":\"a\\u001b[A\"}")
        await fulfillment(of: [typed], timeout: 5)
        log.onInput = nil
        XCTAssertEqual(log.values, ["echo pasted\nsecond line", "a\u{1b}[A"])
        XCTAssertEqual(log.pastes, [true, false])

        let maxPaste = String(repeating: "x", count: 16_384)
        let boundary = expectation(description: "max paste forwarded")
        log.onInput = { boundary.fulfill() }
        try await socket.sendText("{\"t\":\"paste\",\"data\":\"\(maxPaste)\"}")
        await fulfillment(of: [boundary], timeout: 5)
        log.onInput = nil
        XCTAssertEqual(log.values.last, maxPaste)
        XCTAssertEqual(log.pastes.last, true)
    }

    func testEmptyOversizeAndNulPasteCountAsMalformed() async throws {
        try requireLoopbackBind()
        let log = InputLog()
        let (session, _, socket, _, _) = try await connectLive(input: { text, paste in
            log.values.append(text)
            log.pastes.append(paste)
            return .sent
        })
        defer { session.stop() }

        let empty = "{\"t\":\"paste\",\"data\":\"\"}"
        let oversize = "{\"t\":\"paste\",\"data\":\"\(String(repeating: "a", count: 16_385))\"}"
        let nulData = try JSONSerialization.data(withJSONObject: ["t": "paste", "data": "a\u{0}b"])
        let nul = String(decoding: nulData, as: UTF8.self)

        for _ in 0..<7 { try await socket.sendText(empty) }
        for _ in 0..<6 { try await socket.sendText(oversize) }
        for _ in 0..<6 { try await socket.sendText(nul) }
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "malformed pastes below the limit keep the socket open")
        XCTAssertTrue(log.values.isEmpty)
        XCTAssertTrue(log.pastes.isEmpty)

        try await socket.sendText(empty)
        let close = try await socket.readFrame()
        XCTAssertEqual(close.opcode, 8)
        let payload = [UInt8](close.payload)
        XCTAssertGreaterThanOrEqual(payload.count, 2)
        XCTAssertEqual(UInt16(payload[0]) << 8 | UInt16(payload[1]), 1008)
        XCTAssertEqual(String(decoding: payload.dropFirst(2), as: UTF8.self), "malformed")
    }

    func testPasteBudgetAllowsTwoPerSecondAndNoticesOnce() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let log = InputLog()
        let (session, _, socket, _, _) = try await connectLive(now: { clock.now }, input: { text, paste in
            log.values.append(text)
            log.pastes.append(paste)
            log.onInput?()
            return .sent
        })
        defer { session.stop() }

        let pasted = expectation(description: "pastes forwarded")
        pasted.expectedFulfillmentCount = 2
        log.onInput = { pasted.fulfill() }
        try await socket.sendText("{\"t\":\"paste\",\"data\":\"one\"}")
        try await socket.sendText("{\"t\":\"paste\",\"data\":\"two\"}")
        await fulfillment(of: [pasted], timeout: 5)
        log.onInput = nil
        XCTAssertEqual(log.values, ["one", "two"])
        XCTAssertEqual(log.pastes, [true, true])

        try await socket.sendText("{\"t\":\"paste\",\"data\":\"three\"}")
        let notice = try await readJSON(socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "Paste is limited to 2 per second.")
        XCTAssertEqual(log.pastes, [true, true], "an over-budget paste is dropped")

        try await socket.sendText("{\"t\":\"paste\",\"data\":\"four\"}")
        let typed = expectation(description: "typed input forwarded")
        log.onInput = { typed.fulfill() }
        try await socket.sendText("{\"t\":\"input\",\"data\":\"x\"}")
        await fulfillment(of: [typed], timeout: 5)
        log.onInput = nil
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "only one paste notice until a paste is accepted again")
        XCTAssertEqual(log.values, ["one", "two", "x"])
        XCTAssertEqual(log.pastes, [true, true, false])

        clock.advance(1)
        let accepted = expectation(description: "paste accepted after one second")
        log.onInput = { accepted.fulfill() }
        try await socket.sendText("{\"t\":\"paste\",\"data\":\"five\"}")
        await fulfillment(of: [accepted], timeout: 5)
        log.onInput = nil
        XCTAssertEqual(log.values, ["one", "two", "x", "five"])
        XCTAssertEqual(log.pastes, [true, true, false, true])
    }

    func testDroppedPasteDoesNotConsumePasteBudget() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let log = InputLog()
        let (session, _, socket, _, _) = try await connectLive(now: { clock.now }, input: { text, paste in
            log.values.append(text)
            log.pastes.append(paste)
            log.onInput?()
            return .sent
        })
        defer { session.stop() }

        let typed = expectation(description: "typed inputs forwarded")
        typed.expectedFulfillmentCount = 64
        log.onInput = { typed.fulfill() }
        for _ in 0..<64 {
            try await socket.sendText("{\"t\":\"input\",\"data\":\"x\"}")
        }
        await fulfillment(of: [typed], timeout: 5)
        log.onInput = nil
        XCTAssertEqual(log.values.count, 64)
        XCTAssertEqual(log.pastes.count, 64)
        XCTAssertTrue(log.pastes.allSatisfy { !$0 })

        try await socket.sendText("{\"t\":\"paste\",\"data\":\"dropped\"}")
        let notice = try await readJSON(socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "Input is arriving too fast; some input was dropped.")
        XCTAssertEqual(log.values.count, 64, "paste is dropped while the shared input window is full")

        clock.advance(1.01)
        let pasted = expectation(description: "pastes forwarded")
        pasted.expectedFulfillmentCount = 2
        log.onInput = { pasted.fulfill() }
        try await socket.sendText("{\"t\":\"paste\",\"data\":\"one\"}")
        try await socket.sendText("{\"t\":\"paste\",\"data\":\"two\"}")
        await fulfillment(of: [pasted], timeout: 5)
        log.onInput = nil
        XCTAssertEqual(log.values.suffix(2), ["one", "two"])
        XCTAssertEqual(log.pastes.suffix(2), [true, true],
                       "the dropped paste did not consume paste budget")
    }

    func testPasteWhenAgentControlsSendsNotice() async throws {
        try requireLoopbackBind()
        let log = InputLog()
        log.result = .agentControls
        let (session, _, socket, _, _) = try await connectLive(input: { text, paste in
            log.values.append(text)
            log.pastes.append(paste)
            return log.result
        })
        defer { session.stop() }

        try await socket.sendText("{\"t\":\"paste\",\"data\":\"blocked paste\"}")
        let notice = try await readJSON(socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "An agent controls this terminal. Input was not sent.")
        XCTAssertEqual(log.values, ["blocked paste"])
        XCTAssertEqual(log.pastes, [true])
    }

    func testHelloWithoutV2ClosesWith1008() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let (session, qrURL, port) = try await startWaitingSession(tunnel: tunnel)
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        let (socket, upgrade) = try await openRawWebSocket(port: port,
                                                          raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: paired.cookie))
        XCTAssertEqual(upgrade.status, 101)
        try await socket.sendText("{\"t\":\"hello\",\"ticket\":\"\(paired.ticket)\"}")
        let close = try await socket.readFrame()
        XCTAssertEqual(close.opcode, 8)
        let payload = [UInt8](close.payload)
        XCTAssertGreaterThanOrEqual(payload.count, 2)
        XCTAssertEqual(UInt16(payload[0]) << 8 | UInt16(payload[1]), 1008)
        XCTAssertEqual(String(decoding: payload.dropFirst(2), as: UTF8.self), "hello required")
        await waitForState(session) { $0 == .ended(.closed) }
        XCTAssertEqual(session.state, .ended(.closed))
    }

    func testBackgroundWorkspaceServesOnlyReviewedPanesThroughLoopback() async throws {
        let (helper, environment) = try await WorkspaceTests.privateWorkspaceHelper(for: self)
        let client = WorkspaceClient(helper: helper, environment: environment)
        let target = WorkspaceTarget(host: nil, name: "loopback")
        let initial = try await client.open(target, create: true, directory: nil, instance: nil,
                                            allowRequests: false, preferences: .init(), starter: .three)
        defer { initial.discard() }
        try await Task.detached {
            for (pane, title) in zip(initial.sessions, ["one", "private", "three"]) {
                try pane.input("printf '\\033]2;\(title)\\007'\r")
                for _ in 0..<100 {
                    if try pane.snapshot()?.title == title { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertEqual(try pane.snapshot()?.title, title)
            }
        }.value
        initial.discard()
        var listing: WorkspaceListing?
        for _ in 0..<40 {
            listing = try await client.list(host: nil).first { RemoteWorkspaceLease.eligible($0) }
            if listing != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let lease = try await RemoteWorkspaceLease.acquire(XCTUnwrap(listing), host: nil, client: client) { _ in [1, 3] }
        let tunnel = FakeTunnel()
        let assets = bundledAssets
        let controller = RemoteControlController(makeTunnel: { tunnel }, assets: { assets[$0] },
                                                 makeReadiness: { ImmediateReadiness() })
        defer { controller.stop() }
        try controller.startBackground(lease) { _ in XCTFail() }
        let session = try XCTUnwrap(controller.activeShares.first?.session)
        await waitForState(session, isWaitingForScan)
        guard case .waitingForScan(let url) = session.state else { return XCTFail("No QR code") }
        let port = try XCTUnwrap(tunnel.port)
        let paired = try await pairPhone(port: port, token: XCTUnwrap(url.fragment))
        let phone = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        let socket = phone.socket
        await waitForState(session) { $0 == .awaitingApproval(code: phone.code) }
        session.allow()
        _ = try await readJSON(socket)
        let list = try await readJSON(socket)
        let listed = try XCTUnwrap(list["items"] as? [[String: Any]])
        XCTAssertEqual(listed.compactMap { $0["title"] as? String }, ["one", "three"])
        let front = try await readJSON(socket)
        XCTAssertEqual(front["title"] as? String, "one")
        try await socket.sendText(#"{"t":"preview","pane":"2","request":1,"version":0}"#)
        let preview = try await readJSON(socket)
        let screen = try XCTUnwrap(preview["screen"] as? [String: Any])
        XCTAssertEqual(screen["title"] as? String, "three")
        XCTAssertEqual(session.selectedPaneID, "1")
        try await socket.sendText(#"{"t":"input","pane":"1","data":"printf 'LOOP_%s\\n' BACK\r"}"#)
        for _ in 0..<100 where lease.panes[0].snapshot?.text.contains("LOOP_BACK") != true {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(lease.panes[0].snapshot?.text.contains("LOOP_BACK") == true)
        XCTAssertFalse(lease.panes[1].snapshot?.text.contains("LOOP_BACK") == true)
    }

    func testBackgroundPreviewDoesNotSelectOrAcknowledgeTheFocusedPane() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let log = InputLog()
        let panes = ["1", "2"].map { id in
            RemoteSharedPane(id: id, isSSH: id == "2", input: { text, _ in
                log.values.append(id + text)
                return .sent
            }, readHistory: { $0(nil) })
        }
        let (session, url, port) = try await startWaitingMultiSession(tunnel: FakeTunnel(), panes: panes, now: { clock.now })
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(url.fragment))
        let phone = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        let socket = phone.socket
        await waitForState(session) { $0 == .awaitingApproval(code: phone.code) }
        session.updateScreen(try makeSnapshot(title: "front"), appearance: .standard, pane: "1")
        session.updateScreen(try makeTwoRowSnapshot(title: "back", firstRowText: "B"), appearance: .standard, pane: "2")
        let preview = #"{"t":"preview","pane":"2","request":1,"version":0}"#
        try await socket.sendText(preview)
        try await socket.sendText(#"{"t":"ping"}"#)
        let ping = try await readJSON(socket)
        XCTAssertEqual(ping["t"] as? String, "pong")
        session.allow()
        _ = try await readJSON(socket)
        let list = try await readJSON(socket)
        XCTAssertEqual(list["previews"] as? Bool, true)
        let listed = try XCTUnwrap(list["items"] as? [[String: Any]])
        XCTAssertEqual(listed.compactMap { $0["title"] as? String }, ["front", "SSH · back"])
        let front = try await readJSON(socket)
        XCTAssertEqual(front["seq"] as? Int, 1)
        try await socket.sendText(preview)
        let result = try await readJSON(socket)
        XCTAssertEqual(result["t"] as? String, "preview")
        XCTAssertEqual(result["request"] as? Int, 1)
        let screen = try XCTUnwrap(result["screen"] as? [String: Any])
        XCTAssertEqual(screen["pane"] as? String, "2")
        XCTAssertEqual(screen["title"] as? String, "back")
        XCTAssertEqual(screen["base"] as? Int, 0)
        XCTAssertEqual(session.selectedPaneID, "1")
        try await socket.sendText(#"{"t":"input","pane":"2","data":"x"}"#)
        try await socket.sendText(#"{"t":"input","pane":"1","data":"y"}"#)
        clock.advance(1)
        try await socket.sendText(#"{"t":"preview","pane":"2","request":2,"version":1}"#)
        let same = try await readJSON(socket)
        XCTAssertEqual(same["status"] as? String, "same")
        XCTAssertEqual(log.values, ["1y"])
        try await socket.sendText(preview)
        try await socket.sendText(#"{"t":"ping"}"#)
        let rateLimited = try await readJSON(socket)
        XCTAssertEqual(rateLimited["t"] as? String, "pong")
        clock.advance(1)
        session.updateScreen(try makeSnapshot(title: "back", offset: 1), appearance: .standard, pane: "2")
        try await socket.sendText(preview)
        let paused = try await readJSON(socket)
        XCTAssertEqual(paused["status"] as? String, "paused")
        XCTAssertNil(paused["screen"])
        session.removePane(id: "2")
        _ = try await readJSON(socket)
        clock.advance(1)
        try await socket.sendText(preview)
        try await socket.sendText(#"{"t":"ping"}"#)
        let after = try await readJSON(socket)
        XCTAssertEqual(after["t"] as? String, "pong")
    }

    func testDelayedHistoryCannotReturnAfterSwitchingAwayAndBack() async throws {
        try requireLoopbackBind()
        var reply: RemoteSharedPane.HistoryReply?
        let panes = [
            RemoteSharedPane(id: "1", input: { _, _ in .sent }, readHistory: { reply = $0 }),
            RemoteSharedPane(id: "2", input: { _, _ in .sent }, history: { nil })
        ]
        let (session, url, port) = try await startWaitingMultiSession(tunnel: FakeTunnel(), panes: panes)
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(url.fragment))
        let phone = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: phone.code) }
        session.allow()
        let socket = phone.socket
        _ = try await readJSON(socket)
        _ = try await readJSON(socket)
        try await socket.sendText(#"{"t":"history","pane":"1","historyId":1}"#)
        for id in ["2", "1"] {
            try await socket.sendText(#"{"t":"select","pane":"\#(id)"}"#)
            let list = try await readJSON(socket)
            XCTAssertEqual(list["active"] as? String, id)
        }
        try XCTUnwrap(reply)("old output")
        try await socket.sendText(#"{"t":"ping"}"#)
        let after = try await readJSON(socket)
        XCTAssertEqual(after["t"] as? String, "pong")
    }

    func testMultiPaneSwitchInputHistoryAndRemoval() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let log1 = InputLog()
        let log2 = InputLog()
        let panes = [
            RemoteSharedPane(id: "1", input: { text, paste in
                log1.values.append(text)
                log1.pastes.append(paste)
                return log1.result
            }, history: { "history one" }),
            RemoteSharedPane(id: "2", input: { text, paste in
                log2.values.append(text)
                log2.pastes.append(paste)
                return log2.result
            }, history: { "history two" })
        ]
        let (session, qrURL, port) = try await startWaitingMultiSession(tunnel: tunnel, panes: panes)
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }

        session.updateScreen(try makeSnapshot(title: "one"), appearance: .standard, pane: "1")
        session.allow()
        await waitForState(session) { $0 == .live }

        let resumeMessage = try await readJSON(connected.socket)
        XCTAssertEqual(resumeMessage["t"] as? String, "resume")
        let panesMessage = try await readJSON(connected.socket)
        XCTAssertEqual(panesMessage["t"] as? String, "panes")
        XCTAssertEqual(panesMessage["active"] as? String, "1")
        let items = try XCTUnwrap(panesMessage["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["id"] as? String }, ["1", "2"])
        XCTAssertEqual(items[0]["title"] as? String, "one")
        XCTAssertEqual(items[1]["title"] as? String, "")
        XCTAssertEqual(items[0]["agent"] as? Bool, false)
        XCTAssertEqual(items[0]["exited"] as? Bool, false)

        let firstFrame = try await readJSON(connected.socket)
        XCTAssertEqual(firstFrame["t"] as? String, "screen")
        XCTAssertEqual(firstFrame["pane"] as? String, "1")
        XCTAssertEqual((firstFrame["seq"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((firstFrame["base"] as? NSNumber)?.intValue, 0)

        // Updating an unselected pane stores it without streaming rows; a title change sends panes.
        session.updateScreen(try makeTwoRowSnapshot(title: "two", firstRowText: "A"), appearance: .standard, pane: "2")
        let updatedPanes = try await readJSON(connected.socket)
        XCTAssertEqual(updatedPanes["t"] as? String, "panes")
        let updatedItems = try XCTUnwrap(updatedPanes["items"] as? [[String: Any]])
        XCTAssertEqual(updatedItems[1]["title"] as? String, "two")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let noScreenPong = try await readJSON(connected.socket)
        XCTAssertEqual(noScreenPong["t"] as? String, "pong", "an unselected pane sends no screen")

        // Select pane 2: panes(active "2") then a full frame of pane 2.
        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"2\",\"request\":7}")
        let selectedPanes = try await readJSON(connected.socket)
        XCTAssertEqual(selectedPanes["t"] as? String, "panes")
        XCTAssertEqual(selectedPanes["active"] as? String, "2")
        XCTAssertEqual(selectedPanes["request"] as? Int, 7)
        let pane2Frame = try await readJSON(connected.socket)
        XCTAssertEqual(pane2Frame["t"] as? String, "screen")
        XCTAssertEqual(pane2Frame["pane"] as? String, "2")
        XCTAssertEqual((pane2Frame["base"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((pane2Frame["seq"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual(pane2Frame["title"] as? String, "two")

        // A stale ack for the old seq does not clear the in-flight frame; a new update waits.
        try await connected.socket.sendText("{\"t\":\"ack\",\"seq\":1}")
        session.updateScreen(try makeTwoRowSnapshot(title: "two", firstRowText: "B"), appearance: .standard, pane: "2")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let stalePong = try await readJSON(connected.socket)
        XCTAssertEqual(stalePong["t"] as? String, "pong", "the newer frame waits until seq 2 is acked")
        try await connected.socket.sendText("{\"t\":\"ack\",\"seq\":2}")
        let delta = try await readJSON(connected.socket)
        XCTAssertEqual(delta["t"] as? String, "screen")
        XCTAssertEqual(delta["pane"] as? String, "2")
        XCTAssertEqual((delta["seq"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual((delta["base"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((delta["changed"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue }, [0])

        // Input addressed to pane 1 after selecting pane 2 is dropped silently.
        try await connected.socket.sendText("{\"t\":\"input\",\"data\":\"old\",\"pane\":\"1\"}")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let droppedPong = try await readJSON(connected.socket)
        XCTAssertEqual(droppedPong["t"] as? String, "pong")
        XCTAssertTrue(log1.values.isEmpty)
        XCTAssertTrue(log2.values.isEmpty)

        // Input without a pane goes to the selected pane's input closure.
        try await connected.socket.sendText("{\"t\":\"input\",\"data\":\"typed\"}")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let typedPong = try await readJSON(connected.socket)
        XCTAssertEqual(typedPong["t"] as? String, "pong")
        XCTAssertEqual(log2.values, ["typed"])
        XCTAssertTrue(log1.values.isEmpty)

        // History reads from the selected pane and carries its pane id.
        try await connected.socket.sendText("{\"t\":\"history\"}")
        let history = try await readJSON(connected.socket)
        XCTAssertEqual(history["t"] as? String, "history")
        XCTAssertEqual(history["pane"] as? String, "2")
        XCTAssertEqual(history["text"] as? String, "history two")

        // Removing the selected pane switches to the remaining one: panes then a full frame.
        session.removePane(id: "2")
        XCTAssertEqual(session.selectedPaneID, "1")
        XCTAssertEqual(session.paneIDs, ["1"])
        let removedPanes = try await readJSON(connected.socket)
        XCTAssertEqual(removedPanes["t"] as? String, "panes")
        XCTAssertEqual(removedPanes["active"] as? String, "1")
        let removedItems = try XCTUnwrap(removedPanes["items"] as? [[String: Any]])
        XCTAssertEqual(removedItems.count, 1)
        XCTAssertEqual(removedItems.first?["id"] as? String, "1")
        let pane1Frame = try await readJSON(connected.socket)
        XCTAssertEqual(pane1Frame["t"] as? String, "screen")
        XCTAssertEqual(pane1Frame["pane"] as? String, "1")
        XCTAssertEqual((pane1Frame["base"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((pane1Frame["seq"] as? NSNumber)?.intValue, 4)

        // Removing the last pane ends the session.
        session.removePane(id: "1")
        XCTAssertEqual(session.state, .ended(.stopped))
        let end = try await readJSON(connected.socket)
        XCTAssertEqual(end["t"] as? String, "end")
        XCTAssertEqual(end["reason"] as? String, "stopped")
    }

    func testAddingTitledPaneToLiveSessionSendsItsTitleInFirstPanesMessage() async throws {
        try requireLoopbackBind()
        let (session, _, socket, _, _) = try await connectLive()
        defer { session.stop() }
        let initial = try makeSnapshot(title: "added")
        let added = RemoteSharedPane(id: "2", input: { _, _ in .sent }, history: { nil })
        XCTAssertTrue(session.addPane(added, initial: (snapshot: initial, appearance: .standard)))
        let panes = try await readJSON(socket)
        XCTAssertEqual(panes["t"] as? String, "panes")
        let items = try XCTUnwrap(panes["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["id"] as? String }, ["1", "2"])
        XCTAssertEqual(items.first { $0["id"] as? String == "2" }?["title"] as? String, "added")
    }

    func testSelectUnknownPaneCountsAsMalformed() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let panes = [
            RemoteSharedPane(id: "1", input: { _, _ in .sent }, history: { nil }),
            RemoteSharedPane(id: "2", input: { _, _ in .sent }, history: { nil })
        ]
        let (session, qrURL, port) = try await startWaitingMultiSession(tunnel: tunnel, panes: panes)
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }
        session.allow()
        await waitForState(session) { $0 == .live }
        let resumeMessage = try await readJSON(connected.socket)
        XCTAssertEqual(resumeMessage["t"] as? String, "resume")
        let initialPanes = try await readJSON(connected.socket)
        XCTAssertEqual(initialPanes["t"] as? String, "panes")

        for _ in 0..<19 {
            try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"99\"}")
            let panes = try await readJSON(connected.socket)
            XCTAssertEqual(panes["t"] as? String, "panes")
            XCTAssertEqual(panes["active"] as? String, "1", "an unknown pane select restores the current pane")
        }
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(connected.socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "nineteen malformed selects keep the socket open")
        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"99\"}")
        let close = try await connected.socket.readFrame()
        XCTAssertEqual(close.opcode, 8)
        let payload = [UInt8](close.payload)
        XCTAssertGreaterThanOrEqual(payload.count, 2)
        XCTAssertEqual(UInt16(payload[0]) << 8 | UInt16(payload[1]), 1008)
        XCTAssertEqual(String(decoding: payload.dropFirst(2), as: UTF8.self), "malformed")
    }

    func testSelectRateLimitIgnoresExtrasWithOneNotice() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let tunnel = FakeTunnel()
        let panes = [
            RemoteSharedPane(id: "1", input: { _, _ in .sent }, history: { nil }),
            RemoteSharedPane(id: "2", input: { _, _ in .sent }, history: { nil })
        ]
        let (session, qrURL, port) = try await startWaitingMultiSession(tunnel: tunnel, panes: panes,
                                                                       now: { clock.now })
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }
        session.allow()
        await waitForState(session) { $0 == .live }
        let resumeMessage = try await readJSON(connected.socket)
        XCTAssertEqual(resumeMessage["t"] as? String, "resume")
        let initialPanes = try await readJSON(connected.socket)
        XCTAssertEqual(initialPanes["t"] as? String, "panes")

        // Four selects within one second are accepted.
        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"2\"}")
        let switched = try await readJSON(connected.socket)
        XCTAssertEqual(switched["t"] as? String, "panes")
        XCTAssertEqual(switched["active"] as? String, "2")
        XCTAssertEqual(session.selectedPaneID, "2")
        for _ in 0..<3 {
            try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"2\"}")
        }
        // The fifth select within the same second is ignored and noticed once; the server
        // force-resends panes so the phone stays on the pane it actually selected.
        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"1\"}")
        let notice = try await readJSON(connected.socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "Switching panes too fast.")
        XCTAssertEqual(session.selectedPaneID, "2")
        let reverted = try await readJSON(connected.socket)
        XCTAssertEqual(reverted["t"] as? String, "panes")
        XCTAssertEqual(reverted["active"] as? String, "2")
        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"1\"}")
        let stillReverted = try await readJSON(connected.socket)
        XCTAssertEqual(stillReverted["t"] as? String, "panes")
        XCTAssertEqual(stillReverted["active"] as? String, "2")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(connected.socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "only one select notice is sent")

        clock.advance(1.01)
        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"1\"}")
        let accepted = try await readJSON(connected.socket)
        XCTAssertEqual(accepted["t"] as? String, "panes")
        XCTAssertEqual(accepted["active"] as? String, "1")
        XCTAssertEqual(session.selectedPaneID, "1")
    }

    func testSwitchingBackToScrollbackPausedPaneSendsNoticeAgain() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let panes = [
            RemoteSharedPane(id: "1", input: { _, _ in .sent }, history: { nil }),
            RemoteSharedPane(id: "2", input: { _, _ in .sent }, history: { nil })
        ]
        let (session, qrURL, port) = try await startWaitingMultiSession(tunnel: tunnel, panes: panes)
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }
        session.updateScreen(try makeSnapshot(title: "one"), appearance: .standard, pane: "1")
        session.allow()
        await waitForState(session) { $0 == .live }
        let resumeMessage = try await readJSON(connected.socket)
        XCTAssertEqual(resumeMessage["t"] as? String, "resume")
        let initialPanes = try await readJSON(connected.socket)
        XCTAssertEqual(initialPanes["t"] as? String, "panes")
        let initialFrame = try await readJSON(connected.socket)
        XCTAssertEqual(initialFrame["t"] as? String, "screen")

        session.updateScreen(try makeSnapshot(title: "one", offset: 3), appearance: .standard, pane: "1")
        let firstNotice = try await readJSON(connected.socket)
        XCTAssertEqual(firstNotice["t"] as? String, "notice")
        XCTAssertEqual(firstNotice["text"] as? String, "The Mac is showing scrollback. The phone view is paused.")

        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"2\"}")
        let pane2Panes = try await readJSON(connected.socket)
        XCTAssertEqual(pane2Panes["t"] as? String, "panes")
        XCTAssertEqual(pane2Panes["active"] as? String, "2")

        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"1\"}")
        let pane1Panes = try await readJSON(connected.socket)
        XCTAssertEqual(pane1Panes["t"] as? String, "panes")
        XCTAssertEqual(pane1Panes["active"] as? String, "1")
        let secondNotice = try await readJSON(connected.socket)
        XCTAssertEqual(secondNotice["t"] as? String, "notice")
        XCTAssertEqual(secondNotice["text"] as? String, "The Mac is showing scrollback. The phone view is paused.")
    }

    func testLastPaneShutdownAfterFailureFinishesTheControllerSession() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let controller = RemoteControlController()
        controller.start(for: terminal, anchor: nil)
        XCTAssertFalse(controllerSessionIsNil(controller), "starting creates a session")
        terminal.shutdown()
        XCTAssertTrue(controllerSessionIsNil(controller), "closing the last pane after a failure finishes the session")
    }

    func testPhoneWaitingForApprovalReopensAClosedPanelWithoutTakingTheKeyboard() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let tunnel = FakeTunnel(), assets = bundledAssets
        let controller = RemoteControlController(makeTunnel: { tunnel }, assets: { assets[$0] },
                                                 makeReadiness: { ImmediateReadiness() })
        defer { controller.stop(); terminal.shutdown() }
        controller.start(for: terminal, anchor: nil)
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        var qrURL: URL?
        try await waitUntil {
            if case .waitingForScan(let url)? = controller.activeState { qrURL = url }
            return qrURL != nil
        }
        let token = try XCTUnwrap(qrURL?.fragment)
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RemoteControlPanel }.last { $0.isVisible })
        let requests = panel.keyboardRequests
        XCTAssertEqual(requests, 1, "starting a share takes the keyboard")
        panel.performClose(nil)
        try await waitUntil { !controller.isPanelVisible }
        XCTAssertTrue(controller.isActive, "closing the panel keeps the share")
        let port = try XCTUnwrap(tunnel.port)
        let paired = try await pairPhone(port: port, token: token)
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        try await waitUntil { controller.isPanelVisible }
        XCTAssertEqual(controller.activeState, .awaitingApproval(code: connected.code))
        XCTAssertTrue(controller.isPanelVisible)
        // Return is Allow's shortcut, so a panel that opens by itself must not be key.
        XCTAssertEqual(panel.keyboardRequests, requests)
        // Closing the panel on the approval question declines the phone instead of hiding the question.
        panel.performClose(nil)
        try await waitUntil { !controller.isActive }
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertEqual(tunnel.stops, 1)
    }

    func testHiddenPanelReturnsForQRWithoutTakingTheKeyboard() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let tunnel = FakeTunnel(), assets = bundledAssets
        let readiness = HoldingReadiness()
        let controller = RemoteControlController(makeTunnel: { tunnel }, assets: { assets[$0] },
                                                 makeReadiness: { readiness })
        defer { controller.stop(); terminal.shutdown() }
        controller.start(for: terminal, anchor: nil)
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        try await waitUntil { readiness.host != nil }
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RemoteControlPanel }.last { $0.isVisible })
        let requests = panel.keyboardRequests
        XCTAssertEqual(requests, 1, "starting a share takes the keyboard")
        panel.performClose(nil)
        try await waitUntil { !controller.isPanelVisible }
        guard case .publishingAddress? = controller.activeState else {
            return XCTFail("expected publishingAddress, got \(String(describing: controller.activeState))")
        }
        readiness.complete(true)
        try await waitUntil { controller.isPanelVisible }
        guard case .waitingForScan? = controller.activeState else {
            return XCTFail("expected waitingForScan, got \(String(describing: controller.activeState))")
        }
        XCTAssertEqual(panel.keyboardRequests, requests, "a panel that returns for the QR must not take the keyboard")
        XCTAssertTrue(panel.isVisible)
    }

    func testControllerKeepsOneDisplayAwakeWhileSharesWaitForTheirAddresses() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminals = try (0..<2).map { _ in try TerminalView(headless: true, forceSoftware: true) }
        let tunnels = [FakeTunnel(), FakeTunnel()]
        var tunnelSupply = tunnels
        let readinesses = [HoldingReadiness(), HoldingReadiness()]
        var readinessSupply = readinesses
        let assets = bundledAssets
        var begins = 0, ends = 0
        let controller = RemoteControlController(
            candidates: { terminals },
            makeTunnel: { tunnelSupply.removeFirst() },
            assets: { assets[$0] },
            makeReadiness: { readinessSupply.removeFirst() },
            beginAwake: {
                begins += 1
                return NSObject()
            },
            endAwake: { _ in ends += 1 }
        )
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(condition())
        }

        controller.start(for: terminals[0], anchor: nil)
        try await waitUntil { readinesses[0].host != nil }
        XCTAssertEqual(begins, 1, "the first waiting share holds one assertion")
        XCTAssertEqual(ends, 0)

        controller.startAnother(for: terminals[1], anchor: nil)
        try await waitUntil { readinesses[1].host != nil }
        XCTAssertEqual(begins, 1, "two waiting shares share one assertion")
        XCTAssertEqual(ends, 0)
        let shares = controller.shares
        XCTAssertEqual(shares.count, 2)

        readinesses[0].complete(true)
        try await waitUntil { if case .waitingForScan? = shares[0].state { return true }; return false }
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 0, "the second share is still waiting for its address")

        readinesses[1].complete(true)
        try await waitUntil { if case .waitingForScan? = shares[1].state { return true }; return false }
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 1, "the assertion ends once no share is waiting")
    }

    func testControllerEndsDisplayAwakeWhenWaitingShareStops() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let tunnel = FakeTunnel()
        let readinesses = [HoldingReadiness(), HoldingReadiness()]
        var readinessSupply = readinesses
        let assets = bundledAssets
        var begins = 0, ends = 0
        let controller = RemoteControlController(
            makeTunnel: { tunnel },
            assets: { assets[$0] },
            makeReadiness: { readinessSupply.removeFirst() },
            beginAwake: {
                begins += 1
                return NSObject()
            },
            endAwake: { _ in ends += 1 }
        )
        defer { controller.stop(); terminal.shutdown() }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(condition())
        }

        controller.start(for: terminal, anchor: nil)
        try await waitUntil { readinesses[0].host != nil }
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 0)

        controller.stop()
        XCTAssertEqual(ends, 1, "stopping the only waiting share ends the assertion")
        XCTAssertEqual(begins, 1)
        controller.stop()
        XCTAssertEqual(ends, 1, "stopping again must not end a second assertion")

        controller.start(for: terminal, anchor: nil)
        try await waitUntil { readinesses[1].host != nil }
        XCTAssertEqual(begins, 2, "a new waiting period holds a new assertion")
        XCTAssertEqual(ends, 1)
    }

    func testControllerEndsDisplayAwakeWhenReadinessFails() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let tunnel = FakeTunnel()
        let readiness = HoldingReadiness()
        let assets = bundledAssets
        var begins = 0, ends = 0
        let controller = RemoteControlController(
            makeTunnel: { tunnel },
            assets: { assets[$0] },
            makeReadiness: { readiness },
            beginAwake: {
                begins += 1
                return NSObject()
            },
            endAwake: { _ in ends += 1 }
        )
        defer { controller.stop(); terminal.shutdown() }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(condition())
        }

        controller.start(for: terminal, anchor: nil)
        try await waitUntil { readiness.host != nil }
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 0)

        readiness.complete(false)
        try await waitUntil { !controller.isActive }
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 1, "a failed readiness check ends the assertion")
    }

    /// Two phones pair, wait for approval, type and reconnect at once without reaching each other's share.
    func testTwoPhonesPairTypeAndReconnectIndependently() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        var preferences = TerminalPreferences()
        preferences.shell = "/bin/cat"
        let terminals = try (0..<2).map { _ in
            try TerminalView(headless: false, forceSoftware: true, forceShaderFailure: false, initial: preferences)
        }
        let tunnels = [FakeTunnel(), FakeTunnel()]
        var supply = tunnels
        let assets = bundledAssets
        let controller = RemoteControlController(candidates: { terminals }, makeTunnel: { supply.removeFirst() },
                                                 assets: { assets[$0] }, makeReadiness: { ImmediateReadiness() })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }
        func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(condition(), what)
        }
        func next(_ type: String, from socket: RawSocket) async throws -> [String: Any] {
            for _ in 0..<50 {
                let message = try await readJSON(socket)
                if message["t"] as? String == type { return message }
            }
            throw RawSocketError.badResponse
        }

        controller.start(for: terminals[0], anchor: nil)
        controller.startAnother(for: terminals[1], anchor: nil)
        let shares = controller.shares
        XCTAssertEqual(shares.map(\.number), [1, 2])
        var phones: [(port: UInt16, cookie: String, ticket: String, socket: RawSocket)] = []
        for (share, tunnel) in zip(shares, tunnels) {
            var token: String?
            try await waitUntil("QR code for phone \(share.number)") {
                if case .waitingForScan(let url)? = share.state { token = url.fragment }
                return token != nil
            }
            let port = try XCTUnwrap(tunnel.port)
            let paired = try await pairPhone(port: port, token: try XCTUnwrap(token))
            let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
            try await waitUntil("approval for phone \(share.number)") { share.state == .awaitingApproval(code: connected.code) }
            phones.append((port, paired.cookie, paired.ticket, connected.socket))
        }
        XCTAssertNotEqual(phones[0].port, phones[1].port)

        // One phone's cookie does not open the other share.
        let (stranger, refused) = try await openRawWebSocket(
            port: phones[1].port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: phones[0].cookie))
        XCTAssertNotEqual(refused.status, 101)
        stranger.disconnect()

        // Allow Phone 2 approves only phone 2.
        func click(_ title: String) throws {
            func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
            let buttons = NSApp.windows.compactMap { $0 as? RemoteControlPanel }.filter(\.isVisible)
                .compactMap(\.contentView).flatMap(views).compactMap { $0 as? NSButton }.filter { $0.title == title }
            XCTAssertEqual(buttons.count, 1, title)
            try XCTUnwrap(buttons.first).performClick(nil)
        }
        try click("Allow Phone 2")
        XCTAssertEqual(shares[1].state, .live)
        guard case .awaitingApproval? = shares[0].state else { return XCTFail("phone 1 must still wait") }
        try click("Allow Phone 1")
        XCTAssertEqual(shares[0].state, .live)

        var resumeTokens: [String] = []
        for (index, phone) in phones.enumerated() {
            let resume = try await next("resume", from: phone.socket)
            resumeTokens.append(try XCTUnwrap(resume["token"] as? String))
            try await phone.socket.sendText("{\"t\":\"input\",\"data\":\"typed-on-\(index + 1)\"}")
        }
        XCTAssertNotEqual(resumeTokens[0], resumeTokens[1])
        for (index, terminal) in terminals.enumerated() {
            try await waitUntil("input for pane \(index + 1)") { (try? terminal.session.recentText())?.contains("typed-on-\(index + 1)") == true }
            XCTAssertFalse(try terminal.session.recentText().contains("typed-on-\(2 - index)"))
        }

        // Phone 1 drops: phone 2 stays live, and only phone 1's token resumes phone 1.
        phones[0].socket.disconnect()
        try await waitUntil("phone 1 reconnecting") { if case .reconnecting? = shares[0].state { return true } else { return false } }
        XCTAssertEqual(shares[1].state, .live)
        let (resumed, upgrade) = try await openRawWebSocket(
            port: phones[0].port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: phones[0].cookie))
        XCTAssertEqual(upgrade.status, 101)
        try await resumed.sendText("{\"t\":\"hello\",\"v\":2,\"resume\":\"\(resumeTokens[0])\"}")
        try await waitUntil("phone 1 live again") { shares[0].state == .live }

        // Stopping phone 1 ends only its session and tunnel.
        controller.stop(shares[0])
        let end = try await next("end", from: resumed)
        XCTAssertEqual(end["reason"] as? String, "stopped")
        XCTAssertEqual(tunnels.map(\.stops), [1, 0])
        XCTAssertEqual(shares[1].state, .live)
        try await phones[1].socket.sendText("{\"t\":\"input\",\"data\":\"still-here\"}")
        try await waitUntil("phone 2 still types") { (try? terminals[1].session.recentText())?.contains("still-here") == true }
    }

    func testPanelShowsTheEarlierSettingsDownloadFailureAndAllowsRetry() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let error = CloudflaredInstallError.download("offline")
        let cloudflared = CloudflaredManager(pathEnvironment: { nil }, isExecutable: { _ in false },
                                             installerFactory: {
            CloudflaredInstaller(fetch: { _, completion in completion(.failure(error)) })
        })
        let downloadFinished = expectation(description: "Settings download finished")
        cloudflared.install { _ in downloadFinished.fulfill() }
        await fulfillment(of: [downloadFinished], timeout: 5)
        let message = try XCTUnwrap(error.errorDescription)
        XCTAssertEqual(cloudflared.download, .failed(message: message))

        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let missing = FakeTunnel(startError: .notInstalled)
        let available = FakeTunnel()
        var canStart = false
        let assets = bundledAssets
        let controller = RemoteControlController(makeTunnel: { canStart ? available : missing },
                                                 assets: { assets[$0] },
                                                 makeReadiness: { ImmediateReadiness() },
                                                 cloudflared: cloudflared)
        defer { controller.stop(); terminal.shutdown() }
        controller.start(for: terminal, anchor: nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while controller.isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(missing.starts, 1)
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RemoteControlPanel }.last { $0.isVisible })

        func visibleViews(_ view: NSView) -> [NSView] {
            guard !view.isHidden else { return [] }
            return [view] + view.subviews.flatMap(visibleViews)
        }
        let views = visibleViews(try XCTUnwrap(panel.contentView))
        XCTAssertTrue(views.compactMap { $0 as? NSTextField }.contains { $0.stringValue == message })
        let buttons = views.compactMap { $0 as? NSButton }
        XCTAssertTrue(buttons.contains { $0.title == "Retry download" })
        let retry = try XCTUnwrap(buttons.first { $0.title == "Retry" })
        canStart = true
        retry.performClick(nil)
        let retryDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while available.starts == 0, ContinuousClock.now < retryDeadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(available.starts, 1)
    }

    func testRetryOrdersPaneIDsNumerically() {
        let sorted = ["10", "2", "1", "3"].sorted(by: RemoteControlController.paneIDComesBefore)
        XCTAssertEqual(sorted, ["1", "2", "3", "10"])
    }

    private func controllerSessionIsNil(_ controller: RemoteControlController) -> Bool {
        controller.shares.isEmpty
    }

    func testTitleChangeOnUnselectedPaneSendsUpdatedPanes() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let panes = [
            RemoteSharedPane(id: "1", input: { _, _ in .sent }, history: { nil }),
            RemoteSharedPane(id: "2", input: { _, _ in .sent }, history: { nil })
        ]
        let (session, qrURL, port) = try await startWaitingMultiSession(tunnel: tunnel, panes: panes)
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }
        session.updateScreen(try makeSnapshot(title: "one"), appearance: .standard, pane: "1")
        session.allow()
        await waitForState(session) { $0 == .live }
        let resumeMessage = try await readJSON(connected.socket)
        XCTAssertEqual(resumeMessage["t"] as? String, "resume")
        let initial = try await readJSON(connected.socket)
        XCTAssertEqual(initial["t"] as? String, "panes")
        let initialFrame = try await readJSON(connected.socket)
        XCTAssertEqual(initialFrame["t"] as? String, "screen")
        XCTAssertEqual(initialFrame["pane"] as? String, "1")

        session.updateScreen(try makeSnapshot(title: "two"), appearance: .standard, pane: "2")
        let updated = try await readJSON(connected.socket)
        XCTAssertEqual(updated["t"] as? String, "panes")
        XCTAssertEqual(updated["active"] as? String, "1")
        let items = try XCTUnwrap(updated["items"] as? [[String: Any]])
        XCTAssertEqual(items[0]["title"] as? String, "one")
        XCTAssertEqual(items[1]["title"] as? String, "two")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(connected.socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "an unselected pane sends no screen")
    }

    func testRejectedSelectRepaintsTheStillSelectedPane() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let tunnel = FakeTunnel()
        let panes = [
            RemoteSharedPane(id: "1", input: { _, _ in .sent }, history: { nil }),
            RemoteSharedPane(id: "2", input: { _, _ in .sent }, history: { nil })
        ]
        let (session, qrURL, port) = try await startWaitingMultiSession(tunnel: tunnel, panes: panes,
                                                                       now: { clock.now })
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }
        session.updateScreen(try makeSnapshot(title: "one"), appearance: .standard, pane: "1")
        session.updateScreen(try makeSnapshot(title: "two"), appearance: .standard, pane: "2")
        session.allow()
        await waitForState(session) { $0 == .live }

        let resumeMessage = try await readJSON(connected.socket)
        XCTAssertEqual(resumeMessage["t"] as? String, "resume")
        let initialPanes = try await readJSON(connected.socket)
        XCTAssertEqual(initialPanes["t"] as? String, "panes")
        XCTAssertEqual(initialPanes["active"] as? String, "1")
        let initialScreen = try await readJSON(connected.socket)
        XCTAssertEqual(initialScreen["t"] as? String, "screen")
        XCTAssertEqual(initialScreen["pane"] as? String, "1")
        XCTAssertEqual((initialScreen["base"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((initialScreen["seq"] as? NSNumber)?.intValue, 1)
        try await connected.socket.sendText("{\"t\":\"ack\",\"seq\":1}")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let ackedPong = try await readJSON(connected.socket)
        XCTAssertEqual(ackedPong["t"] as? String, "pong")

        // Four selects within one second are accepted, leaving the 4th target selected and acked.
        let targets = ["2", "1", "2", "1"]
        var nextSeq = 2
        for target in targets {
            try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"\(target)\"}")
            let panesMessage = try await readJSON(connected.socket)
            XCTAssertEqual(panesMessage["t"] as? String, "panes")
            XCTAssertEqual(panesMessage["active"] as? String, target)
            let frame = try await readJSON(connected.socket)
            XCTAssertEqual(frame["t"] as? String, "screen")
            XCTAssertEqual(frame["pane"] as? String, target)
            XCTAssertEqual((frame["base"] as? NSNumber)?.intValue, 0)
            XCTAssertEqual((frame["seq"] as? NSNumber)?.intValue, nextSeq)
            try await connected.socket.sendText("{\"t\":\"ack\",\"seq\":\(nextSeq)}")
            nextSeq += 1
        }

        // The fifth select is rate limited; the phone snaps back to the active pane and needs a repaint.
        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"2\"}")
        let limitedNotice = try await readJSON(connected.socket)
        XCTAssertEqual(limitedNotice["t"] as? String, "notice")
        XCTAssertEqual(limitedNotice["text"] as? String, "Switching panes too fast.")
        XCTAssertEqual(session.selectedPaneID, "1")
        let rejectedPanes = try await readJSON(connected.socket)
        XCTAssertEqual(rejectedPanes["t"] as? String, "panes")
        XCTAssertEqual(rejectedPanes["active"] as? String, "1")
        let rejectedFrame = try await readJSON(connected.socket)
        XCTAssertEqual(rejectedFrame["t"] as? String, "screen")
        XCTAssertEqual(rejectedFrame["pane"] as? String, "1")
        XCTAssertEqual((rejectedFrame["base"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((rejectedFrame["seq"] as? NSNumber)?.intValue, nextSeq)
        XCTAssertNil(rejectedFrame["changed"], "a rejected select repaints a full frame")

        // An unknown-pane select also repaints the still-selected pane.
        try await connected.socket.sendText("{\"t\":\"ack\",\"seq\":\(nextSeq)}")
        nextSeq += 1
        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"99\"}")
        let unknownPanes = try await readJSON(connected.socket)
        XCTAssertEqual(unknownPanes["t"] as? String, "panes")
        XCTAssertEqual(unknownPanes["active"] as? String, "1")
        let unknownFrame = try await readJSON(connected.socket)
        XCTAssertEqual(unknownFrame["t"] as? String, "screen")
        XCTAssertEqual(unknownFrame["pane"] as? String, "1")
        XCTAssertEqual((unknownFrame["base"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((unknownFrame["seq"] as? NSNumber)?.intValue, nextSeq)
    }

    func testScrollbackSnapshotMetadataUpdatesPanesWithoutScreenFrame() async throws {
        try requireLoopbackBind()
        let (session, _, socket, _, _) = try await connectLive()
        defer { session.stop() }

        session.updateScreen(try makeSnapshot(title: "pane"), appearance: .standard)
        let firstScreen = try await readScreen(socket)
        XCTAssertEqual(firstScreen["t"] as? String, "screen")
        XCTAssertEqual((firstScreen["seq"] as? NSNumber)?.intValue, 1)
        try await socket.sendText("{\"t\":\"ack\",\"seq\":1}")

        session.updateScreen(try makeSnapshot(title: "pane", offset: 3), appearance: .standard)
        let notice = try await readJSON(socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "The Mac is showing scrollback. The phone view is paused.")

        session.updateScreen(try makeSnapshot(title: "pane", offset: 3, agent: true), appearance: .standard)
        let panes = try await readJSON(socket)
        XCTAssertEqual(panes["t"] as? String, "panes")
        let items = try XCTUnwrap(panes["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?["id"] as? String, "1")
        XCTAssertEqual(items.first?["agent"] as? Bool, true)

        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "a scrollback metadata update sends no screen frame")
    }

    // MARK: Reconnect (resume)

    func testCloseBeforeAllowStillEndsSession() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let (session, qrURL, port) = try await startWaitingSession(tunnel: tunnel)
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }
        connected.socket.disconnect()
        await waitForState(session) { $0 == .ended(.closed) }
        XCTAssertEqual(session.state, .ended(.closed))
    }

    func testCloseWhileLiveReconnectsAndResumeRestoresSelectedPane() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let tunnel = FakeTunnel()
        let panes = [
            RemoteSharedPane(id: "1", input: { _, _ in .sent }, history: { nil }),
            RemoteSharedPane(id: "2", input: { _, _ in .sent }, history: { nil })
        ]
        let (session, qrURL, port) = try await startWaitingMultiSession(tunnel: tunnel, panes: panes,
                                                                       now: { clock.now })
        defer { session.stop() }
        let paired = try await pairPhone(port: port, token: try XCTUnwrap(qrURL.fragment))
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }
        session.updateScreen(try makeSnapshot(title: "one"), appearance: .standard, pane: "1")
        session.updateScreen(try makeTwoRowSnapshot(title: "two", firstRowText: "A"), appearance: .standard, pane: "2")
        session.allow()
        await waitForState(session) { $0 == .live }

        let resumeMessage = try await readJSON(connected.socket)
        XCTAssertEqual(resumeMessage["t"] as? String, "resume")
        let resumeToken = try XCTUnwrap(resumeMessage["token"] as? String)
        let initialPanes = try await readJSON(connected.socket)
        XCTAssertEqual(initialPanes["t"] as? String, "panes")
        let initialFrame = try await readJSON(connected.socket)
        XCTAssertEqual(initialFrame["t"] as? String, "screen")
        XCTAssertEqual(initialFrame["pane"] as? String, "1")
        XCTAssertEqual((initialFrame["seq"] as? NSNumber)?.intValue, 1)
        try await connected.socket.sendText("{\"t\":\"ack\",\"seq\":1}")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let firstPong = try await readJSON(connected.socket)
        XCTAssertEqual(firstPong["t"] as? String, "pong")

        try await connected.socket.sendText("{\"t\":\"select\",\"pane\":\"2\"}")
        let selectedPanes = try await readJSON(connected.socket)
        XCTAssertEqual(selectedPanes["t"] as? String, "panes")
        XCTAssertEqual(selectedPanes["active"] as? String, "2")
        let pane2Frame = try await readJSON(connected.socket)
        XCTAssertEqual(pane2Frame["t"] as? String, "screen")
        XCTAssertEqual(pane2Frame["pane"] as? String, "2")
        XCTAssertEqual((pane2Frame["base"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((pane2Frame["seq"] as? NSNumber)?.intValue, 2)
        try await connected.socket.sendText("{\"t\":\"ack\",\"seq\":2}")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let secondPong = try await readJSON(connected.socket)
        XCTAssertEqual(secondPong["t"] as? String, "pong")

        session.updateScreen(try makeTwoRowSnapshot(title: "two", firstRowText: "B"), appearance: .standard, pane: "2")
        let delta = try await readJSON(connected.socket)
        XCTAssertEqual(delta["t"] as? String, "screen")
        XCTAssertEqual((delta["base"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((delta["seq"] as? NSNumber)?.intValue, 3)
        try await connected.socket.sendText("{\"t\":\"ack\",\"seq\":3}")
        try await connected.socket.sendText("{\"t\":\"ping\"}")
        let thirdPong = try await readJSON(connected.socket)
        XCTAssertEqual(thirdPong["t"] as? String, "pong")

        connected.socket.disconnect()
        await waitForReconnecting(session)
        guard case .reconnecting = session.state else { return XCTFail("expected reconnecting") }
        XCTAssertEqual(session.selectedPaneID, "2")

        // Per-pane screens keep updating in memory while the share waits for the phone.
        session.updateScreen(try makeTwoRowSnapshot(title: "fresh", firstRowText: "C"), appearance: .standard, pane: "2")

        let (reconnected, upgrade) = try await openRawWebSocket(
            port: port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: paired.cookie))
        XCTAssertEqual(upgrade.status, 101)
        try await reconnected.sendText("{\"t\":\"hello\",\"v\":2,\"resume\":\"\(resumeToken)\"}")
        await waitForState(session) { $0 == .live }
        XCTAssertEqual(session.selectedPaneID, "2")
        let resumed = try await readJSON(reconnected)
        XCTAssertEqual(resumed["t"] as? String, "resumed")
        let panesAfter = try await readJSON(reconnected)
        XCTAssertEqual(panesAfter["t"] as? String, "panes")
        XCTAssertEqual(panesAfter["active"] as? String, "2")
        let paneItems = try XCTUnwrap(panesAfter["items"] as? [[String: Any]])
        XCTAssertEqual(paneItems.compactMap { $0["id"] as? String }, ["1", "2"])
        let full = try await readJSON(reconnected)
        XCTAssertEqual(full["t"] as? String, "screen")
        XCTAssertEqual(full["pane"] as? String, "2")
        XCTAssertEqual((full["base"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual(full["title"] as? String, "fresh")
        XCTAssertNil(full["changed"], "a resumed screen is a full frame")
        XCTAssertEqual((full["cells"] as? [[Any]])?.count, 2)
        // The resume token is sent once per share, not again on reconnect.
        try await reconnected.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(reconnected)
        XCTAssertEqual(pong["t"] as? String, "pong")
    }

    func testResumeHelloRejectsWrongTokenTicketReplayAndBothFields() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let live = try await connectLiveDetailed(now: { clock.now })
        defer { live.session.stop() }
        live.socket.disconnect()
        await waitForReconnecting(live.session)
        let deadline = clock.now.addingTimeInterval(RemotePairing.sessionLifetime)
        XCTAssertEqual(live.session.state, .reconnecting(deadline: deadline))

        let wrong = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        XCTAssertEqual(wrong.response.status, 101)
        try await wrong.socket.sendText("{\"t\":\"hello\",\"v\":2,\"resume\":\"\(String(repeating: "a", count: 43))\"}")
        let wrongClose = try await readClose(wrong.socket)
        XCTAssertEqual(wrongClose.code, 1008)
        XCTAssertEqual(wrongClose.reason, "hello required")
        wrong.socket.disconnect()
        XCTAssertEqual(live.session.state, .reconnecting(deadline: deadline))

        let replay = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        XCTAssertEqual(replay.response.status, 101)
        try await replay.socket.sendText("{\"t\":\"hello\",\"v\":2,\"ticket\":\"\(live.ticket)\"}")
        let replayClose = try await readClose(replay.socket)
        XCTAssertEqual(replayClose.code, 1008)
        replay.socket.disconnect()
        XCTAssertEqual(live.session.state, .reconnecting(deadline: deadline))

        let both = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        XCTAssertEqual(both.response.status, 101)
        try await both.socket.sendText(
            "{\"t\":\"hello\",\"v\":2,\"ticket\":\"\(live.ticket)\",\"resume\":\"\(live.resumeToken)\"}")
        let bothClose = try await readClose(both.socket)
        XCTAssertEqual(bothClose.code, 1008)
        both.socket.disconnect()
        XCTAssertEqual(live.session.state, .reconnecting(deadline: deadline))

        let neither = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        XCTAssertEqual(neither.response.status, 101)
        try await neither.socket.sendText("{\"t\":\"hello\",\"v\":2}")
        let neitherClose = try await readClose(neither.socket)
        XCTAssertEqual(neitherClose.code, 1008)
        neither.socket.disconnect()
        XCTAssertEqual(live.session.state, .reconnecting(deadline: deadline))

        let valid = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        XCTAssertEqual(valid.response.status, 101)
        try await valid.socket.sendText("{\"t\":\"hello\",\"v\":2,\"resume\":\"\(live.resumeToken)\"}")
        await waitForState(live.session) { $0 == .live }
        let resumed = try await readJSON(valid.socket)
        XCTAssertEqual(resumed["t"] as? String, "resumed")
        let panes = try await readJSON(valid.socket)
        XCTAssertEqual(panes["t"] as? String, "panes")
    }

    func testSleepingPhoneMayReturnUntilTheShareEnds() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let live = try await connectLiveDetailed(now: { clock.now })
        defer { live.session.stop() }
        live.socket.disconnect()
        await waitForReconnecting(live.session)
        let deadline = clock.now.addingTimeInterval(RemotePairing.sessionLifetime)
        XCTAssertEqual(live.session.state, .reconnecting(deadline: deadline))

        // Past the 60 s ticket TTL, a hello'd share must not expire for ticket TTL.
        clock.advance(61)
        live.session.checkExpiry()
        XCTAssertEqual(live.session.state, .reconnecting(deadline: deadline))

        clock.advance(RemotePairing.sessionLifetime - 62)
        live.session.checkExpiry()
        XCTAssertEqual(live.session.state, .reconnecting(deadline: deadline))

        clock.advance(1)
        live.session.checkExpiry()
        XCTAssertEqual(live.session.state, .ended(.expired))
    }

    func testExtendingAtExpiryCannotReviveShareBeforeTimerFires() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let live = try await connectLiveDetailed(now: { clock.now })
        defer { live.session.stop() }
        clock.advance(RemotePairing.sessionLifetime)
        live.session.keepsConnected = true
        XCTAssertEqual(live.session.state, .ended(.expired))
    }

    func testShareLimitEndsAReconnectingShare() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let live = try await connectLiveDetailed(now: { clock.now })
        defer { live.session.stop() }
        live.socket.disconnect()
        await waitForReconnecting(live.session)
        clock.advance(RemotePairing.sessionLifetime + 1)
        live.session.checkExpiry()
        XCTAssertEqual(live.session.state, .ended(.expired))
    }

    func testReconnectGraceClearsAckStateSoGiveUpCannotFire() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let live = try await connectLiveDetailed(now: { clock.now })
        defer { live.session.stop() }
        live.session.updateScreen(try makeSnapshot(title: "waiting"), appearance: .standard)
        let screen = try await readScreen(live.socket)
        XCTAssertEqual(screen["t"] as? String, "screen")
        live.socket.disconnect()
        await waitForReconnecting(live.session)
        let deadline = clock.now.addingTimeInterval(RemotePairing.sessionLifetime)
        clock.advance(70)
        live.session.checkExpiry()
        XCTAssertEqual(live.session.state, .reconnecting(deadline: deadline))
    }

    func testStopDuringGraceRevokesResume() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let live = try await connectLiveDetailed(now: { clock.now })
        live.socket.disconnect()
        await waitForReconnecting(live.session)
        live.session.stop()
        XCTAssertEqual(live.session.state, .ended(.stopped))
        XCTAssertEqual(live.tunnel.stops, 1)
        do {
            let (socket, response) = try await openRawWebSocket(
                port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
            XCTAssertNotEqual(response.status, 101)
            socket.disconnect()
        } catch {
            // The listener may already be gone; either way resume cannot succeed.
        }
    }

    func testLivenessTimeoutMovesLiveSessionToReconnecting() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let live = try await connectLiveDetailed(now: { clock.now })
        let end = clock.now.addingTimeInterval(RemotePairing.sessionLifetime)
        defer { live.session.stop() }
        clock.advance(44)
        live.session.checkExpiry()
        XCTAssertEqual(live.session.state, .live)
        clock.advance(1)
        live.session.checkExpiry()
        XCTAssertEqual(live.session.state, .reconnecting(deadline: end))
        let close = try await readClose(live.socket)
        XCTAssertEqual(close.code, 1001)
        XCTAssertEqual(close.reason, "timeout")
    }

    func testOwnerPingKeepsLiveSocketAlive() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let live = try await connectLiveDetailed(now: { clock.now })
        let end = clock.now.addingTimeInterval(RemotePairing.sessionLifetime)
        defer { live.session.stop() }
        clock.advance(44)
        try await live.socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(live.socket)
        XCTAssertEqual(pong["t"] as? String, "pong")
        clock.advance(44)
        live.session.checkExpiry()
        XCTAssertEqual(live.session.state, .live)
        clock.advance(1)
        live.session.checkExpiry()
        XCTAssertEqual(live.session.state, .reconnecting(deadline: end))
    }

    func testCandidateSupersedesOwnerAndSecondCandidateConflicts() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let live = try await connectLiveDetailed(now: { clock.now })
        defer { live.session.stop() }
        let (candidate, upgrade) = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        XCTAssertEqual(upgrade.status, 101, "one candidate upgrade is allowed while live")

        let conflict = try await sendRawHTTP(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        XCTAssertEqual(conflict.status, 409, "a second concurrent candidate is rejected")

        try await candidate.sendText("{\"t\":\"hello\",\"v\":2,\"resume\":\"\(live.resumeToken)\"}")
        let resumed = try await readJSON(candidate)
        XCTAssertEqual(resumed["t"] as? String, "resumed")
        let panes = try await readJSON(candidate)
        XCTAssertEqual(panes["t"] as? String, "panes")
        let oldClose = try await readClose(live.socket)
        XCTAssertEqual(oldClose.code, 1000)
        XCTAssertEqual(oldClose.reason, "replaced")
        XCTAssertEqual(live.session.state, .live)

        // The replaced socket's close event must be ignored.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(live.session.state, .live)
        try await candidate.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(candidate)
        XCTAssertEqual(pong["t"] as? String, "pong")
    }

    func testResumeWhileSelectedPanePausedSendsScrollbackNotice() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let live = try await connectLiveDetailed(now: { clock.now })
        defer { live.session.stop() }
        live.session.updateScreen(try makeSnapshot(title: "history"), appearance: .standard)
        let firstScreen = try await readScreen(live.socket)
        XCTAssertEqual(firstScreen["t"] as? String, "screen")
        live.session.updateScreen(try makeSnapshot(title: "history", offset: 3), appearance: .standard)
        let notice = try await readJSON(live.socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "The Mac is showing scrollback. The phone view is paused.")

        live.socket.disconnect()
        await waitForReconnecting(live.session)
        live.session.updateScreen(try makeSnapshot(title: "history2", offset: 2), appearance: .standard)

        let (socket, upgrade) = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        XCTAssertEqual(upgrade.status, 101)
        try await socket.sendText("{\"t\":\"hello\",\"v\":2,\"resume\":\"\(live.resumeToken)\"}")
        let resumed = try await readJSON(socket)
        XCTAssertEqual(resumed["t"] as? String, "resumed")
        let panes = try await readJSON(socket)
        XCTAssertEqual(panes["t"] as? String, "panes")
        let items = try XCTUnwrap(panes["items"] as? [[String: Any]])
        XCTAssertEqual(items.first?["title"] as? String, "history2")
        let resumedNotice = try await readJSON(socket)
        XCTAssertEqual(resumedNotice["t"] as? String, "notice")
        XCTAssertEqual(resumedNotice["text"] as? String, "The Mac is showing scrollback. The phone view is paused.")
    }

    func testEncryptionIsRequiredOnEverySocket() async throws {
        try requireLoopbackBind()
        let live = try await connectLiveDetailed()
        defer { live.session.stop() }

        // Plaintext, even a correct resume hello, never reaches the protocol.
        let plain = RawSocket.clientFrame(opcode: 1, payload: Data("{\"t\":\"hello\",\"v\":2,\"resume\":\"\(live.resumeToken)\"}".utf8))
        let candidate = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        try await candidate.socket.sendFrame(plain)
        let rejected = try await readClose(candidate.socket)
        XCTAssertEqual(rejected.code, 1002)
        XCTAssertEqual(live.session.state, .live, "a bad second socket must not disturb the phone")

        // Damage on the live socket costs a reconnect, not the share.
        try await live.socket.sendFrame(RawSocket.clientFrame(opcode: 2, payload: Data(repeating: 7, count: 40)))
        await waitForReconnecting(live.session)
        let back = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        try await back.socket.sendText("{\"t\":\"hello\",\"v\":2,\"resume\":\"\(live.resumeToken)\"}")
        let resumed = try await readJSON(back.socket)
        XCTAssertEqual(resumed["t"] as? String, "resumed")
        XCTAssertEqual(live.session.state, .live)
    }

    func testKeepSharingExtendsTheLimitAndTellsThePhone() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let start = clock.now
        let live = try await connectLiveDetailed(now: { clock.now })
        defer { live.session.stop() }
        clock.advance(600)
        // The fake clock jumped, so show the phone is still there before the limit is checked.
        try await live.socket.sendText("{\"t\":\"ping\"}")
        let alive = try await readJSON(live.socket)
        XCTAssertEqual(alive["t"] as? String, "pong")
        live.session.keepsConnected = true
        let extended = try await readJSON(live.socket)
        XCTAssertEqual(extended["t"] as? String, "resume")
        XCTAssertEqual(extended["token"] as? String, live.resumeToken)
        XCTAssertEqual((extended["grace"] as? NSNumber)?.intValue, 72 * 3600 - 600)

        live.socket.disconnect()
        await waitForReconnecting(live.session)
        XCTAssertEqual(live.session.state, .reconnecting(deadline: start.addingTimeInterval(72 * 3600)))
        live.session.keepsConnected = false
        XCTAssertEqual(live.session.state, .reconnecting(deadline: start.addingTimeInterval(2 * 3600)))

        // The phone missed that change, so it hears the new limit when it returns.
        let back = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        try await back.socket.sendText("{\"t\":\"hello\",\"v\":2,\"resume\":\"\(live.resumeToken)\"}")
        let resumed = try await readJSON(back.socket)
        XCTAssertEqual(resumed["t"] as? String, "resumed")
        let shortened = try await readJSON(back.socket)
        XCTAssertEqual(shortened["t"] as? String, "resume")
        XCTAssertEqual((shortened["grace"] as? NSNumber)?.intValue, 2 * 3600 - 600)

        // Skip the panes and screen that follow a resume.
        func next(_ type: String) async throws -> [String: Any] {
            while true {
                let message = try await readJSON(back.socket)
                if message["t"] as? String == type { return message }
            }
        }
        live.session.keepsConnected = true
        _ = try await next("resume")
        clock.advance(2 * 3600)
        try await back.socket.sendText("{\"t\":\"ping\"}")
        _ = try await next("pong")
        live.session.keepsConnected = false
        XCTAssertEqual(live.session.state, .ended(.expired), "two hours have already passed")
        _ = try await next("end")
    }

    func testViewOnlyBlocksInputOnTheMacAndSurvivesAReconnect() async throws {
        try requireLoopbackBind()
        let log = InputLog()
        let live = try await connectLiveDetailed(input: { text, _ in log.values.append(text); return .sent })
        defer { live.session.stop() }
        live.session.viewOnly = true
        let locked = try await readJSON(live.socket)
        XCTAssertEqual(locked["t"] as? String, "access")
        XCTAssertEqual(locked["input"] as? Bool, false)
        for type in ["input", "paste"] {
            try await live.socket.sendText("{\"t\":\"\(type)\",\"data\":\"rm\"}")
            let notice = try await readJSON(live.socket)
            XCTAssertEqual(notice["text"] as? String, "Your Mac is locked. Input was not sent.")
        }

        live.socket.disconnect()
        await waitForReconnecting(live.session)
        let back = try await openRawWebSocket(
            port: live.port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: live.cookie))
        try await back.socket.sendText("{\"t\":\"hello\",\"v\":2,\"resume\":\"\(live.resumeToken)\"}")
        let resumed = try await readJSON(back.socket)
        XCTAssertEqual(resumed["t"] as? String, "resumed")
        let still = try await readJSON(back.socket)
        XCTAssertEqual(still["input"] as? Bool, false)
        let panes = try await readJSON(back.socket)
        XCTAssertEqual(panes["t"] as? String, "panes")
        XCTAssertTrue(log.values.isEmpty)

        live.session.viewOnly = false
        let unlocked = try await readJSON(back.socket)
        XCTAssertEqual(unlocked["input"] as? Bool, true)
        try await back.socket.sendText("{\"t\":\"input\",\"data\":\"ls\"}")
        try await back.socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(back.socket)
        XCTAssertEqual(pong["t"] as? String, "pong")
        XCTAssertEqual(log.values, ["ls"])
    }

    /// Lock, display sleep and unlock drive two real shares: one that was asked to stay, one not.
    func testLockKeepsOnlyTheShareAskedToStayAndMakesItViewOnly() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminals = try (0..<2).map { _ in try TerminalView(headless: true, forceSoftware: true) }
        let tunnels = [FakeTunnel(), FakeTunnel()]
        var supply = tunnels
        let assets = bundledAssets
        var keepAlives = 0, ends = 0, macIsLocked = false
        let controller = RemoteControlController(
            candidates: { terminals }, makeTunnel: { supply.removeFirst() }, assets: { assets[$0] },
            makeReadiness: { ImmediateReadiness() }, beginAwake: { NSObject() },
            beginKeepAlive: { keepAlives += 1; return NSObject() },
            endAwake: { _ in ends += 1 }, isScreenLocked: { macIsLocked })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(condition())
        }
        controller.start(for: terminals[0], anchor: nil)
        controller.startAnother(for: terminals[1], anchor: nil)
        var phones: [RawSocket] = []
        defer { phones.forEach { $0.disconnect() } }
        for (index, share) in controller.shares.enumerated() {
            var fragment: String?
            try await waitUntil {
                if case .waitingForScan(let url)? = share.state { fragment = url.fragment }
                return fragment != nil
            }
            let port = try XCTUnwrap(tunnels[index].port)
            let paired = try await pairPhone(port: port, token: try XCTUnwrap(fragment))
            phones.append(try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket).socket)
            share.session?.allow()
            XCTAssertEqual(share.state, .live)
        }
        let kept = controller.shares[0], ordinary = controller.shares[1]
        try await waitUntil { kept.state == .live && ordinary.state == .live }
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RemoteControlPanel }.first { $0.isVisible && $0.phoneNumber == 1 })
        func buttons(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons) }
        let keep = try XCTUnwrap(panel.contentView.map(buttons)?.first { $0.title == "Keep sharing for up to 72 hours" })
        XCTAssertEqual(keep.state, .off, "sharing past a lock is always a choice")
        XCTAssertFalse(keep.isHiddenOrHasHiddenAncestor)
        keep.performClick(nil)
        XCTAssertEqual(kept.session?.keepsConnected, true)
        XCTAssertEqual(keepAlives, 1)

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertFalse(ordinary.isActive, "an ordinary share still ends")
        XCTAssertTrue(kept.isActive)
        XCTAssertEqual(kept.session?.viewOnly, true)
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertEqual(kept.session?.viewOnly, false, "the display woke before the Mac locked")

        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        macIsLocked = true
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertEqual(kept.session?.viewOnly, true, "a wake alone must not allow typing on a locked Mac")
        controller.screenLockChanged(false)
        XCTAssertEqual(kept.session?.viewOnly, false)
        controller.screenLockChanged(true)
        XCTAssertTrue(kept.isActive)
        XCTAssertEqual(kept.session?.viewOnly, true)

        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(controller.isActive, "system sleep ends every share")
        XCTAssertGreaterThanOrEqual(ends, 1)
    }
}

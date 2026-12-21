import XCTest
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
        let frame = Self.clientFrame(opcode: 1, payload: Data(text.utf8))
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
        return (opcode, Data(payload))
    }

    private static func clientFrame(opcode: UInt8, payload: Data, mask: [UInt8] = [0x12, 0x34, 0x56, 0x78]) -> Data {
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
    private var exited: ((Int32) -> Void)?
    let url: URL

    init(url: URL = URL(string: "https://test-tunnel.trycloudflare.com")!) {
        self.url = url
    }

    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (Int32) -> Void) {
        starts += 1
        self.port = port
        self.exited = exited
        ready(.success(url))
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
        exited?(status)
    }
}

private final class ImmediateReadiness: RemoteTunnelReadiness {
    func waitUntilReachable(host: String, timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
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

    var isWaiting: Bool { completion != nil }

    func waitUntilReachable(host: String, timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        self.host = host
        self.timeout = timeout
        self.completion = completion
        onWait?()
    }

    func complete(_ reachable: Bool) {
        let callback = completion
        completion = nil
        callback?(reachable)
    }

    func cancel() {
        cancels += 1
        completion = nil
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

private func makeSnapshot(title: String, offset: Int = 0) throws -> Snapshot {
    let json = """
    {
      "changed": true,
      "revision": 1,
      "cols": 4,
      "rows": 1,
      "title": "\(title)",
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

    private func pairPhone(port: UInt16, token: String) async throws -> (cookie: String, ticket: String, code: String) {
        let pairHeaders = [("Content-Type", "application/json"), ("Origin", tunnelOrigin)]
        let paired = try await sendRawHTTP(port: port, raw: httpRequest("POST", "/pair", host: tunnelHost,
                                                                          headers: pairHeaders, body: "{\"token\":\"\(token)\"}"))
        XCTAssertEqual(paired.status, 200)
        let cookieHeader = try XCTUnwrap(paired.headers["set-cookie"])
        let cookie = try XCTUnwrap(cookieHeader.components(separatedBy: ";").first?
            .split(separator: "=", maxSplits: 1).last.map(String.init))
        let pairBody = try XCTUnwrap(JSONSerialization.jsonObject(with: paired.body) as? [String: Any])
        return (cookie: cookie, ticket: try XCTUnwrap(pairBody["ticket"] as? String),
                code: try XCTUnwrap(pairBody["code"] as? String))
    }

    private func connectPhone(port: UInt16, cookie: String, ticket: String) async throws -> (socket: RawSocket, code: String) {
        let (socket, upgrade) = try await openRawWebSocket(port: port, raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: cookie))
        XCTAssertEqual(upgrade.status, 101)
        try await socket.sendText("{\"t\":\"hello\",\"ticket\":\"\(ticket)\"}")
        let pending = try await readJSON(socket)
        XCTAssertEqual(pending["t"] as? String, "pending")
        return (socket: socket, code: try XCTUnwrap(pending["code"] as? String))
    }

    private func connectLive(now: @escaping () -> Date = Date.init,
                             input: @escaping (String, Bool) -> RemoteInputResult = { _, _ in .sent },
                             history: @escaping () -> String? = { nil }) async throws
        -> (session: RemoteShareSession, tunnel: FakeTunnel, socket: RawSocket, port: UInt16, code: String) {
        let tunnel = FakeTunnel()
        let (session, qrURL, port) = try await startWaitingSession(tunnel: tunnel, now: now, input: input, history: history)
        let token = try XCTUnwrap(qrURL.fragment)
        let paired = try await pairPhone(port: port, token: token)
        let connected = try await connectPhone(port: port, cookie: paired.cookie, ticket: paired.ticket)
        await waitForState(session) { $0 == .awaitingApproval(code: connected.code) }
        session.allow()
        await waitForState(session) { $0 == .live }
        return (session: session, tunnel: tunnel, socket: connected.socket, port: port, code: connected.code)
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
        let token = try XCTUnwrap(qrURL.fragment)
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

        try await socket.sendText("{\"t\":\"hello\",\"ticket\":\"\(ticket)\"}")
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
        let firstFrame = try await readJSON(socket)
        XCTAssertEqual(firstFrame["t"] as? String, "screen")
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
        let first = try await readJSON(socket)
        XCTAssertEqual(first["t"] as? String, "screen")
        XCTAssertEqual((first["seq"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((first["base"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((first["cells"] as? [[Any]])?.count, 2)

        try await socket.sendText("{\"t\":\"ack\",\"seq\":1}")
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong")

        session.updateScreen(try makeTwoRowSnapshot(title: "two", firstRowText: "B"), appearance: .standard)
        let delta = try await readJSON(socket)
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
        let full = try await readJSON(socket)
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
        let first = try await readJSON(socket)
        XCTAssertEqual(first["t"] as? String, "screen")
        try await socket.sendText("{\"t\":\"ack\",\"seq\":1}")

        session.updateScreen(snapshot, appearance: .standard)
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong", "an unchanged screen sends no frame")

        session.updateScreen(try makeTwoRowSnapshot(title: "steady", firstRowText: "B"), appearance: .standard)
        let next = try await readJSON(socket)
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
        let first = try await readJSON(socket)
        XCTAssertEqual(first["t"] as? String, "screen")
        XCTAssertEqual(first["title"] as? String, "live")
        try await socket.sendText("{\"t\":\"ack\",\"seq\":1}")
        try await socket.sendText("{\"t\":\"ping\"}")
        let pong = try await readJSON(socket)
        XCTAssertEqual(pong["t"] as? String, "pong")

        session.updateScreen(try makeSnapshot(title: "history", offset: 3), appearance: .standard)
        let notice = try await readJSON(socket)
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "The Mac is showing scrollback. The phone view is paused.")

        session.updateScreen(try makeSnapshot(title: "history2", offset: 1), appearance: .standard)
        try await socket.sendText("{\"t\":\"ping\"}")
        let secondPong = try await readJSON(socket)
        XCTAssertEqual(secondPong["t"] as? String, "pong", "no second notice and no screen while paused")

        session.updateScreen(try makeSnapshot(title: "back"), appearance: .standard)
        let resumed = try await readJSON(socket)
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
        inputClock.advance(RemotePairing.sessionIdleLimit + 1)
        try await inputSocket.sendText("{\"t\":\"input\",\"data\":\"x\"}")
        await waitForState(inputSession) { $0 == .ended(.expired) }
        XCTAssertEqual(inputSession.state, .ended(.expired))
        XCTAssertTrue(log.values.isEmpty)

        let screenClock = TestClock()
        let (screenSession, _, _, _, _) = try await connectLive(now: { screenClock.now })
        defer { screenSession.stop() }
        screenClock.advance(RemotePairing.sessionIdleLimit + 1)
        screenSession.updateScreen(try makeSnapshot(title: "late"), appearance: .standard)
        XCTAssertEqual(screenSession.state, .ended(.expired))
    }

    func testMissingAckResendsFullFrameAndAckResumesDeltas() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let (session, _, socket, _, _) = try await connectLive(now: { clock.now })
        defer { session.stop() }
        session.updateScreen(try makeTwoRowSnapshot(title: "first", firstRowText: "A"), appearance: .standard)
        let first = try await readJSON(socket)
        XCTAssertEqual(first["t"] as? String, "screen")
        XCTAssertEqual((first["seq"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((first["base"] as? NSNumber)?.intValue, 0)

        clock.advance(16)
        session.checkExpiry()
        XCTAssertEqual(session.state, .live)
        let resent = try await readJSON(socket)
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
        let delta = try await readJSON(socket)
        XCTAssertEqual(delta["t"] as? String, "screen")
        XCTAssertEqual((delta["seq"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual((delta["base"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((delta["changed"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue }, [0])
        XCTAssertEqual(session.state, .live)
    }

    func testNoAckForSixtySecondsEndsSessionWithError() async throws {
        try requireLoopbackBind()
        let clock = TestClock()
        let (session, _, socket, _, _) = try await connectLive(now: { clock.now })
        defer { session.stop() }
        session.updateScreen(try makeSnapshot(title: "waiting"), appearance: .standard)
        let screen = try await readJSON(socket)
        XCTAssertEqual(screen["t"] as? String, "screen")
        clock.advance(16)
        session.checkExpiry()
        XCTAssertEqual(session.state, .live)
        let resent = try await readJSON(socket)
        XCTAssertEqual((resent["seq"] as? NSNumber)?.intValue, 2)
        clock.advance(45)
        session.checkExpiry()
        XCTAssertEqual(session.state, .ended(.error))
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

    func testReadinessGateKeepsStartingTunnelAndServesReady() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let readiness = HoldingReadiness()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, readiness: readiness)
        defer { session.stop() }
        session.start()
        await waitForReadiness(readiness)
        XCTAssertEqual(session.state, .startingTunnel)
        XCTAssertEqual(readiness.host, tunnelHost)
        XCTAssertEqual(readiness.timeout, 90)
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

    func testReadinessFailureFailsSession() async throws {
        try requireLoopbackBind()
        let tunnel = FakeTunnel()
        let readiness = HoldingReadiness()
        let assets = bundledAssets
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] }, input: { _, _ in .sent },
                                         history: { nil }, readiness: readiness)
        defer { session.stop() }
        session.start()
        await waitForReadiness(readiness)
        XCTAssertEqual(session.state, .startingTunnel)
        readiness.complete(false)
        let message = "Cloudflare did not publish the tunnel address in time. Try again."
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
        clock.advance(240)
        XCTAssertEqual(session.state, .startingTunnel)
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
}

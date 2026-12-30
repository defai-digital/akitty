import AppKit
import Darwin
import XCTest
@testable import AkittyKit

// Regression: resync requests are rate-limited over a one-second window rather
// than capped over the whole connection lifetime. Self-contained loopback harness.

private enum ReproSocketError: Error {
    case socket(Int32)
    case connect(Int32)
    case write(Int32)
    case read(Int32)
    case eof
    case badResponse
}

private final class ReproSocket: @unchecked Sendable {
    private var fd: Int32
    private let queue = DispatchQueue(label: "akitty.qa.repro.socket")
    private var inbox: [UInt8] = []
    private var channel: RemoteSecureChannel?

    init(port: UInt16) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ReproSocketError.socket(errno) }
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
            throw ReproSocketError.connect(code)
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
            guard sent > 0 else { throw ReproSocketError.write(errno) }
            offset += sent
        }
    }

    func readChunkSync() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = bytes.withUnsafeMutableBytes { buffer in
            Darwin.recv(fd, buffer.baseAddress, buffer.count, 0)
        }
        if count < 0 { throw ReproSocketError.read(errno) }
        if count == 0 { throw ReproSocketError.eof }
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
            guard value <= UInt64(Int.max) else { throw ReproSocketError.badResponse }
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

private struct ReproHTTPResponse {
    let status: Int
    let headers: [String: String]
    let body: Data

    init(_ data: Data) throws {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else { throw ReproSocketError.badResponse }
        let head = String(decoding: data[..<separator.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { throw ReproSocketError.badResponse }
        let parts = first.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let status = Int(parts[1]) else { throw ReproSocketError.badResponse }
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

private final class ReproTunnel: RemoteTunnel {
    var port: UInt16?
    let url = URL(string: "https://test-tunnel.trycloudflare.com")!

    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (RemoteTunnelError) -> Void) {
        self.port = port
        ready(.success(url))
    }

    func stop() {}
    func stopForTermination() {}
}

private final class ReproReadiness: RemoteTunnelReadiness {
    func waitUntilReachable(host: String, timeout: TimeInterval, progress: @escaping (RemoteTunnelWait) -> Void, completion: @escaping (Bool) -> Void) {
        completion(true)
    }

    func cancel() {}
}

private final class ReproClock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_700_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

private final class ReproFlag: @unchecked Sendable {
    var value = false
}

@MainActor
final class RemoteResyncLifetimeReproTests: XCTestCase {
    private let tunnelHost = "test-tunnel.trycloudflare.com"
    private var tunnelOrigin: String { "https://\(tunnelHost)" }
    private let indexHTML = Data("<!doctype html><title>remote</title>".utf8)
    private let remoteJS = Data("console.log('remote');".utf8)

    private func requireLoopbackBind() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("Loopback socket unavailable.") }
        Darwin.close(fd)
    }

    private func waitForState(_ session: RemoteShareSession, timeout: TimeInterval = 5,
                              _ predicate: @escaping (RemoteShareSession.State) -> Bool) async {
        if predicate(session.state) { return }
        let expected = expectation(description: "session state")
        let flag = ReproFlag()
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

    private func sendRawHTTP(port: UInt16, raw: String) async throws -> ReproHTTPResponse {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ReproHTTPResponse, Error>) in
            DispatchQueue.global().async {
                do {
                    let socket = try ReproSocket(port: port)
                    try socket.writeSync(Data(raw.utf8))
                    var response = Data()
                    while true {
                        do {
                            response.append(try socket.readChunkSync())
                        } catch ReproSocketError.eof {
                            break
                        }
                    }
                    continuation.resume(returning: try ReproHTTPResponse(response))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func openRawWebSocket(port: UInt16, raw: String) async throws -> (socket: ReproSocket, response: ReproHTTPResponse) {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(ReproSocket, ReproHTTPResponse), Error>) in
            DispatchQueue.global().async {
                do {
                    let socket = try ReproSocket(port: port)
                    try socket.writeSync(Data(raw.utf8))
                    var header = Data()
                    let separator = Data("\r\n\r\n".utf8)
                    while header.range(of: separator) == nil {
                        header.append(try socket.readChunkSync())
                    }
                    let response = try ReproHTTPResponse(header)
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

    private func readJSON(_ socket: ReproSocket) async throws -> [String: Any] {
        let frame = try await socket.readFrame()
        XCTAssertEqual(frame.opcode, 1)
        let raw = try JSONSerialization.jsonObject(with: frame.payload)
        return try XCTUnwrap(raw as? [String: Any])
    }

    private func readScreen(_ socket: ReproSocket) async throws -> [String: Any] {
        while true {
            let message = try await readJSON(socket)
            if message["t"] as? String == "panes" { continue }
            return message
        }
    }

    private func makeSnapshot(title: String) throws -> Snapshot {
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
          "offset": 0,
          "history": 0,
          "clipboard": [],
          "exited": false
        }
        """
        return try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
    }

    func testSamePaneSelectsOverALifetimeKeepTheShare() async throws {
        try requireLoopbackBind()
        let clock = ReproClock()
        let tunnel = ReproTunnel()
        let assets = ["index.html": indexHTML, "remote.js": remoteJS]
        let session = RemoteShareSession(tunnel: tunnel, assets: { assets[$0] },
                                         input: { _, _ in .sent }, history: { nil },
                                         now: { clock.now }, readiness: ReproReadiness())
        session.start()
        await waitForState(session) {
            if case .waitingForScan = $0 { return true }
            return false
        }
        guard case .waitingForScan(let qrURL) = session.state else {
            return XCTFail("expected waitingForScan")
        }
        defer { session.stop() }
        let port = try XCTUnwrap(tunnel.port)
        let token = try XCTUnwrap(qrURL.fragment)
        let pairHeaders = [("Content-Type", "application/json"), ("Origin", tunnelOrigin)]
        let paired = try await sendRawHTTP(port: port, raw: httpRequest("POST", "/pair", host: tunnelHost,
            headers: pairHeaders, body: "{\"token\":\"\(try RemoteTestPhone.pairingToken(token))\"}"))
        XCTAssertEqual(paired.status, 200)
        let cookie = try XCTUnwrap(paired.headers["set-cookie"]?.components(separatedBy: ";").first?
            .split(separator: "=", maxSplits: 1).last.map(String.init))
        RemoteTestPhone.remember(cookie: cookie, fragment: token)
        let pairBody = try XCTUnwrap(JSONSerialization.jsonObject(with: paired.body) as? [String: Any])
        let ticket = try XCTUnwrap(pairBody["ticket"] as? String)

        let (socket, upgrade) = try await openRawWebSocket(port: port,
            raw: upgradeRequest(host: tunnelHost, origin: tunnelOrigin, cookie: cookie))
        XCTAssertEqual(upgrade.status, 101)
        try await socket.sendText("{\"t\":\"hello\",\"ticket\":\"\(ticket)\",\"v\":2}")
        let pending = try await readJSON(socket)
        XCTAssertEqual(pending["t"] as? String, "pending")
        let code = try XCTUnwrap(pending["code"] as? String)
        await waitForState(session) { $0 == .awaitingApproval(code: code) }
        session.updateScreen(try makeSnapshot(title: "one"), appearance: .standard, pane: "1")
        session.allow()
        await waitForState(session) { $0 == .live }
        let resume = try await readJSON(socket)
        XCTAssertEqual(resume["t"] as? String, "resume")
        let panes = try await readJSON(socket)
        XCTAssertEqual(panes["t"] as? String, "panes")
        var frame = try await readScreen(socket)
        XCTAssertEqual(frame["t"] as? String, "screen")
        try await socket.sendText("{\"t\":\"ack\",\"seq\":\(frame["seq"] as? Int ?? -1)}")

        // Same-pane selects beyond the old lifetime cap still resync when each
        // one is inside the one-second rate window.
        for index in 0..<11 {
            clock.advance(1.01)
            try await socket.sendText("{\"t\":\"select\",\"pane\":\"1\"}")
            frame = try await readScreen(socket)
            XCTAssertEqual(frame["t"] as? String, "screen", "same-pane select \(index) must resync, not close")
            try await socket.sendText("{\"t\":\"ack\",\"seq\":\(frame["seq"] as? Int ?? -1)}")
        }

        XCTAssertEqual(session.state, .live)
    }
}

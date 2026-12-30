import XCTest
@testable import AkittyKit

final class RemoteControlTests: XCTestCase {
    // MARK: HTTP

    private func parse(_ text: String) -> RemoteHTTPParse {
        RemoteHTTP.parse(Data(text.utf8))
    }

    func testHTTPIncompleteAndHeaderLimit() {
        XCTAssertEqual(parse("GET / HTTP/1.1\r\nHost: h"), .incomplete)
        XCTAssertEqual(RemoteHTTP.parse(Data(repeating: 0x41, count: 16), maxHeaderBytes: 16), .incomplete)
        if case .invalid = RemoteHTTP.parse(Data(repeating: 0x41, count: 17), maxHeaderBytes: 16) {} else {
            XCTFail("a header block over the limit must be invalid")
        }
        let oversizedHeaders = "GET / HTTP/1.1\r\nHost: " + String(repeating: "a", count: 40) + "\r\n\r\n"
        if case .invalid = RemoteHTTP.parse(Data(oversizedHeaders.utf8), maxHeaderBytes: 16) {} else {
            XCTFail("a terminated header block over the limit must be invalid")
        }
    }

    func testHTTPCompleteRequestStripsQueryAndNormalizesHeaders() throws {
        let head = "GET /remote.js?cache=1 HTTP/1.1\r\nHost: brave-cat.trycloudflare.com\r\nX-Test:  value\t \r\nConnection: keep-alive\r\n\r\n"
        let buffer = Data((head + "NEXT").utf8)
        guard case let .request(request, consumed) = RemoteHTTP.parse(buffer) else {
            return XCTFail("expected a request")
        }
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/remote.js")
        XCTAssertEqual(request.headers["host"], "brave-cat.trycloudflare.com")
        XCTAssertEqual(request.headers["x-test"], "value")
        XCTAssertEqual(request.headers["connection"], "keep-alive")
        XCTAssertEqual(request.body, Data())
        XCTAssertEqual(consumed, head.utf8.count)
    }

    func testHTTPPostBodyAndPipelinedSecondRequest() throws {
        let body = Data("{\"token\":\"abc\"}".utf8)
        let firstHead = "POST /pair HTTP/1.1\r\nHost: h\r\nContent-Length: \(body.count)\r\n\r\n"
        let first = Data(firstHead.utf8) + body
        let secondHead = "GET / HTTP/1.1\r\nHost: h\r\n\r\n"
        let second = Data(secondHead.utf8)
        let buffer = first + second

        guard case let .request(request, consumed) = RemoteHTTP.parse(buffer) else {
            return XCTFail("expected first request")
        }
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/pair")
        XCTAssertEqual(request.body, body)
        XCTAssertEqual(consumed, first.count)

        let remaining = Data(buffer.dropFirst(consumed))
        guard case let .request(next, nextConsumed) = RemoteHTTP.parse(remaining) else {
            return XCTFail("expected pipelined request")
        }
        XCTAssertEqual(next.method, "GET")
        XCTAssertEqual(next.path, "/")
        XCTAssertEqual(next.body, Data())
        XCTAssertEqual(nextConsumed, second.count)
    }

    func testHTTPIncompleteBodyAndBodyLimit() {
        let incomplete = "POST /pair HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\n\r\nab"
        XCTAssertEqual(parse(incomplete), .incomplete)
        let smallLimit = "POST /pair HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\n\r\n"
        if case .invalid = RemoteHTTP.parse(Data(smallLimit.utf8), maxBodyBytes: 4) {} else {
            XCTFail("a body above maxBodyBytes must be invalid")
        }
    }

    func testHTTPInvalidRequests() {
        let longPath = "/" + String(repeating: "a", count: 256)
        let invalid = [
            "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: h\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",
            "GET / HTTP/1.1\r\nHost: h\r\nCookie: a=1\r\nCookie: b=2\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: h\r\nOrigin: https://a\r\nOrigin: https://b\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: identity\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: h\r\nContent-Length: 4097\r\n\r\n",
            "GET foo HTTP/1.1\r\nHost: h\r\n\r\n",
            "GET \(longPath) HTTP/1.1\r\nHost: h\r\n\r\n",
            "GET / HTTP/1.0\r\nHost: h\r\n\r\n",
            "GET  / HTTP/1.1\r\nHost: h\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: h\r\n continued\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: h\r\nBad Name: x\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: h\r\nContent-Length: nope\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: h\r\nContent-Length: -1\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: h\r\nContent-Length: \r\n\r\n",
            "GET / HTTP/1.1\nHost: h\r\n\r\n"
        ]
        for raw in invalid {
            if case .invalid = parse(raw) {} else {
                XCTFail("expected invalid for: \(raw.debugDescription)")
            }
        }
    }

    func testHTTPRepeatedOrdinaryHeaderIsCombined() throws {
        guard case let .request(request, _) = parse("GET / HTTP/1.1\r\nHost: h\r\nX-A: 1\r\nX-A: 2\r\n\r\n") else {
            return XCTFail("expected a request")
        }
        XCTAssertEqual(request.headers["x-a"], "1, 2")
    }

    func testResponseCarriesSecurityHeaders() {
        let body = Data("{\"ok\":true}".utf8)
        let response = RemoteHTTP.response(status: 200, reason: "OK", contentType: "application/json",
                                           body: body, extraHeaders: [("Set-Cookie", "x=y")])
        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\n{\"ok\":true}"))
        XCTAssertTrue(text.contains("Content-Type: application/json\r\n"))
        XCTAssertTrue(text.contains("Content-Length: \(body.count)\r\n"))
        XCTAssertTrue(text.contains("Connection: close\r\n"))
        XCTAssertTrue(text.contains("Cache-Control: no-store\r\n"))
        XCTAssertTrue(text.contains("Referrer-Policy: no-referrer\r\n"))
        XCTAssertTrue(text.contains("X-Content-Type-Options: nosniff\r\n"))
        XCTAssertTrue(text.contains("X-Frame-Options: DENY\r\n"))
        XCTAssertTrue(text.contains("Cross-Origin-Opener-Policy: same-origin\r\n"))
        XCTAssertTrue(text.contains("Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n"))
        XCTAssertTrue(text.contains("Set-Cookie: x=y\r\n"))

        let noType = RemoteHTTP.response(status: 401, reason: "Unauthorized", contentType: nil, body: Data("{\"error\":\"invalid or expired\"}".utf8))
        XCTAssertFalse(String(decoding: noType, as: UTF8.self).contains("Content-Type:"))
        XCTAssertTrue(String(decoding: noType, as: UTF8.self).hasPrefix("HTTP/1.1 401 Unauthorized\r\n"))
    }

    // MARK: WebSocket

    private func clientFrame(opcode: UInt8, payload: Data, fin: Bool = true, masked: Bool = true, rsv: UInt8 = 0) -> Data {
        var data = Data()
        data.append((fin ? 0x80 : 0) | ((rsv & 0x07) << 4) | (opcode & 0x0f))
        let count = payload.count
        let lengthByte: UInt8 = count <= 125 ? UInt8(count) : (count <= 65535 ? 126 : 127)
        data.append((masked ? 0x80 : 0) | lengthByte)
        if lengthByte == 126 {
            data.append(UInt8(count >> 8))
            data.append(UInt8(count & 0xff))
        } else if lengthByte == 127 {
            let value = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                data.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
            }
        }
        let key: [UInt8] = [0x37, 0xfa, 0x21, 0x3d]
        if masked { data.append(contentsOf: key) }
        for (index, byte) in payload.enumerated() {
            data.append(masked ? byte ^ key[index & 3] : byte)
        }
        return data
    }

    func testAcceptValueRFC6455Sample() {
        XCTAssertEqual(RemoteWebSocket.acceptValue(forKey: "dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        XCTAssertNil(RemoteWebSocket.acceptValue(forKey: "not-base64"))
        XCTAssertNil(RemoteWebSocket.acceptValue(forKey: Data([1, 2, 3]).base64EncodedString()))
        XCTAssertNil(RemoteWebSocket.acceptValue(forKey: ""))
        let sixteeen = Data(repeating: 0x01, count: 16).base64EncodedString()
        XCTAssertNotNil(RemoteWebSocket.acceptValue(forKey: sixteeen))
    }

    func testUpgradeResponseAndDetection() {
        let accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        let response = String(decoding: RemoteWebSocket.upgradeResponse(acceptValue: accept), as: UTF8.self)
        XCTAssertEqual(response, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n")

        let good = RemoteHTTPRequest(method: "GET", path: "/ws", headers: [
            "host": "brave.trycloudflare.com",
            "upgrade": "WebSocket",
            "connection": "keep-alive, Upgrade",
            "sec-websocket-version": "13"
        ], body: Data())
        XCTAssertTrue(RemoteWebSocket.isUpgrade(good))

        let wrongMethod = RemoteHTTPRequest(method: "POST", path: "/ws", headers: good.headers, body: Data())
        XCTAssertFalse(RemoteWebSocket.isUpgrade(wrongMethod))
        XCTAssertFalse(RemoteWebSocket.isUpgrade(RemoteHTTPRequest(method: "GET", path: "/ws", headers: good.headers, body: Data("x".utf8))))
        var headers = good.headers
        headers["sec-websocket-version"] = "8"
        XCTAssertFalse(RemoteWebSocket.isUpgrade(RemoteHTTPRequest(method: "GET", path: "/ws", headers: headers, body: Data())))
        headers = good.headers
        headers["upgrade"] = "h2c"
        XCTAssertFalse(RemoteWebSocket.isUpgrade(RemoteHTTPRequest(method: "GET", path: "/ws", headers: headers, body: Data())))
        headers = good.headers
        headers["connection"] = "keep-alive"
        XCTAssertFalse(RemoteWebSocket.isUpgrade(RemoteHTTPRequest(method: "GET", path: "/ws", headers: headers, body: Data())))
        headers = good.headers
        headers.removeValue(forKey: "upgrade")
        XCTAssertFalse(RemoteWebSocket.isUpgrade(RemoteHTTPRequest(method: "GET", path: "/ws", headers: headers, body: Data())))

        let raw = "GET /ws HTTP/1.1\r\nHost: brave.trycloudflare.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n"
        guard case let .request(parsed, _) = parse(raw) else { return XCTFail("expected upgrade request") }
        XCTAssertTrue(RemoteWebSocket.isUpgrade(parsed))
    }

    func testDecodeMaskedTextFrameAndIncomplete() {
        let payload = Data("hello".utf8)
        let frame = clientFrame(opcode: 1, payload: payload)
        XCTAssertEqual(RemoteWebSocket.decode(frame), .frame(.text, payload, consumed: frame.count))
        XCTAssertEqual(RemoteWebSocket.decode(Data(frame.dropLast())), .incomplete)
        XCTAssertEqual(RemoteWebSocket.decode(Data(frame.prefix(4))), .incomplete)
        XCTAssertEqual(RemoteWebSocket.decode(Data()), .incomplete)
        XCTAssertEqual(RemoteWebSocket.decode(Data([0x81])), .incomplete)
    }

    func testDecodeRejectsProtocolViolations() {
        XCTAssertEqual(RemoteWebSocket.decode(clientFrame(opcode: 1, payload: Data("hi".utf8), masked: false)), .failure(1002))
        XCTAssertEqual(RemoteWebSocket.decode(clientFrame(opcode: 1, payload: Data("hi".utf8), fin: false)), .failure(1002))
        XCTAssertEqual(RemoteWebSocket.decode(clientFrame(opcode: 1, payload: Data("hi".utf8), rsv: 1)), .failure(1002))
        let binary = clientFrame(opcode: 2, payload: Data([1, 2]))
        XCTAssertEqual(RemoteWebSocket.decode(binary), .frame(.binary, Data([1, 2]), consumed: binary.count))
        XCTAssertEqual(RemoteWebSocket.decode(clientFrame(opcode: 0, payload: Data("hi".utf8))), .failure(1003))
        XCTAssertEqual(RemoteWebSocket.decode(clientFrame(opcode: 3, payload: Data())), .failure(1002))
        XCTAssertEqual(RemoteWebSocket.decode(clientFrame(opcode: 11, payload: Data())), .failure(1002))
        XCTAssertEqual(RemoteWebSocket.decode(clientFrame(opcode: 9, payload: Data(count: 126))), .failure(1002))
        XCTAssertEqual(RemoteWebSocket.decode(clientFrame(opcode: 1, payload: Data(repeating: 0x61, count: 6)), maxPayload: 5), .failure(1009))
        XCTAssertEqual(RemoteWebSocket.decode(clientFrame(opcode: 1, payload: Data([0xff, 0xfe]))), .failure(1007))

        var msb = Data([0x81, 0x80 | 127])
        msb.append(contentsOf: [0x80, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(RemoteWebSocket.decode(msb), .failure(1002))
    }

    func testDecodeControlAndLengthForms() {
        let ping = clientFrame(opcode: 9, payload: Data("p".utf8))
        XCTAssertEqual(RemoteWebSocket.decode(ping), .frame(.ping, Data("p".utf8), consumed: ping.count))
        let pong = clientFrame(opcode: 10, payload: Data())
        XCTAssertEqual(RemoteWebSocket.decode(pong), .frame(.pong, Data(), consumed: pong.count))
        let close = clientFrame(opcode: 8, payload: Data([0x03, 0xe8]))
        XCTAssertEqual(RemoteWebSocket.decode(close), .frame(.close, Data([0x03, 0xe8]), consumed: close.count))

        let payload = Data(repeating: 0x61, count: 300)
        let extended = clientFrame(opcode: 1, payload: payload)
        XCTAssertEqual(Array(extended.prefix(4)), [0x81, 0x80 | 126, 0x01, 0x2c])
        XCTAssertEqual(RemoteWebSocket.decode(extended), .frame(.text, payload, consumed: extended.count))
        XCTAssertEqual(RemoteWebSocket.decode(Data(extended.prefix(6))), .incomplete)
    }

    func testEncodeLengthForms() {
        XCTAssertEqual(RemoteWebSocket.encode(.text, Data()), Data([0x81, 0x00]))

        let payload125 = Data(repeating: 0x61, count: 125)
        let frame125 = RemoteWebSocket.encode(.text, payload125)
        XCTAssertEqual(Array(frame125.prefix(2)), [0x81, 125])
        XCTAssertEqual(frame125.count, 2 + 125)
        XCTAssertEqual(Data(frame125.dropFirst(2)), payload125)

        let payload126 = Data(repeating: 0x62, count: 126)
        let frame126 = RemoteWebSocket.encode(.text, payload126)
        XCTAssertEqual(Array(frame126.prefix(4)), [0x81, 126, 0x00, 0x7e])
        XCTAssertEqual(frame126.count, 4 + 126)
        XCTAssertEqual(Data(frame126.dropFirst(4)), payload126)

        let payload65535 = Data(repeating: 0x63, count: 65535)
        let frame65535 = RemoteWebSocket.encode(.text, payload65535)
        XCTAssertEqual(Array(frame65535.prefix(4)), [0x81, 126, 0xff, 0xff])
        XCTAssertEqual(frame65535.count, 4 + 65535)

        let payload65536 = Data(repeating: 0x64, count: 65536)
        let frame65536 = RemoteWebSocket.encode(.text, payload65536)
        XCTAssertEqual(Array(frame65536.prefix(10)), [0x81, 127, 0, 0, 0, 0, 0, 1, 0, 0])
        XCTAssertEqual(frame65536.count, 10 + 65536)

        XCTAssertEqual(Array(RemoteWebSocket.encode(.ping, Data()).prefix(2)), [0x89, 0x00])
    }

    func testClosePayload() {
        XCTAssertEqual(RemoteWebSocket.closePayload(code: 1000, reason: "bye"), Data([0x03, 0xe8, 0x62, 0x79, 0x65]))
        XCTAssertEqual(RemoteWebSocket.closePayload(code: 1000, reason: ""), Data([0x03, 0xe8]))
        let long = RemoteWebSocket.closePayload(code: 1011, reason: String(repeating: "é", count: 100))
        XCTAssertLessThanOrEqual(long.count, 125)
        XCTAssertEqual(Data(long.prefix(2)), Data([0x03, 0xf3]))
        XCTAssertNotNil(String(data: Data(long.dropFirst(2)), encoding: .utf8))
    }

    // MARK: Pairing

    private final class TestClock {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    private func makeRandom() -> (Int) -> Data {
        var state: UInt64 = 0x9e37_79b9_7f4a_7c15
        return { count in
            var data = Data(count: count)
            for index in 0..<count {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                data[index] = UInt8(truncatingIfNeeded: state >> 33)
            }
            return data
        }
    }

    private func makePairing(_ clock: TestClock) throws -> RemotePairing {
        try RemotePairing(now: { clock.now }, random: makeRandom())
    }

    private func paired(_ pairing: RemotePairing, _ token: String) -> (cookie: String, ticket: String, code: String)? {
        guard case let .paired(cookie, ticket, code) = pairing.redeem((try? RemoteTestPhone.pairingToken(token)) ?? "") else { return nil }
        return (cookie, ticket, code)
    }

    private func isBase64url43(_ value: String) -> Bool {
        guard value.utf8.count == 43 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
                || byte == 0x2d || byte == 0x5f
        }
    }

    func testPairingSingleUseAndSecretFormats() throws {
        let clock = TestClock()
        let pairing = try makePairing(clock)
        let token = try XCTUnwrap(pairing.takeQRToken())
        XCTAssertTrue(isBase64url43(token))
        XCTAssertNil(pairing.takeQRToken(), "the QR token is exposed exactly once")
        XCTAssertNil(pairing.code)

        let result = try XCTUnwrap(paired(pairing, token))
        XCTAssertTrue(isBase64url43(result.cookie))
        XCTAssertTrue(isBase64url43(result.ticket))
        XCTAssertEqual(result.code.count, 6)
        XCTAssertTrue(result.code.unicodeScalars.allSatisfy { (0x30...0x39).contains($0.value) })
        XCTAssertEqual(pairing.code, result.code)
        XCTAssertEqual(pairing.redeem(try RemoteTestPhone.pairingToken(token)), .invalid, "the QR token is single use")
        XCTAssertNil(pairing.qrToken)
    }

    func testDefaultPairingUsesSecureRandom() throws {
        let pairing = try RemotePairing()
        let token = try XCTUnwrap(pairing.takeQRToken())
        XCTAssertTrue(isBase64url43(token))
        guard case .paired = pairing.redeem(try RemoteTestPhone.pairingToken(token)) else {
            XCTFail("secure random pairing must redeem")
            return
        }
    }

    func testResumeTokenFormatAndConstantTimeEquality() throws {
        let first = try XCTUnwrap(RemotePairing.makeResumeToken())
        let second = try XCTUnwrap(RemotePairing.makeResumeToken())
        XCTAssertTrue(isBase64url43(first))
        XCTAssertTrue(isBase64url43(second))
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(RemotePairing.constantTimeTokenEqual(first, first))
        XCTAssertFalse(RemotePairing.constantTimeTokenEqual(first, second))
        XCTAssertFalse(RemotePairing.constantTimeTokenEqual(first, String(first.dropLast())))
    }

    func testPairingRandomFailureThrowsFromInit() {
        XCTAssertThrowsError(try RemotePairing(random: { _ in Data() }))
        XCTAssertThrowsError(try RemotePairing(random: { count in Data(count: count - 1) }))
    }

    func testPairingTokenExpiry() throws {
        let clock = TestClock()
        let expiring = try makePairing(clock)
        let expiringToken = try XCTUnwrap(expiring.takeQRToken())
        clock.advance(301)
        XCTAssertEqual(expiring.redeem(try RemoteTestPhone.pairingToken(expiringToken)), .invalid)

        let freshClock = TestClock()
        let fresh = try makePairing(freshClock)
        let freshToken = try XCTUnwrap(fresh.takeQRToken())
        freshClock.advance(299)
        XCTAssertNotNil(paired(fresh, freshToken))
    }

    func testPairingWrongTokenAndLength() throws {
        let clock = TestClock()
        let pairing = try makePairing(clock)
        let token = try XCTUnwrap(pairing.takeQRToken())
        XCTAssertEqual(pairing.redeem(token), .invalid, "the secret itself is not accepted")
        let derived = try RemoteTestPhone.pairingToken(token)
        var wrongCharacters = Array(derived)
        wrongCharacters[0] = wrongCharacters[0] == "A" ? "B" : "A"
        XCTAssertEqual(pairing.redeem(String(wrongCharacters)), .invalid)
        XCTAssertEqual(pairing.redeem(String(derived.dropLast())), .invalid)
        XCTAssertEqual(pairing.redeem(derived + "A"), .invalid)
        XCTAssertNotNil(paired(pairing, token), "invalid attempts do not burn the token")
    }

    func testPairingRateLimitAfterTenAttempts() throws {
        let clock = TestClock()
        let pairing = try makePairing(clock)
        let token = try XCTUnwrap(pairing.takeQRToken())
        for _ in 0..<10 { XCTAssertEqual(pairing.redeem("wrong"), .invalid) }
        XCTAssertNotNil(paired(pairing, token), "the correct token still pairs after ten invalid attempts")

        let limited = try makePairing(TestClock())
        let limitedToken = try XCTUnwrap(limited.takeQRToken())
        for _ in 0..<10 { XCTAssertEqual(limited.redeem("wrong"), .invalid) }
        XCTAssertEqual(limited.redeem("wrong"), .rateLimited, "the eleventh invalid attempt is rate limited")
        XCTAssertNotNil(paired(limited, limitedToken), "a valid token pairs even after invalid attempts are rate limited")
    }

    func testPairingTicketSingleUseAndTTL() throws {
        let clock = TestClock()
        let pairing = try makePairing(clock)
        let token = try XCTUnwrap(pairing.takeQRToken())
        let result = try XCTUnwrap(paired(pairing, token))
        XCTAssertFalse(pairing.consumeTicket(String(result.cookie)))
        XCTAssertTrue(pairing.consumeTicket(result.ticket))
        XCTAssertFalse(pairing.consumeTicket(result.ticket), "the ticket is single use")

        let slowClock = TestClock()
        let slow = try makePairing(slowClock)
        let slowResult = try XCTUnwrap(paired(slow, try XCTUnwrap(slow.takeQRToken())))
        slowClock.advance(61)
        XCTAssertFalse(slow.consumeTicket(slowResult.ticket), "a ticket expires after 60 seconds")

        let timelyClock = TestClock()
        let timely = try makePairing(timelyClock)
        let timelyResult = try XCTUnwrap(paired(timely, try XCTUnwrap(timely.takeQRToken())))
        timelyClock.advance(59)
        XCTAssertTrue(timely.consumeTicket(timelyResult.ticket))

        let unredeemed = try makePairing(TestClock())
        XCTAssertFalse(unredeemed.consumeTicket(String(repeating: "A", count: 43)))
    }

    func testPairingCookieEndsAtTheTotalLimitOnly() throws {
        let clock = TestClock()
        let pairing = try makePairing(clock)
        XCTAssertNil(pairing.endsAt)
        let result = try XCTUnwrap(paired(pairing, try XCTUnwrap(pairing.takeQRToken())))
        XCTAssertTrue(pairing.authenticate(cookie: result.cookie))
        XCTAssertFalse(pairing.authenticate(cookie: result.ticket))
        XCTAssertFalse(pairing.authenticate(cookie: result.cookie + "x"))
        XCTAssertFalse(pairing.authenticate(cookie: ""))

        clock.advance(2 * 3600 - 1)
        XCTAssertTrue(pairing.authenticate(cookie: result.cookie), "a sleeping phone may return until the limit")
        clock.advance(1)
        XCTAssertFalse(pairing.authenticate(cookie: result.cookie))
        pairing.extended = true
        clock.advance(70 * 3600 - 1)
        XCTAssertTrue(pairing.authenticate(cookie: result.cookie))
        clock.advance(1)
        XCTAssertFalse(pairing.authenticate(cookie: result.cookie), "72 hours counts from pairing")
    }

    func testSecureChannelMatchesTheSharedVectors() throws {
        let secret = try XCTUnwrap(RemoteSecret(Data(0..<32)))
        XCTAssertEqual(secret.pairingToken, "Q0NQ_LZ_-j6VaZDI0JTzko5hNv258apEYJ_pDYIPnV0")
        let nonces = (Data(repeating: 0x11, count: 32), Data(repeating: 0x22, count: 32))
        func hex(_ text: String) -> Data {
            Data(stride(from: 0, to: text.count, by: 2).map {
                UInt8(text.dropFirst($0).prefix(2), radix: 16)!
            })
        }
        let ping = Data("{\"t\":\"ping\"}".utf8), pong = Data("{\"t\":\"pong\"}".utf8)
        let first = hex("3e87e40d25019ec4237a001cfa5c66629f6d71dde6c6ae2d5d7fc89a")
        let second = hex("5ce8e31e6e434bcd8d3fc5f7fa5d1c9cfc0ebee93b221429aed03013")
        let mac = secret.channel(phoneNonce: nonces.0, macNonce: nonces.1)
        XCTAssertEqual(mac.seal(pong), hex("e8eb7892f269415f5e489b58bc9296ca214a8dbdbc652b515a7587a2"))
        XCTAssertEqual(mac.open(first), ping)
        XCTAssertNil(mac.open(first), "a repeated frame")
        var tampered = second
        tampered[0] ^= 1
        XCTAssertNil(mac.open(tampered))
        XCTAssertNil(mac.open(Data(second.prefix(15))))
        XCTAssertEqual(mac.open(second), ping)
        let other = secret.channel(phoneNonce: nonces.0, macNonce: nonces.1)
        XCTAssertNil(other.open(second), "a frame that arrives early")
        XCTAssertNil(other.open(try XCTUnwrap(other.seal(ping))), "the Mac's own frame sent back")
    }

    func testSecretDecodingIsStrict() {
        let valid = RemotePairing.base64url(Data(0..<32))
        XCTAssertEqual(RemotePairing.decodeSecret(valid), Data(0..<32))
        for bad in ["", String(valid.dropLast()), valid + "A", "=" + valid.dropFirst(), String(valid.dropLast()) + "9"] {
            XCTAssertNil(RemotePairing.decodeSecret(bad), bad)
        }
    }

    func testPairingRevokeMakesEverythingInvalid() throws {
        let clock = TestClock()
        let pairing = try makePairing(clock)
        let token = try XCTUnwrap(pairing.takeQRToken())
        let result = try XCTUnwrap(paired(pairing, token))
        pairing.revoke()
        XCTAssertNil(pairing.code)
        XCTAssertFalse(pairing.authenticate(cookie: result.cookie))
        XCTAssertFalse(pairing.consumeTicket(result.ticket))
        XCTAssertEqual(pairing.redeem(try RemoteTestPhone.pairingToken(token)), .invalid)
        XCTAssertNil(pairing.takeQRToken())

        let unpaired = try makePairing(TestClock())
        let unpairedToken = try XCTUnwrap(unpaired.takeQRToken())
        unpaired.revoke()
        XCTAssertNil(unpaired.takeQRToken())
        XCTAssertEqual(unpaired.redeem(try RemoteTestPhone.pairingToken(unpairedToken)), .invalid)
    }

    func testPairingCodeIsZeroPaddedAndRejectsBiasedDraws() throws {
        let clock = TestClock()
        var codeCalls = 0
        let random: (Int) -> Data = { count in
            if count == 4 {
                codeCalls += 1
                return codeCalls == 1 ? Data([0xff, 0xff, 0xff, 0xff]) : Data([0x00, 0x00, 0x00, 0x0f])
            }
            return Data(repeating: 0x5a, count: count)
        }
        let pairing = try RemotePairing(now: { clock.now }, random: random)
        let result = try XCTUnwrap(paired(pairing, try XCTUnwrap(pairing.takeQRToken())))
        XCTAssertEqual(codeCalls, 2, "a draw in the biased tail is discarded")
        XCTAssertEqual(result.code, "000015")

        let stuck = try RemotePairing(now: { clock.now }, random: { count in
            count == 4 ? Data([0xff, 0xff, 0xff, 0xff]) : Data(repeating: 0x11, count: count)
        })
        XCTAssertEqual(stuck.redeem(try RemoteTestPhone.pairingToken(try XCTUnwrap(stuck.takeQRToken()))), .invalid)
    }

    func testPairingCookieParsingAndHeader() {
        XCTAssertEqual(RemotePairing.cookieValue(named: "a", in: "a=1; b=2"), "1")
        XCTAssertEqual(RemotePairing.cookieValue(named: "a", in: "b=2; a=3"), "3")
        XCTAssertEqual(RemotePairing.cookieValue(named: "a", in: " a = 1 ; b = 2"), "1")
        XCTAssertEqual(RemotePairing.cookieValue(named: "a", in: "a=1; b=; c"), "1")
        XCTAssertNil(RemotePairing.cookieValue(named: "a", in: "a=1; a=2"))
        XCTAssertNil(RemotePairing.cookieValue(named: "a", in: "b=1"))
        XCTAssertNil(RemotePairing.cookieValue(named: "a", in: "A=1"))
        XCTAssertNil(RemotePairing.cookieValue(named: "a", in: "a"))
        XCTAssertNil(RemotePairing.cookieValue(named: "a", in: nil))
        XCTAssertNil(RemotePairing.cookieValue(named: "a", in: "a=1; a"))

        XCTAssertEqual(RemotePairing.cookieName, "__Host-akitty-remote")
        XCTAssertEqual(RemotePairing.setCookieHeader(value: "abc"),
                       "__Host-akitty-remote=abc; HttpOnly; Secure; SameSite=Strict; Path=/; Max-Age=259200")
        XCTAssertEqual(RemotePairing.cookieValue(named: RemotePairing.cookieName, in: RemotePairing.setCookieHeader(value: "abc")), "abc")
    }

    func testAllowsRequestHostAndOrigin() {
        let host = "brave-cat.trycloudflare.com"
        XCTAssertTrue(RemotePairing.allowsRequest(host: host, origin: nil, tunnelHost: host, requireOrigin: false))
        XCTAssertTrue(RemotePairing.allowsRequest(host: "BRAVE-CAT.trycloudflare.com", origin: nil, tunnelHost: host, requireOrigin: false))
        XCTAssertTrue(RemotePairing.allowsRequest(host: host, origin: "https://" + host, tunnelHost: host, requireOrigin: false))
        XCTAssertTrue(RemotePairing.allowsRequest(host: host, origin: "HTTPS://BRAVE-CAT.trycloudflare.com", tunnelHost: host, requireOrigin: true))

        XCTAssertFalse(RemotePairing.allowsRequest(host: host + ":443", origin: nil, tunnelHost: host, requireOrigin: false))
        XCTAssertFalse(RemotePairing.allowsRequest(host: host + ".", origin: nil, tunnelHost: host, requireOrigin: false))
        XCTAssertFalse(RemotePairing.allowsRequest(host: "evil.trycloudflare.com", origin: nil, tunnelHost: host, requireOrigin: false))
        XCTAssertFalse(RemotePairing.allowsRequest(host: nil, origin: nil, tunnelHost: host, requireOrigin: false))
        XCTAssertFalse(RemotePairing.allowsRequest(host: "", origin: nil, tunnelHost: host, requireOrigin: false))
        XCTAssertFalse(RemotePairing.allowsRequest(host: host, origin: nil, tunnelHost: host, requireOrigin: true))
        XCTAssertFalse(RemotePairing.allowsRequest(host: host, origin: "http://" + host, tunnelHost: host, requireOrigin: true))
        XCTAssertFalse(RemotePairing.allowsRequest(host: host, origin: "https://" + host + ":443", tunnelHost: host, requireOrigin: true))
        XCTAssertFalse(RemotePairing.allowsRequest(host: host, origin: "https://" + host + "/", tunnelHost: host, requireOrigin: true))
        XCTAssertFalse(RemotePairing.allowsRequest(host: host, origin: "https://sub." + host, tunnelHost: host, requireOrigin: true))
        XCTAssertFalse(RemotePairing.allowsRequest(host: host, origin: "https://" + host, tunnelHost: "", requireOrigin: false))
        XCTAssertFalse(RemotePairing.allowsRequest(host: host, origin: "https://other.example", tunnelHost: host, requireOrigin: false))
    }

    // MARK: RemoteScreen

    private func intValue(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    private func makeRemoteScreenSnapshot(cols: Int, rows: Int, title: String = "title",
                                          cells: [[Any]] = [], lines: [String] = [],
                                          cursor: [String: Any] = ["row": 0, "col": 0, "visible": true]) throws -> Snapshot {
        let object: [String: Any] = [
            "changed": true,
            "revision": 1,
            "cols": cols,
            "rows": rows,
            "title": title,
            "cells": cells,
            "lines": lines,
            "cursor": cursor,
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
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(Snapshot.self, from: data)
    }

    private func screenFrameObject(_ snapshot: Snapshot) throws -> [String: Any] {
        let data = RemoteScreen.frame(snapshot, seq: 1, appearance: .standard)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testRemoteScreenFrameJSON() throws {
        let json = """
        {
          "changed": true,
          "revision": 42,
          "cols": 4,
          "rows": 2,
          "title": "build",
          "control": {"owner": "agent:test", "agent": true, "audit_seq": 7},
          "cells": [
            [0, 0, "A", 1122867, 4478310, 1023, 16711680],
            [0, 1, "B", 16777215, 0, 3],
            [1, 3, "Z", 1, 2, 0],
            [1, 4, "X", 1, 2, 0],
            [5, 0, "OUT", 1, 2, 0]
          ],
          "lines": ["AB  ", "   Z"],
          "cursor": {"row": 1, "col": 3, "visible": true},
          "bracketed_paste": false,
          "app_cursor": false,
          "mouse_mode": false,
          "mouse_sgr": false,
          "mouse_drag": false,
          "mouse_motion": false,
          "focus_reporting": false,
          "alternate": false,
          "offset": 0,
          "history": 100,
          "clipboard": ["TOP SECRET CLIPBOARD"],
          "links": ["https://example.com/secret-link"],
          "exited": false
        }
        """
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
        var appearance = RenderAppearance.standard
        appearance.background = [0x01, 0x02, 0x03]
        appearance.foreground = [0x0a, 0x0b, 0x0c]
        appearance.cursor = [0xaa, 0xbb, 0xcc]
        let data = RemoteScreen.frame(snapshot, seq: 7, appearance: appearance)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["t"] as? String, "screen")
        XCTAssertEqual(intValue(object["seq"]), 7)
        XCTAssertEqual(intValue(object["cols"]), 4)
        XCTAssertEqual(intValue(object["rows"]), 2)
        XCTAssertEqual(object["title"] as? String, "build")
        XCTAssertEqual(intValue(object["fg"]), 0x0a0b0c)
        XCTAssertEqual(intValue(object["bg"]), 0x010203)
        XCTAssertEqual(intValue(object["cursorColor"]), 0xaabbcc)
        XCTAssertEqual(object["agent"] as? Bool, true)
        XCTAssertEqual(object["exited"] as? Bool, false)
        XCTAssertEqual(object["lines"] as? [String], ["AB  ", "   Z"])
        let cursor = try XCTUnwrap(object["cursor"] as? [String: Any])
        XCTAssertEqual(intValue(cursor["row"]), 1)
        XCTAssertEqual(intValue(cursor["col"]), 3)
        XCTAssertEqual(cursor["visible"] as? Bool, true)

        let cells = try XCTUnwrap(object["cells"] as? [[Any]])
        XCTAssertEqual(cells.count, 3, "out-of-bounds cells are dropped")
        XCTAssertEqual(intValue(cells[0][0]), 0)
        XCTAssertEqual(intValue(cells[0][1]), 0)
        XCTAssertEqual(cells[0][2] as? String, "A")
        XCTAssertEqual(intValue(cells[0][3]), 0x112233)
        XCTAssertEqual(intValue(cells[0][4]), 0x445566)
        XCTAssertEqual(intValue(cells[0][5]), 823, "selection and search bits are never exported")
        XCTAssertEqual(cells[0].count, 7)
        XCTAssertEqual(intValue(cells[0][6]), 0xff0000)

        XCTAssertEqual(intValue(cells[1][0]), 0)
        XCTAssertEqual(intValue(cells[1][1]), 1)
        XCTAssertEqual(cells[1][2] as? String, "B")
        XCTAssertEqual(intValue(cells[1][3]), 0xffffff)
        XCTAssertEqual(intValue(cells[1][4]), 0)
        XCTAssertEqual(intValue(cells[1][5]), 3)
        XCTAssertEqual(cells[1].count, 6, "ucolor is omitted when absent")

        XCTAssertEqual(intValue(cells[2][0]), 1)
        XCTAssertEqual(intValue(cells[2][1]), 3)
        XCTAssertEqual(cells[2][2] as? String, "Z")

        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("TOP SECRET CLIPBOARD"))
        XCTAssertFalse(text.contains("secret-link"))
        XCTAssertFalse(text.contains("OUT"))
        XCTAssertFalse(text.contains("\"X\""))
    }

    func testRemoteScreenTitleLinesAndFlags() throws {
        let title = String(repeating: "t", count: 1500)
        let json = """
        {
          "changed": false,
          "revision": 1,
          "cols": 1,
          "rows": 1,
          "title": "\(title)",
          "control": {"owner": "local", "agent": false, "audit_seq": 1},
          "cells": [],
          "lines": [],
          "cursor": {"row": 0, "col": 0, "visible": false},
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
          "exited": true
        }
        """
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
        let data = RemoteScreen.frame(snapshot, seq: 1, appearance: .standard)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let outputTitle = try XCTUnwrap(object["title"] as? String)
        XCTAssertEqual(outputTitle.count, 1024)
        XCTAssertEqual(outputTitle.utf16.count, 1024)
        XCTAssertEqual(object["lines"] as? [String], [])
        XCTAssertEqual(object["agent"] as? Bool, false)
        XCTAssertEqual(object["exited"] as? Bool, true)
        XCTAssertTrue((object["cells"] as? [Any])?.isEmpty == true)
    }

    func testRemoteScreenClampsCursorAtPendingWrapColumn() throws {
        let pendingWrap = try makeRemoteScreenSnapshot(cols: 4, rows: 2,
                                                       cursor: ["row": 1, "col": 4, "visible": true])
        let cursor = try XCTUnwrap(try screenFrameObject(pendingWrap)["cursor"] as? [String: Any])
        XCTAssertEqual(intValue(cursor["row"]), 1)
        XCTAssertEqual(intValue(cursor["col"]), 3)

        let outOfRange = try makeRemoteScreenSnapshot(cols: 4, rows: 2,
                                                      cursor: ["row": 9, "col": 4, "visible": true])
        let clamped = try XCTUnwrap(try screenFrameObject(outOfRange)["cursor"] as? [String: Any])
        XCTAssertEqual(intValue(clamped["row"]), 1)
        XCTAssertEqual(intValue(clamped["col"]), 3)
    }

    func testRemoteScreenCapsWideSnapshotColumns() throws {
        let snapshot = try makeRemoteScreenSnapshot(
            cols: 1500, rows: 40,
            cells: [[0, 1023, "A", 0, 0, 0], [0, 1024, "B", 0, 0, 0]])
        let object = try screenFrameObject(snapshot)
        XCTAssertEqual(intValue(object["cols"]), 1024)
        XCTAssertEqual(intValue(object["rows"]), 40)
        let cells = try XCTUnwrap(object["cells"] as? [[Any]])
        XCTAssertEqual(cells.count, 1, "cells beyond column 1023 are dropped")
        XCTAssertEqual(cells[0][2] as? String, "A")
    }

    func testRemoteScreenKeepsBottomRowsWithinCellLimit() throws {
        let lines = (0..<600).map { "line\($0)" }
        let snapshot = try makeRemoteScreenSnapshot(
            cols: 600, rows: 600,
            cells: [
                [0, 0, "TOP", 0, 0, 0],
                [163, 0, "CUT", 0, 0, 0],
                [164, 0, "FIRST", 0, 0, 0],
                [599, 0, "LAST", 0, 0, 0]
            ],
            lines: lines,
            cursor: ["row": 599, "col": 4, "visible": true])
        let object = try screenFrameObject(snapshot)
        let cursor = try XCTUnwrap(object["cursor"] as? [String: Any])
        XCTAssertEqual(intValue(cursor["row"]), 435, "the cursor moves with the kept bottom rows")
        XCTAssertEqual(intValue(object["cols"]), 600)
        XCTAssertEqual(intValue(object["rows"]), 436)
        let cells = try XCTUnwrap(object["cells"] as? [[Any]])
        XCTAssertEqual(cells.count, 2)
        XCTAssertEqual(cells[0][2] as? String, "FIRST")
        XCTAssertEqual(intValue(cells[0][0]), 0)
        XCTAssertEqual(cells[1][2] as? String, "LAST")
        XCTAssertEqual(intValue(cells[1][0]), 435)
        let outputLines = try XCTUnwrap(object["lines"] as? [String])
        XCTAssertEqual(outputLines.count, 436)
        XCTAssertEqual(outputLines.first, "line164")
        XCTAssertEqual(outputLines.last, "line599")
    }

    func testRemoteScreenReplacesOversizedCellText() throws {
        let combining = "a" + String(repeating: "\u{0301}", count: 69)
        XCTAssertEqual(combining.unicodeScalars.count, 70)
        let kept = String(repeating: "x", count: 64)
        let snapshot = try makeRemoteScreenSnapshot(
            cols: 4, rows: 1,
            cells: [
                [0, 0, combining, 0, 0, 0],
                [0, 1, kept, 0, 0, 0],
                [0, 2, String(repeating: "x", count: 65), 0, 0, 0]
            ])
        let cells = try XCTUnwrap(try screenFrameObject(snapshot)["cells"] as? [[Any]])
        XCTAssertEqual(cells.count, 3)
        XCTAssertEqual(cells[0][2] as? String, "\u{FFFD}")
        XCTAssertEqual(cells[1][2] as? String, kept)
        XCTAssertEqual(cells[2][2] as? String, "\u{FFFD}")
    }

    func testRemoteScreenTruncatesLongEmojiTitle() throws {
        let title = "a" + String(repeating: "😀", count: 600)
        XCTAssertGreaterThan(title.utf16.count, RemoteScreen.maxTitle)
        let outputTitle = try XCTUnwrap(try screenFrameObject(
            makeRemoteScreenSnapshot(cols: 4, rows: 1, title: title))["title"] as? String)
        XCTAssertLessThanOrEqual(outputTitle.utf16.count, 1024)
        XCTAssertEqual(outputTitle, "a" + String(repeating: "😀", count: 511))
        XCTAssertEqual(outputTitle.utf16.count, 1023, "the partial surrogate pair is never emitted")
        XCTAssertTrue(outputTitle.unicodeScalars.allSatisfy { $0.value != 0xFFFD })

        let emojiTitle = String(repeating: "😀", count: 600)
        let clipped = try XCTUnwrap(try screenFrameObject(
            makeRemoteScreenSnapshot(cols: 4, rows: 1, title: emojiTitle))["title"] as? String)
        XCTAssertEqual(clipped, String(repeating: "😀", count: 512))
        XCTAssertEqual(clipped.utf16.count, 1024)
    }

    private func intArray(_ value: Any?) -> [Int]? {
        (value as? [Any])?.compactMap { intValue($0) }
    }

    func testRemoteScreenDeltaListsOnlyChangedRows() throws {
        let baseSnapshot = try makeRemoteScreenSnapshot(
            cols: 4, rows: 4,
            cells: [[0, 0, "A", 0, 0, 0], [1, 0, "B", 0, 0, 0], [2, 0, "C", 0, 0, 0], [3, 0, "D", 0, 0, 0]],
            lines: ["A   ", "B   ", "C   ", "D   "])
        let nextSnapshot = try makeRemoteScreenSnapshot(
            cols: 4, rows: 4,
            cells: [[0, 0, "A", 0, 0, 0], [1, 0, "X", 0, 0, 0], [2, 0, "C", 0, 0, 0], [3, 0, "D", 0, 0, 0]],
            lines: ["A   ", "X   ", "C   ", "D   "])
        let base = RemoteScreen.encodedRows(baseSnapshot, appearance: .standard)
        let next = RemoteScreen.encodedRows(nextSnapshot, appearance: .standard)
        let data = RemoteScreen.frame(next, seq: 2, base: base, baseSeq: 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(intValue(object["seq"]), 2)
        XCTAssertEqual(intValue(object["base"]), 1)
        XCTAssertEqual(intArray(object["changed"]), [1])
        XCTAssertEqual(object["lines"] as? [String], ["X   "])
        let cells = try XCTUnwrap(object["cells"] as? [[Any]])
        XCTAssertEqual(cells.count, 1)
        XCTAssertEqual(intValue(cells[0][0]), 1)
        XCTAssertEqual(cells[0][2] as? String, "X")

        let full = try screenFrameObject(baseSnapshot)
        XCTAssertEqual(intValue(full["base"]), 0)
        XCTAssertNil(full["changed"])
    }

    func testRemoteScreenDeltaFallsBackToFullOnGeometryOrColorChange() throws {
        let baseSnapshot = try makeRemoteScreenSnapshot(
            cols: 4, rows: 2,
            cells: [[0, 0, "A", 0, 0, 0], [1, 0, "B", 0, 0, 0]],
            lines: ["A   ", "B   "])
        let wider = try makeRemoteScreenSnapshot(
            cols: 5, rows: 2,
            cells: [[0, 0, "A", 0, 0, 0], [1, 0, "B", 0, 0, 0]],
            lines: ["A    ", "B    "])
        let base = RemoteScreen.encodedRows(baseSnapshot, appearance: .standard)

        let widerRows = RemoteScreen.encodedRows(wider, appearance: .standard)
        let widerFrame = try XCTUnwrap(JSONSerialization.jsonObject(
            with: RemoteScreen.frame(widerRows, seq: 2, base: base, baseSeq: 1)) as? [String: Any])
        XCTAssertEqual(intValue(widerFrame["base"]), 0)
        XCTAssertNil(widerFrame["changed"])
        XCTAssertEqual(intValue(widerFrame["cols"]), 5)
        XCTAssertEqual((widerFrame["cells"] as? [[Any]])?.count, 2)

        var appearance = RenderAppearance.standard
        appearance.background = [1, 2, 3]
        let recolored = RemoteScreen.encodedRows(baseSnapshot, appearance: appearance)
        let colorFrame = try XCTUnwrap(JSONSerialization.jsonObject(
            with: RemoteScreen.frame(recolored, seq: 3, base: base, baseSeq: 2)) as? [String: Any])
        XCTAssertEqual(intValue(colorFrame["base"]), 0)
        XCTAssertNil(colorFrame["changed"])
        XCTAssertEqual(intValue(colorFrame["bg"]), 0x010203)
        XCTAssertEqual((colorFrame["cells"] as? [[Any]])?.count, 2)
    }

    func testRemoteScreenDeltaOverSixtyPercentFallsBackToFull() throws {
        let baseSnapshot = try makeRemoteScreenSnapshot(
            cols: 4, rows: 5,
            cells: [[0, 0, "A", 0, 0, 0], [1, 0, "B", 0, 0, 0], [2, 0, "C", 0, 0, 0],
                    [3, 0, "D", 0, 0, 0], [4, 0, "E", 0, 0, 0]],
            lines: ["A   ", "B   ", "C   ", "D   ", "E   "])
        let base = RemoteScreen.encodedRows(baseSnapshot, appearance: .standard)

        let majoritySnapshot = try makeRemoteScreenSnapshot(
            cols: 4, rows: 5,
            cells: [[0, 0, "1", 0, 0, 0], [1, 0, "2", 0, 0, 0], [2, 0, "3", 0, 0, 0],
                    [3, 0, "4", 0, 0, 0], [4, 0, "E", 0, 0, 0]],
            lines: ["1   ", "2   ", "3   ", "4   ", "E   "])
        let majority = RemoteScreen.encodedRows(majoritySnapshot, appearance: .standard)
        let full = try XCTUnwrap(JSONSerialization.jsonObject(
            with: RemoteScreen.frame(majority, seq: 2, base: base, baseSeq: 1)) as? [String: Any])
        XCTAssertEqual(intValue(full["base"]), 0)
        XCTAssertNil(full["changed"])
        XCTAssertEqual((full["cells"] as? [[Any]])?.count, 5)

        let sixtyPercentSnapshot = try makeRemoteScreenSnapshot(
            cols: 4, rows: 5,
            cells: [[0, 0, "1", 0, 0, 0], [1, 0, "2", 0, 0, 0], [2, 0, "3", 0, 0, 0],
                    [3, 0, "D", 0, 0, 0], [4, 0, "E", 0, 0, 0]],
            lines: ["1   ", "2   ", "3   ", "D   ", "E   "])
        let sixtyPercent = RemoteScreen.encodedRows(sixtyPercentSnapshot, appearance: .standard)
        let delta = try XCTUnwrap(JSONSerialization.jsonObject(
            with: RemoteScreen.frame(sixtyPercent, seq: 3, base: base, baseSeq: 1)) as? [String: Any])
        XCTAssertEqual(intValue(delta["base"]), 1)
        XCTAssertEqual(intArray(delta["changed"]), [0, 1, 2])
    }

    func testRemoteScreenMessageHelper() throws {
        let pong = try XCTUnwrap(JSONSerialization.jsonObject(with: RemoteScreen.message("pong")) as? [String: Any])
        XCTAssertEqual(pong["t"] as? String, "pong")
        let notice = try XCTUnwrap(JSONSerialization.jsonObject(with: RemoteScreen.message("notice", ["text": "An agent controls this terminal"])) as? [String: Any])
        XCTAssertEqual(notice["t"] as? String, "notice")
        XCTAssertEqual(notice["text"] as? String, "An agent controls this terminal")
        let forced = try XCTUnwrap(JSONSerialization.jsonObject(with: RemoteScreen.message("end", ["t": "evil", "reason": "closed"])) as? [String: Any])
        XCTAssertEqual(forced["t"] as? String, "end")
        XCTAssertEqual(forced["reason"] as? String, "closed")
    }

    // MARK: RemoteInputMapping

    func testRemoteInputMappingTranslatesArrowsInApplicationCursorMode() {
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[A", appCursor: true), "\u{1b}OA")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[B", appCursor: true), "\u{1b}OB")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[C", appCursor: true), "\u{1b}OC")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[D", appCursor: true), "\u{1b}OD")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[A", appCursor: false), "\u{1b}[A")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[A\u{1b}[B", appCursor: true), "\u{1b}[A\u{1b}[B")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}OA", appCursor: true), "\u{1b}OA")
        XCTAssertEqual(RemoteInputMapping.translate("x", appCursor: true), "x")
    }

    func testRemoteInputMappingTranslatesHomeAndEndInBothModes() {
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[H", appCursor: true), "\u{1b}OH")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[F", appCursor: true), "\u{1b}OF")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[H", appCursor: false), "\u{1b}[H")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[F", appCursor: false), "\u{1b}[F")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[5~", appCursor: true), "\u{1b}[5~")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}[6~", appCursor: true), "\u{1b}[6~")
    }

    func testRemoteInputMappingTranslatesAltModifiedSequencesInApplicationCursorMode() {
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}\u{1b}[A", appCursor: true), "\u{1b}\u{1b}OA")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}\u{1b}[B", appCursor: true), "\u{1b}\u{1b}OB")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}\u{1b}[C", appCursor: true), "\u{1b}\u{1b}OC")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}\u{1b}[D", appCursor: true), "\u{1b}\u{1b}OD")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}\u{1b}[H", appCursor: true), "\u{1b}\u{1b}OH")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}\u{1b}[F", appCursor: true), "\u{1b}\u{1b}OF")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}\u{1b}[A", appCursor: false), "\u{1b}\u{1b}[A")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}\u{1b}[H", appCursor: false), "\u{1b}\u{1b}[H")
        XCTAssertEqual(RemoteInputMapping.translate("\u{1b}\u{1b}[5~", appCursor: true), "\u{1b}\u{1b}[5~")
    }

    // MARK: CloudflaredLocator

    func testCloudflaredTunnelURLFromLogLines() {
        let line = "2026-12-21T07:00:00Z INF |  https://brave-cat-sun-moon.trycloudflare.com                                |"
        XCTAssertEqual(CloudflaredLocator.tunnelURL(in: line)?.absoluteString, "https://brave-cat-sun-moon.trycloudflare.com")
        let trailingSlash = "INF | https://brave-cat-sun-moon.trycloudflare.com/ |"
        XCTAssertEqual(CloudflaredLocator.tunnelURL(in: trailingSlash)?.absoluteString, "https://brave-cat-sun-moon.trycloudflare.com")
        let quoted = "url=\"https://abc123.trycloudflare.com\""
        XCTAssertEqual(CloudflaredLocator.tunnelURL(in: quoted)?.absoluteString, "https://abc123.trycloudflare.com")
        let two = "first https://api.trycloudflare.com then https://a-b.trycloudflare.com"
        XCTAssertEqual(CloudflaredLocator.tunnelURL(in: two)?.absoluteString, "https://a-b.trycloudflare.com")
    }

    func testCloudflaredTunnelURLRejectsLookalikes() {
        let rejected = [
            "https://api.trycloudflare.com",
            "https://x.trycloudflare.com.evil.com",
            "https://user@brave.trycloudflare.com",
            "https://brave.trycloudflare.com:8443",
            "https://brave.trycloudflare.com/path",
            "https://brave.trycloudflare.com/.",
            "https://brave.trycloudflare.com?x=1",
            "https://brave.trycloudflare.com#x",
            "https://-brave.trycloudflare.com",
            "https://brave-.trycloudflare.com",
            "https://a--b.trycloudflare.com",
            "https://Brave.trycloudflare.com",
            "xhttps://brave.trycloudflare.com",
            "https://example.com/brave.trycloudflare.com",
            "http://brave.trycloudflare.com"
        ]
        for line in rejected { XCTAssertNil(CloudflaredLocator.tunnelURL(in: line), line) }
    }

    func testCloudflaredCandidatesAndLocate() {
        let fixed = ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared"]
        XCTAssertEqual(CloudflaredLocator.candidates(pathEnvironment: nil, managedPath: nil), fixed)
        let candidates = CloudflaredLocator.candidates(pathEnvironment: "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin:/opt/homebrew/bin", managedPath: nil)
        XCTAssertEqual(candidates, fixed + ["/usr/bin/cloudflared", "/bin/cloudflared"])
        let relative = CloudflaredLocator.candidates(pathEnvironment: "relative/bin::/opt/custom/:/opt/custom", managedPath: nil)
        XCTAssertEqual(relative, fixed + ["/opt/custom/cloudflared"])

        let path = "/usr/bin:/opt/homebrew/bin"
        XCTAssertEqual(CloudflaredLocator.locate(pathEnvironment: path, isExecutable: { $0 == "/usr/bin/cloudflared" }),
                       "/usr/bin/cloudflared")
        XCTAssertEqual(CloudflaredLocator.locate(pathEnvironment: path, isExecutable: { $0.hasPrefix("/opt/homebrew") }),
                       "/opt/homebrew/bin/cloudflared")
        XCTAssertNil(CloudflaredLocator.locate(pathEnvironment: path, isExecutable: { _ in false }))
    }

    // MARK: Tunnel probe

    private func dohAddresses(_ json: String) -> [String] {
        RemoteTunnelProbe.parseAddresses(Data(json.utf8))
    }

    func testTunnelProbeParsesDoHAnswers() {
        let valid = """
        {"Status":0,"TC":false,"RD":true,"RA":true,"Answer":[{"name":"brave-cat.trycloudflare.com.","type":1,"TTL":300,"data":"104.16.1.2"}]}
        """
        XCTAssertEqual(dohAddresses(valid), ["104.16.1.2"])

        let cnameAndA = """
        {"Status":0,"Answer":[
          {"name":"brave-cat.trycloudflare.com.","type":5,"TTL":300,"data":"brave-cat.cdn.cloudflare.net."},
          {"name":"brave-cat.cdn.cloudflare.net.","type":1,"TTL":300,"data":"104.16.1.2"},
          {"name":"brave-cat.cdn.cloudflare.net.","type":1,"TTL":300,"data":"104.16.1.3"}
        ]}
        """
        XCTAssertEqual(dohAddresses(cnameAndA), ["104.16.1.2", "104.16.1.3"])

        let nxdomain = #"{"Status":3,"Answer":[{"name":"brave-cat.trycloudflare.com.","type":1,"TTL":60,"data":"104.16.1.2"}]}"#
        XCTAssertEqual(dohAddresses(nxdomain), [])
        XCTAssertEqual(dohAddresses(#"{"Status":"0","Answer":[{"type":1,"data":"104.16.1.2"}]}"#), [])

        XCTAssertEqual(dohAddresses("not json"), [])
        XCTAssertEqual(dohAddresses(#"{"Status":0,"Answer":["#), [])
        XCTAssertEqual(dohAddresses(#"{"Status":0,"Answer":[{"type":1,"data":"104.16.1.2"}]"#), [])

        let nonIPv4 = """
        {"Status":0,"Answer":[
          {"type":1,"data":"2001:db8::1"},
          {"type":1,"data":"999.1.1.1"},
          {"type":1,"data":"104.16.1"},
          {"type":1,"data":"not-an-ip"},
          {"type":1,"data":"010.16.1.2"},
          {"type":1,"data":"104.16.1.2"}
        ]}
        """
        XCTAssertEqual(dohAddresses(nonIPv4), ["104.16.1.2"])
        XCTAssertEqual(dohAddresses(#"{"Status":0,"Answer":[{"type":1,"data":"2001:db8::1"},{"type":1,"data":"not-an-ip"}]}"#), [])
        XCTAssertEqual(dohAddresses(#"{"Status":0,"Answer":[{"type":5,"data":"104.16.1.2"}]}"#), [])
        XCTAssertEqual(dohAddresses(#"{"Status":0,"Answer":[{"type":1,"data":"0.0.0.0"}]}"#), ["0.0.0.0"])
    }

    func testTunnelProbePollDelaySlowsAfterTheFirstMinute() {
        XCTAssertEqual(RemoteTunnelProbe.pollInterval, 2)
        XCTAssertEqual(RemoteTunnelProbe.slowPollInterval, 5)
        XCTAssertEqual(RemoteTunnelProbe.pollDelay(elapsed: 0), 2)
        XCTAssertEqual(RemoteTunnelProbe.pollDelay(elapsed: 59.9), 2)
        XCTAssertEqual(RemoteTunnelProbe.pollDelay(elapsed: 60), 5)
        XCTAssertEqual(RemoteTunnelProbe.pollDelay(elapsed: 899), 5)
    }

    func testTunnelProbeTriesNextAddressWithinOnePoll() {
        let lock = NSLock()
        var resolvedHosts: [String] = []
        var connectedAddresses: [String] = []
        let probe = RemoteTunnelProbe(
            nameServers: { _, completion in
                completion(nil)
                return {}
            },
            resolver: { host, _, completion in
                lock.lock()
                resolvedHosts.append(host)
                lock.unlock()
                completion(.answered(["192.0.2.1", "192.0.2.2"]))
                return {}
            },
            connector: { address, _, completion in
                lock.lock()
                connectedAddresses.append(address)
                lock.unlock()
                completion(address == "192.0.2.2")
                return {}
            })
        let finished = expectation(description: "reachable")
        var reachable: Bool?
        probe.waitUntilReachable(host: "probe-test.trycloudflare.com", timeout: 1.5) { result in
            reachable = result
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)
        lock.lock()
        let hosts = resolvedHosts
        let addresses = connectedAddresses
        lock.unlock()
        XCTAssertEqual(reachable, true)
        XCTAssertEqual(hosts, ["probe-test.trycloudflare.com"], "one poll is enough")
        XCTAssertEqual(addresses, ["192.0.2.1", "192.0.2.2"])
    }

    private final class ControlledResolver: @unchecked Sendable {
        private let lock = NSLock()
        private var completion: ((RemoteTunnelProbe.DohOutcome) -> Void)?
        private var cancels = 0
        private var hosts: [String] = []

        func resolver() -> RemoteTunnelProbe.DohResolver {
            { [self] host, _, completion in
                lock.lock()
                hosts.append(host)
                self.completion = completion
                lock.unlock()
                return { [self] in
                    lock.lock()
                    cancels += 1
                    lock.unlock()
                }
            }
        }

        var hostsAsked: [String] {
            lock.lock(); defer { lock.unlock() }
            return hosts
        }

        var cancelCount: Int {
            lock.lock(); defer { lock.unlock() }
            return cancels
        }

        func answer(_ outcome: RemoteTunnelProbe.DohOutcome) {
            lock.lock()
            let completion = self.completion
            lock.unlock()
            completion?(outcome)
        }
    }

    private final class AnswerLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [RemoteTunnelProbe.DohOutcome] = []

        func append(_ outcome: RemoteTunnelProbe.DohOutcome) {
            lock.lock()
            values.append(outcome)
            lock.unlock()
        }

        var all: [RemoteTunnelProbe.DohOutcome] {
            lock.lock(); defer { lock.unlock() }
            return values
        }
    }

    func testFirstOutcomeWaitsForSecondResolverWhenFirstIsEmpty() {
        let first = ControlledResolver(), second = ControlledResolver()
        let log = AnswerLog()
        let cancel = RemoteTunnelProbe.firstOutcome(of: [first.resolver(), second.resolver()])("probe.trycloudflare.com", "A") {
            log.append($0)
        }
        defer { cancel() }
        XCTAssertEqual(first.hostsAsked, ["probe.trycloudflare.com"])
        XCTAssertEqual(second.hostsAsked, ["probe.trycloudflare.com"])
        first.answer(.answered([]))
        XCTAssertEqual(log.all, [])
        second.answer(.answered(["104.16.1.2"]))
        XCTAssertEqual(log.all, [.answered(["104.16.1.2"])])
        XCTAssertEqual(first.cancelCount, 1)
    }

    func testFirstOutcomeCancelsOtherResolverWhenOneHasAddresses() {
        let first = ControlledResolver(), second = ControlledResolver()
        let log = AnswerLog()
        let cancel = RemoteTunnelProbe.firstOutcome(of: [first.resolver(), second.resolver()])("probe.trycloudflare.com", "A") {
            log.append($0)
        }
        defer { cancel() }
        first.answer(.answered(["104.16.1.2"]))
        XCTAssertEqual(log.all, [.answered(["104.16.1.2"])])
        XCTAssertEqual(second.cancelCount, 1)
        XCTAssertEqual(first.cancelCount, 0)
    }

    func testFirstOutcomeCompletesWithEmptyOnlyAfterBothAreEmpty() {
        let first = ControlledResolver(), second = ControlledResolver()
        let log = AnswerLog()
        let cancel = RemoteTunnelProbe.firstOutcome(of: [first.resolver(), second.resolver()])("probe.trycloudflare.com", "A") {
            log.append($0)
        }
        defer { cancel() }
        first.answer(.answered([]))
        XCTAssertEqual(log.all, [])
        second.answer(.answered([]))
        XCTAssertEqual(log.all, [.answered([])])
        first.answer(.answered([]))
        second.answer(.answered(["104.16.1.2"]))
        XCTAssertEqual(log.all, [.answered([])], "only one completion")
    }

    func testFirstOutcomeCancelCancelsBothAndSuppressesCompletion() {
        let first = ControlledResolver(), second = ControlledResolver()
        let log = AnswerLog()
        let cancel = RemoteTunnelProbe.firstOutcome(of: [first.resolver(), second.resolver()])("probe.trycloudflare.com", "A") {
            log.append($0)
        }
        cancel()
        XCTAssertEqual(first.cancelCount, 1)
        XCTAssertEqual(second.cancelCount, 1)
        first.answer(.answered(["104.16.1.2"]))
        second.answer(.answered(["104.16.1.3"]))
        XCTAssertEqual(log.all, [])
    }

    func testFirstOutcomeIgnoresDuplicateAndLateAnswers() {
        let first = ControlledResolver(), second = ControlledResolver()
        let log = AnswerLog()
        let cancel = RemoteTunnelProbe.firstOutcome(of: [first.resolver(), second.resolver()])("probe.trycloudflare.com", "A") {
            log.append($0)
        }
        defer { cancel() }
        first.answer(.answered(["104.16.1.2"]))
        first.answer(.answered(["104.16.1.9"]))
        second.answer(.answered(["104.16.1.3"]))
        XCTAssertEqual(log.all, [.answered(["104.16.1.2"])])
        XCTAssertEqual(second.cancelCount, 1)
    }

    func testFirstOutcomeIsThreadSafeUnderConcurrentAnswers() {
        for _ in 0..<20 {
            let first = ControlledResolver(), second = ControlledResolver()
            let log = AnswerLog()
            let cancel = RemoteTunnelProbe.firstOutcome(of: [first.resolver(), second.resolver()])("probe.trycloudflare.com", "A") {
                log.append($0)
            }
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async {
                first.answer(.answered(["104.16.1.2"]))
                group.leave()
            }
            group.enter()
            DispatchQueue.global().async {
                second.answer(.answered(["104.16.1.3"]))
                group.leave()
            }
            XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(log.all.count, 1)
            let answer = log.all.first
            XCTAssertTrue(answer == .answered(["104.16.1.2"]) || answer == .answered(["104.16.1.3"]))
            XCTAssertEqual(first.cancelCount + second.cancelCount, 1)
            cancel()
        }
    }

    func testParentZonesNeverIncludeTheTunnelHost() {
        XCTAssertEqual(RemoteTunnelProbe.parentZones(of: "abc.trycloudflare.com"), ["trycloudflare.com"])
        XCTAssertEqual(RemoteTunnelProbe.parentZones(of: "foo.bar.trycloudflare.com"),
                       ["bar.trycloudflare.com", "trycloudflare.com"])
        XCTAssertEqual(RemoteTunnelProbe.parentZones(of: "trycloudflare.com"), [])
    }

    func testAuthoritativePacketRequiresTheAABit() throws {
        let host = "abc.trycloudflare.com"
        let query = try XCTUnwrap(RemoteDNS.encodeQuery(id: 0x1234, host: host))
        var response = query
        response[2] = 0x84 // QR + AA
        response[3] = 0x00
        response[6] = 0
        response[7] = 1
        let answer = Data([0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04, 192, 0, 2, 1])
        response.append(answer)
        XCTAssertEqual(RemoteDNS.classify(response: response, id: 0x1234, host: host), .published(["192.0.2.1"]))

        var intercepted = response
        intercepted[2] = 0x80 // QR, no AA
        XCTAssertEqual(RemoteDNS.classify(response: intercepted, id: 0x1234, host: host), .rejected)

        var nxdomain = query
        nxdomain[2] = 0x84
        nxdomain[3] = 0x03
        XCTAssertEqual(RemoteDNS.classify(response: nxdomain, id: 0x1234, host: host), .notPublished)

        var nodata = query
        nodata[2] = 0x84
        nodata[3] = 0x00
        XCTAssertEqual(RemoteDNS.classify(response: nodata, id: 0x1234, host: host), .notPublished)

        var loop = response
        loop.append(contentsOf: [0xC0, UInt8(loop.count)]) // not used; replace answer pointer with a loop
        var looping = Data(query)
        looping[2] = 0x84
        looping[6] = 0
        looping[7] = 1
        let looped = Data([0xC0, 0x0C]) + Data([0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04, 1, 2, 3, 4])
        // Point the name at itself by patching the compression pointer after the header to a pointer that points at itself.
        var selfPointer = Data([0x00, 0x00, 0x84, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        selfPointer.append(contentsOf: [0xC0, 0x0C])
        XCTAssertNil(RemoteDNS.classify(response: selfPointer, id: 0, host: host))
        _ = looped

        var padded = Data([0xAB, 0xCD])
        padded.append(response)
        XCTAssertEqual(RemoteDNS.classify(response: padded.dropFirst(2), id: 0x1234, host: host), .published(["192.0.2.1"]))

        XCTAssertNil(RemoteDNS.classify(response: response.prefix(20), id: 0x1234, host: host))
        XCTAssertEqual(RemoteDNS.classify(response: response, id: 0x9999, host: host), .rejected)

        var truncated = response
        truncated[2] = 0x86 // QR + AA + TC
        XCTAssertEqual(RemoteDNS.classify(response: truncated, id: 0x1234, host: host), .rejected)

        var cname = query
        cname[2] = 0x84
        cname[7] = 2
        // CNAME to a name at the question, then an A record.
        cname.append(contentsOf: [0xC0, 0x0C, 0x00, 0x05, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x02, 0xC0, 0x0C])
        cname.append(contentsOf: [0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04, 192, 0, 2, 9])
        XCTAssertEqual(RemoteDNS.classify(response: cname, id: 0x1234, host: host), .published(["192.0.2.9"]))
    }

    func testProbeAsksAuthoritativeServersBeforePublicResolvers() {
        let askedZones = ProbeLog()
        let askedA = ProbeLog()
        let connected = ProbeLog()
        let progress = ProbeLog()
        let probe = RemoteTunnelProbe(
            nameServers: { zone, completion in
                askedZones.add(zone)
                completion(zone == "trycloudflare.com" ? ["ns.cloudflare.com"] : [])
                return {}
            },
            authoritative: { host, servers, completion in
                askedA.add(host + " " + servers.joined(separator: ","))
                completion(.notPublished)
                return {}
            },
            resolver: { host, _, completion in
                askedA.add("doh " + host)
                completion(.answered([]))
                return {}
            },
            connector: { address, _, completion in
                connected.add(address)
                completion(false)
                return {}
            })
        let finished = expectation(description: "timeout")
        probe.waitUntilReachable(host: "abc.trycloudflare.com", timeout: 0.4, progress: { progress.add($0 == .unpublished ? "unpublished" : "other") }) { reachable in
            XCTAssertFalse(reachable)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(askedZones.values.first, "trycloudflare.com")
        XCTAssertFalse(askedZones.values.contains("abc.trycloudflare.com"))
        XCTAssertTrue(askedA.values.contains("abc.trycloudflare.com ns.cloudflare.com"))
        XCTAssertFalse(askedA.values.contains { $0.hasPrefix("doh ") }, "notPublished does not ask public resolvers")
        XCTAssertEqual(connected.values, [])
        XCTAssertEqual(progress.values.first, "unpublished")
    }

    func testProbeUsesAuthoritativeAddressesWhenBothResolversAreUnreachable() {
        let connected = ProbeLog()
        let progress = ProbeLog()
        var polls = 0
        let probe = RemoteTunnelProbe(
            nameServers: { _, completion in
                completion(["ns.example.net"])
                return {}
            },
            authoritative: { _, _, completion in
                completion(.published(["192.0.2.9"]))
                return {}
            },
            resolver: { _, _, completion in
                polls += 1
                completion(.unreachable)
                return {}
            },
            connector: { address, _, completion in
                connected.add(address)
                completion(true)
                return {}
            })
        let finished = expectation(description: "ready")
        probe.waitUntilReachable(host: "tunnel.example.com", timeout: 2, progress: { wait in
            progress.add(String(describing: wait))
        }) { reachable in
            XCTAssertTrue(reachable)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(connected.values, ["192.0.2.9"])
        XCTAssertEqual(polls, 1)
        XCTAssertFalse(progress.values.contains("dnsUnreachable"))
    }

    func testProbeReportsDNSUnreachableWhenNothingAnswers() {
        let progress = ProbeLog()
        let probe = RemoteTunnelProbe(
            nameServers: { _, completion in
                completion(nil)
                return {}
            },
            resolver: { _, _, completion in
                completion(.unreachable)
                return {}
            },
            connector: { _, _, completion in
                completion(false)
                return {}
            })
        let finished = expectation(description: "timeout")
        probe.waitUntilReachable(host: "abc.trycloudflare.com", timeout: 0.3, progress: { wait in
            progress.add(String(describing: wait))
        }) { _ in finished.fulfill() }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(progress.values.first, "dnsUnreachable")
        XCTAssertEqual(Set(progress.values).count, 1, "progress is reported only when it changes")
    }

    func testProbeUsesSystemNameServersWhenDoHIsUnreachableFromTheStart() {
        let zones = ProbeLog()
        let connected = ProbeLog()
        let probe = RemoteTunnelProbe(
            systemNameServers: { zone, completion in
                zones.add(zone)
                completion(["ns.example.net"])
                return {}
            },
            authoritative: { _, servers, completion in
                XCTAssertEqual(servers, ["ns.example.net"])
                completion(.published(["192.0.2.9"]))
                return {}
            },
            resolver: { _, _, completion in
                completion(.unreachable)
                return {}
            },
            connector: { address, _, completion in
                connected.add(address)
                completion(true)
                return {}
            })
        let finished = expectation(description: "ready")
        probe.waitUntilReachable(host: "tunnel.example.com", timeout: 2) { reachable in
            XCTAssertTrue(reachable)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(zones.values, ["example.com"])
        XCTAssertEqual(connected.values, ["192.0.2.9"])
    }
}

private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ value: String) {
        lock.lock(); items.append(value); lock.unlock()
    }
    var values: [String] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

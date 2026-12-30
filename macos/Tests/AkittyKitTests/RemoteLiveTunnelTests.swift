import XCTest
@testable import AkittyKit

/// Drives a real Cloudflare quick tunnel. Opt-in only: it needs network access and a cloudflared
/// binary on PATH. Run with
/// `AKITTY_REMOTE_LIVE=1 AKITTY_REMOTE_ASSETS=<dir with index.html and remote.js> swift test --filter RemoteLiveTunnelTests`.
/// With `AKITTY_REMOTE_LIVE_DIR=<dir>` the test writes `url` and `code` files there and waits for a
/// browser (for example scripts/remote-live-browser.mjs) to pair, instead of pairing over URLSession.
/// The two-tunnel test runs two shares at once and always pairs over URLSession.
private struct LiveTimeout: Error, CustomStringConvertible {
    let what: String
    var description: String { "Timed out waiting for \(what)." }
}

@MainActor
final class RemoteLiveTunnelTests: XCTestCase {
    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    func testRealTunnelPairsStreamsHistoryPasteAndInput() async throws {
        let browserDirectory = environment["AKITTY_REMOTE_LIVE_DIR"].map { URL(fileURLWithPath: $0) }
        _ = try await exerciseRealTunnel(browserDirectory: browserDirectory)
    }

    func testTwoRealTunnelsRunAtOnce() async throws {
        async let first = exerciseRealTunnel(browserDirectory: nil)
        async let second = exerciseRealTunnel(browserDirectory: nil)
        let hosts = try await [first, second]
        XCTAssertNotNil(hosts[0])
        XCTAssertNotNil(hosts[1])
        XCTAssertNotEqual(hosts[0], hosts[1])
    }

    /// A tunnel that is not configured in the dashboard, on a host whose DNS record already points to it.
    /// Set `AKITTY_REMOTE_NAMED_HOST` and `AKITTY_REMOTE_NAMED_TOKEN_FILE`.
    func testNamedTunnelWithoutADashboardRouteIsReadyWithinItsLimit() async throws {
        guard let host = environment["AKITTY_REMOTE_NAMED_HOST"], let file = environment["AKITTY_REMOTE_NAMED_TOKEN_FILE"] else {
            throw XCTSkip("Set AKITTY_REMOTE_NAMED_HOST and AKITTY_REMOTE_NAMED_TOKEN_FILE to use your own tunnel.")
        }
        let named = RemoteNamedTunnel(hostname: host, readToken: { try String(contentsOfFile: file, encoding: .utf8) })
        let used = try await exerciseRealTunnel(browserDirectory: nil, named: named)
        XCTAssertEqual(used, host)
    }

    /// Runs one share over its own tunnel and returns the tunnel host.
    private func exerciseRealTunnel(browserDirectory: URL?, named: RemoteNamedTunnel? = nil) async throws -> String? {
        guard environment["AKITTY_REMOTE_LIVE"] == "1" else { throw XCTSkip("Set AKITTY_REMOTE_LIVE=1 to use a real Cloudflare tunnel.") }
        let assetDirectory = try XCTUnwrap(environment["AKITTY_REMOTE_ASSETS"], "AKITTY_REMOTE_ASSETS is required")
        let assets = [
            "index.html": try Data(contentsOf: URL(fileURLWithPath: assetDirectory).appendingPathComponent("index.html")),
            "remote.js": try Data(contentsOf: URL(fileURLWithPath: assetDirectory).appendingPathComponent("remote.js"))
        ]
        var inputs: [String] = []
        var pastes: [String] = []
        var historyCalls = 0
        let session = RemoteShareSession(tunnel: CloudflaredTunnel(named: named), assets: { assets[$0] }, input: { text, paste in
            if paste { pastes.append(text) } else { inputs.append(text) }
            return .sent
        }, history: {
            historyCalls += 1
            return "HISTORY-LINE-1\nLIVE-OK from the Mac"
        }, route: named.map { .named($0.hostname) } ?? .temporary)
        defer { session.stop() }
        let started = Date()
        session.onWaitProblem = { [weak session] in
            print("live: \(Int(Date().timeIntervalSince(started))) s, waiting because \(String(describing: session?.waitProblem))")
        }
        session.start()

        let qrURL = try await waitFor(timeout: 920, "tunnel URL") { () -> URL? in
            if case .failed(let message) = session.state { XCTFail(message); return URL(string: "about:blank") }
            if case .waitingForScan(let url) = session.state { return url }
            return nil
        }
        guard qrURL.scheme == "https" else { return nil }
        print(String(format: "live: QR code after %.1f s", Date().timeIntervalSince(started)))
        let host = try XCTUnwrap(qrURL.host)
        let origin = "https://\(host)"
        // No extra wait: the session shows the QR only once the address answers, so a scan right
        // away must work. Waiting here would hide a negative-DNS-cache regression.

        let code: String
        var socket: URLSessionWebSocketTask?
        var channel: RemoteSecureChannel?
        if let browserDirectory {
            try qrURL.absoluteString.write(to: browserDirectory.appendingPathComponent("url"), atomically: true, encoding: .utf8)
            code = try await waitFor(timeout: 120, "browser pairing") { () -> String? in
                if case .awaitingApproval(let code) = session.state { return code }
                return nil
            }
            try code.write(to: browserDirectory.appendingPathComponent("code"), atomically: true, encoding: .utf8)
        } else {
            let token = try XCTUnwrap(qrURL.fragment)
            var pair = URLRequest(url: URL(string: origin + "/pair")!)
            pair.httpMethod = "POST"
            pair.setValue("application/json", forHTTPHeaderField: "Content-Type")
            pair.setValue(origin, forHTTPHeaderField: "Origin")
            pair.httpBody = try JSONSerialization.data(withJSONObject: ["token": try RemoteTestPhone.pairingToken(token)])
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = HTTPCookieStorage()
            let urlSession = URLSession(configuration: configuration)
            let (body, response) = try await urlSession.data(for: pair)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let paired = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let ticket = try XCTUnwrap(paired["ticket"] as? String)
            code = try XCTUnwrap(paired["code"] as? String)
            let cookie = try XCTUnwrap(HTTPCookie.cookies(withResponseHeaderFields:
                (response as? HTTPURLResponse)?.allHeaderFields as? [String: String] ?? [:], for: URL(string: origin)!).first)
            XCTAssertEqual(cookie.name, RemotePairing.cookieName)
            XCTAssertTrue(cookie.isSecure)
            XCTAssertTrue(cookie.isHTTPOnly)

            var upgrade = URLRequest(url: URL(string: "wss://\(host)/ws")!)
            upgrade.setValue(origin, forHTTPHeaderField: "Origin")
            upgrade.setValue("\(cookie.name)=\(cookie.value)", forHTTPHeaderField: "Cookie")
            let task = urlSession.webSocketTask(with: upgrade)
            task.resume()
            socket = task
            let nonce = RemoteTestPhone.makeNonce()
            try await task.send(.string(String(decoding: RemoteTestPhone.keyMessage(nonce: nonce), as: UTF8.self)))
            guard case .string(let reply) = try await task.receive() else { XCTFail("expected the Mac's nonce"); return nil }
            channel = try RemoteTestPhone.channel(fragment: token, phoneNonce: nonce, reply: Data(reply.utf8))
            try await send(#"{"t":"hello","ticket":"\#(ticket)","v":2}"#, on: task, channel)
            let pending = try await receiveJSON(task, channel)
            XCTAssertEqual(pending["t"] as? String, "pending")
            XCTAssertEqual(pending["code"] as? String, code)
        }
        guard case .awaitingApproval(let shown) = session.state else {
            XCTFail("expected approval, got \(session.state)")
            return nil
        }
        XCTAssertEqual(shown, code)

        session.updateScreen(try liveSnapshot("LIVE-OK from the Mac"), appearance: .standard)
        session.allow()

        if let socket {
            // The resume token and the pane list arrive before the first screen.
            var frame = try await receiveJSON(socket, channel)
            for _ in 0..<8 where frame["t"] as? String != "screen" { frame = try await receiveJSON(socket, channel) }
            XCTAssertEqual(frame["t"] as? String, "screen")
            let text = ((frame["cells"] as? [[Any]]) ?? []).compactMap { $0[2] as? String }.joined()
            XCTAssertTrue(text.contains("LIVE-OK"), text)
            try await send(#"{"t":"ack","seq":\#((frame["seq"] as? NSNumber)?.intValue ?? 0)}"#, on: socket, channel)
            try await send(#"{"t":"history"}"#, on: socket, channel)
            var historyText: String?
            while historyText == nil {
                let message = try await receiveJSON(socket, channel)
                switch message["t"] as? String {
                case "history":
                    historyText = message["text"] as? String
                case "screen":
                    try await send(#"{"t":"ack","seq":\#((message["seq"] as? NSNumber)?.intValue ?? 0)}"#, on: socket, channel)
                default:
                    break
                }
            }
            XCTAssertTrue(historyText?.contains("HISTORY-LINE-1") ?? false, historyText ?? "nil")
            try await send(#"{"t":"paste","data":"pasted-from-phone"}"#, on: socket, channel)
            try await send(#"{"t":"input","data":"echo phone\r"}"#, on: socket, channel)
        }
        _ = try await waitFor(timeout: browserDirectory == nil ? 20 : 120, "phone history, paste and input") { () -> Bool? in
            historyCalls >= 1 && pastes.contains("pasted-from-phone") && inputs.joined().contains("echo phone") ? true : nil
        }
        session.stop()
        if let socket {
            let end = try await receiveJSON(socket, channel)
            XCTAssertEqual(end["t"] as? String, "end")
            XCTAssertEqual(end["reason"] as? String, "stopped")
        }
        if let browserDirectory {
            try "stopped".write(to: browserDirectory.appendingPathComponent("stopped"), atomically: true, encoding: .utf8)
        }
        return host
    }

    private func waitFor<T>(timeout: TimeInterval, _ what: String, _ check: () -> T?) async throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let value = check() { return value }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw LiveTimeout(what: what)
    }

    private func send(_ text: String, on task: URLSessionWebSocketTask, _ channel: RemoteSecureChannel?) async throws {
        try await task.send(.data(try XCTUnwrap(channel?.seal(Data(text.utf8)))))
    }

    private func receiveJSON(_ task: URLSessionWebSocketTask, _ channel: RemoteSecureChannel?) async throws -> [String: Any] {
        while true {
            let message = try await task.receive()
            guard case .data(let sealed) = message, let plain = channel?.open(sealed),
                  let object = try JSONSerialization.jsonObject(with: plain) as? [String: Any] else { continue }
            if object["t"] as? String == "pong" { continue }
            return object
        }
    }

    private func liveSnapshot(_ text: String) throws -> Snapshot {
        let cells = text.enumerated().map { index, character in
            [0, index, String(character), 0xdae2ef, 0x080a0d, 0] as [Any]
        }
        let object: [String: Any] = [
            "changed": true, "revision": 1, "cols": 40, "rows": 4, "title": "live",
            "cells": cells, "lines": [text.padding(toLength: 40, withPad: " ", startingAt: 0), "", "", ""].map {
                $0.padding(toLength: 40, withPad: " ", startingAt: 0)
            },
            "cursor": ["row": 1, "col": 0, "visible": true],
            "bracketed_paste": false, "app_cursor": false, "mouse_mode": false, "mouse_sgr": false,
            "mouse_drag": false, "mouse_motion": false, "focus_reporting": false, "alternate": false,
            "offset": 0, "history": 0, "clipboard": [], "exited": false
        ]
        return try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

extension RemoteLiveTunnelTests {
    /// Both DNS services the readiness probe asks must answer for a name that exists, so that
    /// either one alone is enough when the other is blocked. Needs the network.
    func testBothDNSServicesResolveAPublishedName() async throws {
        guard ProcessInfo.processInfo.environment["AKITTY_REMOTE_LIVE"] == "1" else {
            throw XCTSkip("Set AKITTY_REMOTE_LIVE=1 to use the network.")
        }
        for url in ["https://1.1.1.1/dns-query?name=cloudflare.com&type=A",
                    "https://dns.google/resolve?name=cloudflare.com&type=A"] {
            var request = URLRequest(url: try XCTUnwrap(URL(string: url)))
            request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, url)
            XCTAssertFalse(RemoteTunnelProbe.parseAddresses(data).isEmpty, url)
        }
    }

    /// With both DNS-over-HTTPS services blocked, the Mac's resolver still names the zone's servers
    /// and those servers still give the address. Needs the network, but no tunnel.
    func testProbeFindsAnAddressWithoutDNSOverHTTPS() async throws {
        guard ProcessInfo.processInfo.environment["AKITTY_REMOTE_LIVE"] == "1" else {
            throw XCTSkip("Set AKITTY_REMOTE_LIVE=1 to use the network.")
        }
        let blocked: RemoteTunnelProbe.DohResolver = { _, _, completion in completion(.unreachable); return {} }
        let connected = expectation(description: "address")
        connected.assertForOverFulfill = false
        let probe = RemoteTunnelProbe(nameServers: RemoteTunnelProbe.discoveringNameServers(
                                          doh: blocked, system: RemoteTunnelProbe.querySystemNameServers),
                                      resolver: blocked,
                                      connector: { address, _, completion in
                                          XCTAssertTrue(RemoteTunnelProbe.isIPv4DottedQuad(address))
                                          connected.fulfill()
                                          completion(true)
                                          return {}
                                      })
        let reachable = await withCheckedContinuation { continuation in
            probe.waitUntilReachable(host: "www.cloudflare.com", timeout: 20) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(reachable)
        await fulfillment(of: [connected], timeout: 1)
    }
}

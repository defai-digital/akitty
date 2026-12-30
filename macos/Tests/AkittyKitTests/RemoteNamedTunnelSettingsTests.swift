import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import AkittyKit

private final class InMemoryTunnelTokenStore: RemoteTunnelTokenStore, @unchecked Sendable {
    private struct Missing: Error {}
    private let lock = NSLock()
    private var stored: String?
    private var readCalls = 0

    init(token: String? = nil) { stored = token }

    var token: String? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    var readCount: Int {
        lock.lock(); defer { lock.unlock() }
        return readCalls
    }

    func read() throws -> String {
        lock.lock(); defer { lock.unlock() }
        readCalls += 1
        guard let stored else { throw Missing() }
        return stored
    }

    func write(_ token: String) throws {
        lock.lock(); defer { lock.unlock() }
        stored = token
    }

    func remove() throws {
        lock.lock(); defer { lock.unlock() }
        stored = nil
    }
}

private struct AXNode {
    let role: String
    let identifier: String
    let label: String
    let value: String
    let placeholder: String
    let help: String
    let enabled: Bool?
}

private enum NamedTunnelAX {
    /// Reads this process's own tree, which AppKit answers on the calling thread. SwiftUI's nested
    /// label lookups overflow the small stack of a background task and race with layout there.
    @MainActor static func nodes(window title: String) -> [AXNode]? {
        let app = AXUIElementCreateApplication(getpid())
        AXUIElementSetMessagingTimeout(app, 5)
        func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
            var value: AnyObject?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        let windows = (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [])
            + (attribute(app, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        guard let window = windows.first(where: { attribute($0, kAXTitleAttribute) as? String == title }) else { return nil }
        var result: [AXNode] = []
        func visit(_ element: AXUIElement, depth: Int) {
            guard depth < 40, result.count < 2000 else { return }
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            if role == kAXScrollBarRole as String { return }
            let label = [kAXDescriptionAttribute, kAXTitleAttribute].compactMap { attribute(element, $0) as? String }.first { !$0.isEmpty } ?? ""
            result.append(AXNode(role: role,
                                 identifier: attribute(element, "AXIdentifier") as? String ?? "",
                                 label: label,
                                 value: attribute(element, kAXValueAttribute).map { "\($0)" } ?? "",
                                 placeholder: attribute(element, "AXPlaceholderValue").map { "\($0)" } ?? "",
                                 help: attribute(element, kAXHelpAttribute) as? String ?? "",
                                 enabled: attribute(element, kAXEnabledAttribute) as? Bool))
            for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                visit(child, depth: depth + 1)
            }
        }
        visit(window, depth: 0)
        return result
    }
}

@MainActor final class RemoteNamedTunnelSettingsTests: XCTestCase {
    private let token = "eyJhIjoiYWNjb3VudCIsInQiOiJ0dW5uZWwtaWQiLCJzIjoiVE9LRU5fU0VDUkVUX01VU1RfTk9UX0FQUEVBUl83RjNBIn0="
    private let secret = "TOKEN_SECRET_MUST_NOT_APPEAR_7F3A"

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "akitty-named-tunnel-" + UUID().uuidString
        return (try XCTUnwrap(UserDefaults(suiteName: suite)), suite)
    }

    private func makeManager(installed: Bool = false) -> CloudflaredManager {
        CloudflaredManager(pathEnvironment: { nil },
                           managedPath: "/tmp/akitty-named-tunnel-\(UUID().uuidString)/cloudflared/1/cloudflared",
                           isExecutable: { installed && $0 == "/opt/homebrew/bin/cloudflared" },
                           versionReader: { _, completion in completion(nil) },
                           pathsInUse: { [] })
    }

    private func hostedNodes(_ view: RemoteControlSettingsView,
                             until condition: @escaping ([AXNode]) -> Bool) async throws -> [AXNode] {
        guard AXIsProcessTrusted() else {
            throw XCTSkip("Needs the Accessibility permission (System Settings → Privacy & Security → Accessibility) for the app running the tests")
        }
        _ = NSApplication.shared
        let previousPolicy = NSApplication.shared.activationPolicy()
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.finishLaunching()
        defer { NSApplication.shared.setActivationPolicy(previousPolicy) }
        let title = "Named tunnel test \(UUID().uuidString.prefix(6))"
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 1000),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        defer { window.close() }
        var nodes: [AXNode] = []
        for _ in 0..<40 {
            nodes = NamedTunnelAX.nodes(window: title) ?? []
            if condition(nodes) { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return nodes
    }

    private func spoken(_ nodes: [AXNode]) -> String {
        nodes.map { "\($0.role) \($0.identifier) \($0.label) \($0.value) \($0.placeholder) \($0.help)" }
            .joined(separator: "\n")
    }

    @MainActor func testNotSetUpShowsSetupFields() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryTunnelTokenStore()
        let named = RemoteNamedTunnelSettings(defaults: defaults, store: store)
        XCTAssertNil(named.hostname)
        XCTAssertNil(named.tunnel)
        let nodes = try await hostedNodes(RemoteControlSettingsView(manager: makeManager(), named: named)) { nodes in
            nodes.contains { $0.identifier == "remote-control-named-setup" }
        }
        let tree = spoken(nodes)
        XCTAssertTrue(nodes.contains { $0.identifier == "remote-control-named-setup" }, tree)
        XCTAssertTrue(nodes.contains { $0.identifier == "remote-control-named-manual" }, tree)
        XCTAssertTrue(tree.contains("Install cloudflared below"), tree)
        XCTAssertTrue(nodes.contains { $0.identifier == "remote-control-download" }, tree)
        XCTAssertFalse(nodes.contains { $0.identifier == "remote-control-named-change" }, tree)
        XCTAssertFalse(nodes.contains { $0.identifier == "remote-control-named-remove" }, tree)
        XCTAssertEqual(store.readCount, 0, "the view never reads the token")
    }

    @MainActor func testAnInstalledCloudflaredNeedsNoDownloadButton() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let named = RemoteNamedTunnelSettings(defaults: defaults, store: InMemoryTunnelTokenStore())
        let nodes = try await hostedNodes(RemoteControlSettingsView(manager: makeManager(installed: true), named: named)) { nodes in
            nodes.contains { $0.identifier == "remote-control-details" }
        }
        let tree = spoken(nodes)
        XCTAssertTrue(tree.contains("Homebrew"), tree)
        XCTAssertTrue(tree.contains("Sign in to Cloudflare in your browser"), tree)
        XCTAssertFalse(nodes.contains { $0.identifier == "remote-control-download" }, tree)
        XCTAssertFalse(nodes.contains { $0.identifier == "remote-control-brew-command" }, tree)
    }

    @MainActor func testSetUpShowsSavedAddressAndChangeControls() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryTunnelTokenStore()
        let named = RemoteNamedTunnelSettings(defaults: defaults, store: store)
        try named.save(hostname: "terminal.example.com", token: token)
        XCTAssertEqual(named.hostname, "terminal.example.com")
        XCTAssertEqual(store.token, token)
        let nodes = try await hostedNodes(RemoteControlSettingsView(manager: makeManager(), named: named)) { nodes in
            nodes.contains { $0.identifier == "remote-control-named-address" }
        }
        let tree = spoken(nodes)
        XCTAssertTrue(nodes.contains { $0.identifier == "remote-control-named-address" }, tree)
        XCTAssertTrue(tree.contains("terminal.example.com"), tree)
        XCTAssertTrue(nodes.contains { $0.identifier == "remote-control-named-change" }, tree)
        XCTAssertTrue(nodes.contains { $0.identifier == "remote-control-named-remove" }, tree)
        XCTAssertFalse(nodes.contains { $0.identifier == "remote-control-named-service" }, tree)
        XCTAssertTrue(tree.contains("Temporary address"), "the default address stays one click away: \(tree)")
        XCTAssertFalse(nodes.contains { $0.identifier == "remote-control-named-host" }, tree)
        XCTAssertEqual(store.readCount, 0, "the view never reads the token")
    }

    @MainActor func testChoosingTheTemporaryAddressKeepsTheSavedOne() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryTunnelTokenStore()
        let named = RemoteNamedTunnelSettings(defaults: defaults, store: store)
        try named.save(hostname: "terminal.example.com", token: token)
        XCTAssertEqual(named.tunnel?.isDefault, true)
        named.usesOwnAddress = false
        let reloaded = RemoteNamedTunnelSettings(defaults: defaults, store: store)
        XCTAssertEqual(reloaded.hostname, "terminal.example.com")
        XCTAssertEqual(reloaded.tunnel?.isDefault, false)
        try reloaded.save(hostname: "phone.example.com", token: "")
        XCTAssertFalse(reloaded.usesOwnAddress, "correcting the host name keeps the choice")
        try reloaded.remove()
        try reloaded.save(hostname: "phone.example.com", token: token)
        XCTAssertTrue(reloaded.usesOwnAddress, "setting up an address uses it")
    }

    @MainActor func testSavedTokenNeverAppearsInAccessibilityTree() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryTunnelTokenStore()
        let named = RemoteNamedTunnelSettings(defaults: defaults, store: store)
        try named.save(hostname: "terminal.example.com", token: token)
        let nodes = try await hostedNodes(RemoteControlSettingsView(manager: makeManager(), named: named)) { nodes in
            nodes.contains { $0.identifier == "remote-control-named-address" }
        }
        let tree = spoken(nodes)
        XCTAssertFalse(tree.contains(token), "the saved token must not be exposed: \(tree)")
        XCTAssertFalse(tree.contains(secret), "the decoded token must not be exposed: \(tree)")
        XCTAssertEqual(store.readCount, 0, "the view never reads the token")
    }
}

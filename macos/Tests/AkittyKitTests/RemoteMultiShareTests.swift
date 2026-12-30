import XCTest
import AppKit
import Darwin
@testable import AkittyKit

/// A tunnel that never becomes ready unless it was created with a start error, so a share stays
/// active without launching or contacting anything.
private final class FakeTunnel: RemoteTunnel {
    var starts = 0
    var stops = 0
    var terminationStops = 0
    private(set) var port: UInt16?
    private let startError: RemoteTunnelError?
    var onTerminationStop: (() -> Void)?

    init(startError: RemoteTunnelError? = nil) {
        self.startError = startError
    }

    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (RemoteTunnelError) -> Void) {
        starts += 1
        self.port = port
        if let startError { ready(.failure(startError)) }
    }

    func stop() { stops += 1 }

    func stopForTermination() {
        terminationStops += 1
        onTerminationStop?()
    }
}

/// One tunnel per share, in the order the shares are created.
private final class TunnelSupply {
    private var remaining: [FakeTunnel]

    init(_ tunnels: [FakeTunnel] = []) {
        remaining = tunnels
    }

    func next() -> FakeTunnel {
        remaining.isEmpty ? FakeTunnel() : remaining.removeFirst()
    }
}

/// Verifies that two tunnels enter stopForTermination at the same time.
private final class ParallelProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private var arrivals = 0
    private var active = 0
    private var peakActive = 0
    private var succeeded = 0

    func arriveAndWait(timeout: TimeInterval = 2) -> Bool {
        condition.lock()
        arrivals += 1
        active += 1
        peakActive = max(peakActive, active)
        if arrivals >= 2 { condition.broadcast() }
        let deadline = Date().addingTimeInterval(timeout)
        while arrivals < 2, Date() < deadline {
            if !condition.wait(until: deadline) { break }
        }
        let met = arrivals >= 2
        if met { succeeded += 1 }
        active -= 1
        condition.broadcast()
        condition.unlock()
        return met
    }

    var peak: Int {
        condition.lock(); defer { condition.unlock() }
        return peakActive
    }

    var successCount: Int {
        condition.lock(); defer { condition.unlock() }
        return succeeded
    }
}

@MainActor
final class RemoteMultiShareTests: XCTestCase {
    private func waitUntil(_ condition: @MainActor () -> Bool, timeout: TimeInterval = 5) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Some CI and agent sandboxes deny loopback binds; skip rather than report a false failure.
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

    private func makeTerminals(_ count: Int) throws -> [TerminalView] {
        try (0..<count).map { _ in try TerminalView(headless: true, forceSoftware: true) }
    }

    private func makeController(candidates: @escaping () -> [TerminalView],
                                supply: TunnelSupply,
                                namedTunnel: @escaping () -> RemoteNamedTunnel? = { nil },
                                makeNamedTunnel: @escaping (RemoteNamedTunnel) -> any RemoteTunnel = { _ in FakeTunnel() },
                                cloudflared: CloudflaredManager? = nil,
                                assets: @escaping (String) -> Data? = { _ in Data("test".utf8) }) -> RemoteControlController {
        RemoteControlController(candidates: candidates,
                                makeTunnel: { supply.next() },
                                namedTunnel: namedTunnel,
                                makeNamedTunnel: makeNamedTunnel,
                                assets: assets,
                                cloudflared: cloudflared)
    }

    private func namedTunnel(_ hostname: String = "terminal.example.com") -> RemoteNamedTunnel {
        // Any port: an AkiTTY in use on this Mac can hold the fixed one.
        RemoteNamedTunnel(hostname: hostname, readToken: { "token" }, usesAnyPort: true)
    }

    /// Whether another process, such as an AkiTTY that is sharing, holds the dashboard tunnel's port.
    private func servicePortIsBusy() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = RemoteNamedTunnel.servicePort.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    @MainActor func testADashboardTunnelUsesTheFixedPortAndACreatedOneDoesNot() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminals = try makeTerminals(1)
        defer { terminals.forEach { $0.shutdown() } }
        var named = namedTunnel()
        func port() async throws -> UInt16 {
            let tunnel = FakeTunnel()
            let controller = makeController(candidates: { terminals }, supply: TunnelSupply(), namedTunnel: { named },
                                            makeNamedTunnel: { _ in tunnel })
            defer { controller.stop() }
            controller.start(for: terminals[0], anchor: nil)
            await waitUntil { tunnel.starts == 1 }
            return try XCTUnwrap(tunnel.port)
        }
        let created = try await port()
        XCTAssertNotEqual(created, RemoteNamedTunnel.servicePort)
        named.usesAnyPort = false
        try XCTSkipIf(servicePortIsBusy(), "Port \(RemoteNamedTunnel.servicePort) is in use on this Mac.")
        let dashboard = try await port()
        XCTAssertEqual(dashboard, RemoteNamedTunnel.servicePort)
    }

    private func allSubviews(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(allSubviews)
    }

    private func buttons(in panel: RemoteControlPanel) -> [NSButton] {
        guard let content = panel.contentView else { return [] }
        return allSubviews(content).compactMap { $0 as? NSButton }
    }

    private func button(titled title: String, in panel: RemoteControlPanel) -> NSButton? {
        buttons(in: panel).first { $0.title == title }
    }

    private func qrLabel(in panel: RemoteControlPanel) -> String? {
        guard let content = panel.contentView else { return nil }
        return allSubviews(content).compactMap { $0 as? NSImageView }.first?.accessibilityLabel()
    }

    private func visiblePanel(number: Int?) -> RemoteControlPanel? {
        NSApp.windows.compactMap { $0 as? RemoteControlPanel }
            .last { $0.isVisible && $0.phoneNumber == number }
    }

    // MARK: Separate shares

    @MainActor func testTwoSharesHaveSeparateSessionsAndStoppingOneLeavesTheOtherActive() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        let firstTunnel = FakeTunnel(), secondTunnel = FakeTunnel()
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply([firstTunnel, secondTunnel]))
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        XCTAssertEqual(controller.shares.count, 1)
        let first = controller.shares[0]
        XCTAssertEqual(first.number, 1)
        XCTAssertTrue(controller.isSharing(terminals[0]))
        XCTAssertFalse(controller.canStartAnother(terminals[0]))
        XCTAssertTrue(controller.canStartAnother(terminals[1]))

        controller.startAnother(for: terminals[1], anchor: nil)
        XCTAssertEqual(controller.shares.map(\.number), [1, 2])
        XCTAssertEqual(controller.activeShares.count, 2)
        XCTAssertEqual(controller.sharedPaneCount, 2)
        let second = controller.shares[1]
        XCTAssertTrue(first !== second)
        XCTAssertTrue(controller.share(for: terminals[0]) === first)
        XCTAssertTrue(controller.share(for: terminals[1]) === second)
        XCTAssertTrue(controller.isActive)
        XCTAssertTrue(first.tunnel === firstTunnel)
        XCTAssertTrue(second.tunnel === secondTunnel)
        XCTAssertTrue(firstTunnel !== secondTunnel)

        controller.stop(first)
        XCTAssertFalse(first.isActive)
        XCTAssertTrue(second.isActive)
        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(controller.shares.count, 1)
        XCTAssertTrue(controller.shares[0] === second)
        XCTAssertNil(controller.share(for: terminals[0]))
        XCTAssertTrue(controller.share(for: terminals[1]) === second)
        XCTAssertFalse(controller.isSharing(terminals[0]))
        XCTAssertTrue(controller.isSharing(terminals[1]))
        XCTAssertEqual(firstTunnel.stops, 1)
        XCTAssertEqual(secondTunnel.stops, 0)
        XCTAssertEqual(firstTunnel.terminationStops, 0)

        // Stopping a share that is no longer listed is a no-op.
        controller.stop(first)
        XCTAssertEqual(firstTunnel.stops, 1)
        XCTAssertEqual(controller.shares.count, 1)
    }

    @MainActor func testSamePaneCannotBeSharedTwice() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply())
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        XCTAssertEqual(controller.shares.count, 1)
        let first = controller.shares[0]
        XCTAssertFalse(controller.canStartAnother(terminals[0]))
        controller.startAnother(for: terminals[0], anchor: nil)
        XCTAssertEqual(controller.shares.count, 1)
        XCTAssertTrue(controller.shares[0] === first)

        controller.startAnother(for: terminals[1], anchor: nil)
        XCTAssertEqual(controller.shares.count, 2)
        let second = controller.shares[1]
        XCTAssertFalse(controller.canAdd(terminals[0], to: second))
        controller.add(terminals[0], to: second, anchor: nil)
        XCTAssertEqual(second.paneCount, 1)
        XCTAssertTrue(controller.share(for: terminals[0]) === first)
        XCTAssertFalse(second.contains(terminals[0]))

        // Starting from an already shared pane only shows the panels.
        controller.start(for: terminals[0], anchor: nil)
        XCTAssertEqual(controller.shares.count, 2)
        XCTAssertTrue(controller.share(for: terminals[0]) === first)
    }

    @MainActor func testFifthShareIsRefused() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(5)
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply())
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        for index in 1..<4 {
            XCTAssertTrue(controller.canStartAnother(terminals[index]))
            controller.startAnother(for: terminals[index], anchor: nil)
        }
        XCTAssertEqual(controller.shares.count, 4)
        XCTAssertEqual(controller.activeShares.count, 4)
        XCTAssertEqual(controller.shares.map(\.number), [1, 2, 3, 4])
        XCTAssertFalse(controller.canStartAnother(terminals[4]))

        controller.startAnother(for: terminals[4], anchor: nil)
        XCTAssertEqual(controller.shares.count, 4)
        XCTAssertNil(controller.share(for: terminals[4]))
        XCTAssertFalse(controller.isSharing(terminals[4]))

        controller.start(for: terminals[4], anchor: nil)
        XCTAssertEqual(controller.shares.count, 4)
        XCTAssertNil(controller.share(for: terminals[4]))
    }

    @MainActor func testPaneShutdownEndsOnlyItsShare() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        let firstTunnel = FakeTunnel(), secondTunnel = FakeTunnel()
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply([firstTunnel, secondTunnel]))
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        controller.startAnother(for: terminals[1], anchor: nil)
        let first = controller.shares[0], second = controller.shares[1]
        XCTAssertTrue(first.tunnel === firstTunnel)
        XCTAssertTrue(second.tunnel === secondTunnel)

        terminals[0].shutdown()
        XCTAssertEqual(controller.shares.count, 1)
        XCTAssertFalse(first.isActive)
        XCTAssertTrue(second.isActive)
        XCTAssertTrue(controller.isActive)
        XCTAssertNil(controller.share(for: terminals[0]))
        XCTAssertTrue(controller.share(for: terminals[1]) === second)
        XCTAssertEqual(firstTunnel.stops, 1)
        XCTAssertEqual(secondTunnel.stops, 0)
    }

    // MARK: Failed shares and pane ownership

    @MainActor func testStartingAnotherPanePreservesRetryWhenNoShareIsActive() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        var available = false
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply(),
                                        assets: { _ in available ? Data("test".utf8) : nil })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        let failed = try XCTUnwrap(controller.shares.first)
        XCTAssertTrue(failed.isFailed)
        available = true
        controller.start(for: terminals[1], anchor: nil)
        XCTAssertTrue(controller.isSharing(terminals[1]))
        XCTAssertTrue(failed.isPanelVisible)
        let panel = try XCTUnwrap(visiblePanel(number: failed.number))
        try XCTUnwrap(button(titled: "Retry", in: panel)).performClick(nil)
        XCTAssertTrue(controller.share(for: terminals[0]) === failed)
        XCTAssertEqual(controller.activeShares.count, 2)
    }

    @MainActor func testReclaimingAFailedPaneAtCapacityPreservesUnrelatedRetry() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(4)
        var available = true
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply(),
                                        assets: { _ in available ? Data("test".utf8) : nil })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        available = false
        controller.startAnother(for: terminals[1], anchor: nil)
        let unrelated = try XCTUnwrap(controller.shares.last)
        controller.startAnother(for: terminals[2], anchor: nil)
        available = true
        controller.startAnother(for: terminals[3], anchor: nil)
        XCTAssertEqual(controller.shares.count, 4)
        controller.startAnother(for: terminals[2], anchor: nil)
        XCTAssertTrue(unrelated.isFailed && unrelated.isPanelVisible)
        XCTAssertTrue(unrelated.holds(terminals[1]))
        XCTAssertEqual(controller.share(for: terminals[2])?.number, 3)
        XCTAssertEqual(controller.activeShares.count, 3)
    }

    @MainActor func testFailedSharePaneClaimedByAnotherShareKeepsNewCallbacksAfterClose() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        let healthy = FakeTunnel(), failing = FakeTunnel()
        var assetsAvailable = true
        let controller = makeController(candidates: { terminals },
                                        supply: TunnelSupply([healthy, failing]),
                                        assets: { _ in assetsAvailable ? Data("test".utf8) : nil })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        let owner = controller.shares[0]
        // Missing assets fail the second share synchronously while the owner stays active.
        assetsAvailable = false
        controller.startAnother(for: terminals[1], anchor: nil)
        let failed = controller.shares[1]
        assetsAvailable = true
        XCTAssertFalse(failed.isActive)
        XCTAssertTrue(failed.hasPanel)
        XCTAssertTrue(failed.hasPanes)
        XCTAssertTrue(owner.isActive)

        XCTAssertTrue(controller.canAdd(terminals[1], to: owner))
        controller.add(terminals[1], to: owner, anchor: nil)
        XCTAssertTrue(owner.contains(terminals[1]))
        XCTAssertFalse(failed.hasPanes)
        XCTAssertFalse(controller.shares.contains { $0 === failed }, "an empty failed share is discarded")
        XCTAssertNotNil(terminals[1].onRemoteSnapshot)
        XCTAssertNotNil(terminals[1].onRemoteShutdown)

        // Even calling stop on the retained failed share must not clear the new owner's callbacks.
        failed.stop()
        XCTAssertNotNil(terminals[1].onRemoteSnapshot)
        XCTAssertNotNil(terminals[1].onRemoteShutdown)
        XCTAssertTrue(owner.contains(terminals[1]))
    }

    @MainActor func testFailedShareRetryUsesOnlyHeldPanesAndKeepsNewShareCallbacks() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminals = try makeTerminals(3)
        let healthy = FakeTunnel(), failing = FakeTunnel(startError: .launchFailed("failed")), retryTunnel = FakeTunnel()
        let controller = makeController(candidates: { terminals },
                                        supply: TunnelSupply([healthy, failing, retryTunnel]))
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        let owner = controller.shares[0]
        controller.startAnother(for: terminals[1], anchor: nil)
        let failed = controller.shares[1]
        // Give the failed share a second pane before its loopback server reports the tunnel error.
        XCTAssertTrue(controller.canAdd(terminals[2], to: failed))
        controller.add(terminals[2], to: failed, anchor: nil)
        XCTAssertTrue(failed.hasPanes)
        await waitUntil { !failed.isActive && failed.hasPanel }
        XCTAssertTrue(controller.shares.contains { $0 === failed })

        controller.add(terminals[1], to: owner, anchor: nil)
        XCTAssertTrue(owner.contains(terminals[1]))
        XCTAssertTrue(failed.hasPanes, "the failed share still holds its other pane")
        XCTAssertTrue(controller.shares.contains { $0 === failed })
        let snapshot = terminals[1].onRemoteSnapshot
        let shutdown = terminals[1].onRemoteShutdown
        XCTAssertNotNil(snapshot)
        XCTAssertNotNil(shutdown)

        // Retry through the failed share's panel: it must use only the pane it still holds.
        let failedPanel = try XCTUnwrap(visiblePanel(number: 2))
        let retry = try XCTUnwrap(button(titled: "Retry", in: failedPanel))
        retry.performClick(nil)
        XCTAssertTrue(failed.isActive)
        XCTAssertEqual(failed.paneCount, 1)
        XCTAssertTrue(failed.contains(terminals[2]))
        XCTAssertFalse(failed.contains(terminals[1]))
        XCTAssertEqual(owner.paneCount, 2)
        XCTAssertEqual(controller.sharedPaneCount, 3)
        XCTAssertNotNil(terminals[1].onRemoteSnapshot)
        XCTAssertNotNil(terminals[1].onRemoteShutdown)

        controller.stop(failed)
        XCTAssertTrue(owner.isActive)
        XCTAssertTrue(owner.contains(terminals[1]))
        XCTAssertNotNil(terminals[1].onRemoteSnapshot)
        XCTAssertNotNil(terminals[1].onRemoteShutdown)
        XCTAssertNil(terminals[2].onRemoteSnapshot)
        XCTAssertNil(terminals[2].onRemoteShutdown)
    }

    // MARK: Stop

    @MainActor func testStopEndsAllSharesIncludingFailed() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        let healthy = FakeTunnel(), failedTunnel = FakeTunnel()
        var assetsAvailable = true
        let controller = makeController(candidates: { terminals },
                                        supply: TunnelSupply([healthy, failedTunnel]),
                                        assets: { _ in assetsAvailable ? Data("test".utf8) : nil })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        assetsAvailable = false
        controller.startAnother(for: terminals[1], anchor: nil)
        let failed = controller.shares[1]
        assetsAvailable = true
        XCTAssertFalse(failed.isActive)
        XCTAssertTrue(failed.hasPanel)
        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(controller.shares.count, 2)

        controller.stop()
        XCTAssertTrue(controller.shares.isEmpty)
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertEqual(healthy.stops, 1)
        XCTAssertEqual(failedTunnel.starts, 0)
        XCTAssertNil(terminals[0].onRemoteSnapshot)
        XCTAssertNil(terminals[1].onRemoteSnapshot)
        XCTAssertNil(terminals[1].onRemoteShutdown)
    }

    /// Stop Sharing ends the one active share; another phone's Retry panel is not part of it.
    @MainActor func testStopActiveKeepsAFailedShareForRetry() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        var assetsAvailable = true
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply(),
                                        assets: { _ in assetsAvailable ? Data("test".utf8) : nil })
        let button = NSButton()
        let status = RemoteControlStatusItem(controller: controller, makeItem: {
            .init(button: button, setMenu: { _ in }, remove: {})
        })
        let app = AkittyApplication()
        app.remoteControl = controller
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        for useStatusItem in [true, false] {
            assetsAvailable = true
            controller.start(for: terminals[0], anchor: nil)
            assetsAvailable = false
            controller.startAnother(for: terminals[1], anchor: nil)
            let failed = try XCTUnwrap(controller.shares.last)
            XCTAssertEqual(controller.activeShares.count, 1)
            XCTAssertFalse(failed.isActive)
            if useStatusItem {
                status.menuNeedsUpdate(status.menu)
                let stop = try XCTUnwrap(status.menu.items.first { $0.title == "Stop Sharing" })
                _ = status.perform(try XCTUnwrap(stop.action), with: stop)
            } else {
                app.stopRemoteControl(nil)
            }
            XCTAssertFalse(controller.isActive)
            XCTAssertTrue(controller.shares.first === failed)
            XCTAssertTrue(failed.hasPanes)
            XCTAssertTrue(failed.isPanelVisible)
            app.stopAllSharing(nil)
            XCTAssertTrue(controller.shares.isEmpty)
        }
    }

    @MainActor func testTerminatingStopCallsStopForTerminationOncePerTunnelInParallel() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        let probe = ParallelProbe()
        let firstTunnel = FakeTunnel(), secondTunnel = FakeTunnel()
        for tunnel in [firstTunnel, secondTunnel] {
            tunnel.onTerminationStop = { _ = probe.arriveAndWait() }
        }
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply([firstTunnel, secondTunnel]))
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        controller.startAnother(for: terminals[1], anchor: nil)

        controller.stop(terminating: true)
        XCTAssertTrue(controller.shares.isEmpty)
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertEqual(firstTunnel.terminationStops, 1)
        XCTAssertEqual(secondTunnel.terminationStops, 1)
        XCTAssertEqual(firstTunnel.stops, 1)
        XCTAssertEqual(secondTunnel.stops, 1)
        XCTAssertEqual(probe.peak, 2, "both tunnels must stop in parallel")
        XCTAssertEqual(probe.successCount, 2)
    }

    // MARK: Panel

    @MainActor func testPanelTitlesSwitchWithASecondShareAndReturnNeverApproves() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply())
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        let firstPanel = try XCTUnwrap(visiblePanel(number: nil))
        XCTAssertEqual(firstPanel.title, "Remote Control")
        XCTAssertEqual(try XCTUnwrap(button(titled: "Allow", in: firstPanel)).keyEquivalent, "", "Return never approves a phone")
        XCTAssertNotNil(button(titled: "Deny", in: firstPanel))
        XCTAssertEqual(qrLabel(in: firstPanel), "QR code for Remote Control")

        controller.startAnother(for: terminals[1], anchor: nil)
        let panelOne = try XCTUnwrap(visiblePanel(number: 1))
        let panelTwo = try XCTUnwrap(visiblePanel(number: 2))
        XCTAssertEqual(panelOne.title, "Remote Control — Phone 1")
        XCTAssertEqual(try XCTUnwrap(button(titled: "Allow Phone 1", in: panelOne)).keyEquivalent, "")
        XCTAssertNotNil(button(titled: "Deny Phone 1", in: panelOne))
        XCTAssertEqual(qrLabel(in: panelOne), "QR code for Remote Control, Phone 1")
        XCTAssertEqual(panelTwo.title, "Remote Control — Phone 2")
        XCTAssertEqual(try XCTUnwrap(button(titled: "Allow Phone 2", in: panelTwo)).keyEquivalent, "")
        XCTAssertNotNil(button(titled: "Deny Phone 2", in: panelTwo))
        XCTAssertEqual(qrLabel(in: panelTwo), "QR code for Remote Control, Phone 2")

        controller.stop(controller.shares[1])
        let remaining = try XCTUnwrap(visiblePanel(number: nil))
        XCTAssertTrue(remaining === panelOne)
        XCTAssertEqual(remaining.title, "Remote Control")
        XCTAssertEqual(try XCTUnwrap(button(titled: "Allow", in: remaining)).keyEquivalent, "")
        XCTAssertNotNil(button(titled: "Deny", in: remaining))
        XCTAssertEqual(qrLabel(in: remaining), "QR code for Remote Control")
    }

    @MainActor func testSettingPhoneNumberDoesNotChangeDownloadButtonKeyEquivalents() throws {
        _ = NSApplication.shared
        let panel = RemoteControlPanel()
        defer { panel.close() }
        panel.render(.failed(RemoteTunnelError.notInstalledMessage), download: .idle)
        let download = try XCTUnwrap(button(titled: "Download cloudflared", in: panel))
        let allow = try XCTUnwrap(button(titled: "Allow", in: panel))
        XCTAssertEqual(download.keyEquivalent, "\r")
        XCTAssertEqual(allow.keyEquivalent, "")

        panel.phoneNumber = 2
        XCTAssertEqual(allow.title, "Allow Phone 2")
        XCTAssertEqual(allow.keyEquivalent, "")
        XCTAssertEqual(download.keyEquivalent, "\r")

        panel.phoneNumber = nil
        XCTAssertEqual(allow.title, "Allow")
        XCTAssertEqual(allow.keyEquivalent, "")
        XCTAssertEqual(download.keyEquivalent, "\r")
    }

    @MainActor func testPublishingPanelShowsElapsedTimeAndStopsItsTimer() throws {
        _ = NSApplication.shared
        let panel = RemoteControlPanel()
        defer { panel.close() }
        panel.orderFrontRegardless()
        XCTAssertTrue(panel.isVisible)
        let since = Date().addingTimeInterval(-65)
        panel.render(.publishingAddress(since: since))
        XCTAssertTrue(panel.publishTimerActive)
        XCTAssertTrue(panel.publishElapsedText.hasPrefix("Waiting for Cloudflare to publish the address… 1:05"),
                      panel.publishElapsedText)
        let fields = allSubviews(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTextField }
        XCTAssertTrue(fields.contains {
            $0.stringValue == RemoteControlPanel.publishingDetail && !$0.isHidden
        })
        XCTAssertNotNil(button(titled: "Stop Sharing", in: panel))

        panel.render(.waitingForScan(qrURL: URL(string: "https://tunnel.example/#token")!))
        XCTAssertFalse(panel.publishTimerActive, "leaving the state must stop the elapsed timer")

        panel.render(.publishingAddress(since: since))
        XCTAssertTrue(panel.publishTimerActive)
        panel.close()
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.publishTimerActive, "closing the panel must stop the elapsed timer")
        panel.orderFrontRegardless()
        XCTAssertTrue(panel.publishTimerActive, "showing the panel again restarts the timer")
        panel.render(.startingTunnel)
        XCTAssertFalse(panel.publishTimerActive)

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(RemoteControlPanel.publishingText(since: now.addingTimeInterval(-125), now: now),
                       "Waiting for Cloudflare to publish the address… 2:05")
        XCTAssertEqual(RemoteControlPanel.publishingText(since: now.addingTimeInterval(30), now: now),
                       "Waiting for Cloudflare to publish the address… 0:00")
    }

    @MainActor func testPanesOfAnotherShareAreDisabledRows() throws {
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply())
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        controller.startAnother(for: terminals[1], anchor: nil)
        let panelOne = try XCTUnwrap(visiblePanel(number: 1))
        let panelTwo = try XCTUnwrap(visiblePanel(number: 2))

        let foreignInOne = try XCTUnwrap(buttons(in: panelOne).first { $0.title.hasSuffix(" — Phone 2") })
        XCTAssertEqual(foreignInOne.state, .off)
        XCTAssertFalse(foreignInOne.isEnabled)
        let foreignInTwo = try XCTUnwrap(buttons(in: panelTwo).first { $0.title.hasSuffix(" — Phone 1") })
        XCTAssertEqual(foreignInTwo.state, .off)
        XCTAssertFalse(foreignInTwo.isEnabled)
        // Each share's own pane is checked; with only one shared pane it cannot be unticked.
        let ownOne = try XCTUnwrap(buttons(in: panelOne).first { $0.state == .on })
        XCTAssertFalse(ownOne.isEnabled)
        let ownTwo = try XCTUnwrap(buttons(in: panelTwo).first { $0.state == .on })
        XCTAssertFalse(ownTwo.isEnabled)
    }

    // MARK: Named tunnel

    @MainActor func testFirstShareUsesNamedTunnelAndSecondUsesTemporary() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        let named = namedTunnel()
        let namedFake = FakeTunnel()
        let temporary = FakeTunnel()
        let controller = makeController(candidates: { terminals },
                                        supply: TunnelSupply([temporary]),
                                        namedTunnel: { named },
                                        makeNamedTunnel: { _ in namedFake })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        let first = try XCTUnwrap(controller.shares.first)
        XCTAssertEqual(first.namedHostname, named.hostname)
        XCTAssertTrue(first.tunnel === namedFake)
        await waitUntil { namedFake.starts == 1 }

        controller.startAnother(for: terminals[1], anchor: nil)
        let second = try XCTUnwrap(controller.shares.first { $0 !== first })
        XCTAssertNil(second.namedHostname)
        XCTAssertTrue(second.tunnel === temporary)
        await waitUntil { temporary.starts == 1 }
    }

    @MainActor func testNextShareGetsNamedTunnelAfterNamedShareStops() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminals = try makeTerminals(3)
        let named = namedTunnel()
        let firstNamed = FakeTunnel(), secondNamed = FakeTunnel()
        let firstTemporary = FakeTunnel(), secondTemporary = FakeTunnel()
        var namedTunnels = [firstNamed, secondNamed]
        let controller = makeController(candidates: { terminals },
                                        supply: TunnelSupply([firstTemporary, secondTemporary]),
                                        namedTunnel: { named },
                                        makeNamedTunnel: { _ in
                                            namedTunnels.isEmpty ? FakeTunnel() : namedTunnels.removeFirst()
                                        })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        let first = try XCTUnwrap(controller.shares.first)
        XCTAssertEqual(first.namedHostname, named.hostname)
        XCTAssertTrue(first.tunnel === firstNamed)
        await waitUntil { firstNamed.starts == 1 }

        controller.startAnother(for: terminals[1], anchor: nil)
        let second = try XCTUnwrap(controller.shares.first { $0 !== first })
        XCTAssertNil(second.namedHostname)
        XCTAssertTrue(second.tunnel === firstTemporary)
        await waitUntil { firstTemporary.starts == 1 }

        controller.stop(first)
        XCTAssertFalse(first.isActive)
        XCTAssertTrue(second.isActive)
        XCTAssertNil(second.namedHostname)

        controller.startAnother(for: terminals[2], anchor: nil)
        let third = try XCTUnwrap(controller.shares.first { $0 !== second })
        XCTAssertEqual(third.namedHostname, named.hostname)
        XCTAssertTrue(third.tunnel === secondNamed)
        await waitUntil { secondNamed.starts == 1 }
    }

    @MainActor func testFailedNamedShareOffersTemporaryAddressAndRestartsWithSamePanes() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminals = try makeTerminals(2)
        let named = namedTunnel()
        let failingNamed = FakeTunnel(startError: .launchFailed("named failed"))
        let temporary = FakeTunnel()
        let controller = makeController(candidates: { terminals },
                                        supply: TunnelSupply([temporary]),
                                        namedTunnel: { named },
                                        makeNamedTunnel: { _ in failingNamed })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        let share = try XCTUnwrap(controller.shares.first)
        XCTAssertEqual(share.namedHostname, named.hostname)
        XCTAssertTrue(controller.canAdd(terminals[1], to: share))
        controller.add(terminals[1], to: share, anchor: nil)
        XCTAssertEqual(share.paneCount, 2)
        await waitUntil { !share.isActive && share.isPanelVisible }

        let panel = try XCTUnwrap(visiblePanel(number: nil))
        let useTemporary = try XCTUnwrap(button(titled: "Use Temporary Address", in: panel))
        XCTAssertFalse(useTemporary.isHidden)
        XCTAssertNotNil(button(titled: "Retry", in: panel))
        useTemporary.performClick(nil)

        XCTAssertTrue(share.isActive)
        XCTAssertNil(share.namedHostname)
        XCTAssertTrue(share.tunnel === temporary)
        XCTAssertEqual(share.number, 1)
        XCTAssertEqual(share.paneCount, 2)
        XCTAssertTrue(share.contains(terminals[0]))
        XCTAssertTrue(share.contains(terminals[1]))
        await waitUntil { temporary.starts == 1 }
    }

    @MainActor func testChosenTemporaryAddressLastsThroughRetryAndSettingsChooseTheDefault() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminals = try makeTerminals(1)
        var named = namedTunnel()
        let failingTemporary = FakeTunnel(startError: .launchFailed("temporary failed"))
        let supply = TunnelSupply([failingTemporary, FakeTunnel()])
        var namedStarts = 0
        let controller = makeController(candidates: { terminals }, supply: supply, namedTunnel: { named },
                                        makeNamedTunnel: { _ in
                                            namedStarts += 1
                                            return FakeTunnel(startError: .launchFailed("named failed"))
                                        })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        let share = try XCTUnwrap(controller.shares.first)
        await waitUntil { share.isFailed }
        try XCTUnwrap(button(titled: "Use Temporary Address", in: XCTUnwrap(visiblePanel(number: nil)))).performClick(nil)
        await waitUntil { share.isFailed }
        try XCTUnwrap(button(titled: "Retry", in: XCTUnwrap(visiblePanel(number: nil)))).performClick(nil)
        XCTAssertNil(share.namedHostname, "Retry keeps the address the user picked")
        XCTAssertEqual(namedStarts, 1)
        controller.stop()

        named.isDefault = false
        controller.start(for: terminals[0], anchor: nil)
        XCTAssertNil(controller.shares.first?.namedHostname, "a saved address is not used while Settings says temporary")
        XCTAssertEqual(namedStarts, 1)
    }

    @MainActor func testAnOutdatedDownloadedCloudflaredIsRenewedWithoutAsking() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("akitty-renew-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("cloudflared/2024.1.0/cloudflared")
        let current = root.appendingPathComponent("cloudflared/\(CloudflaredRelease.pinned.version)/cloudflared").path
        var fetches = 0
        func makeManager() -> CloudflaredManager {
            CloudflaredManager(pathEnvironment: { nil }, managedPath: current, isExecutable: { _ in false },
                               versionReader: { _, completion in completion(nil) },
                               installerFactory: {
                                   CloudflaredInstaller(managedPath: current, fetch: { _, completion in
                                       DispatchQueue.main.async { fetches += 1 }
                                       completion(.failure(CloudflaredInstallError.download("offline")))
                                   })
                               })
        }
        let terminals = try makeTerminals(1)
        defer { terminals.forEach { $0.shutdown() } }
        let fresh = makeController(candidates: { terminals }, supply: TunnelSupply([FakeTunnel(startError: .notInstalled)]),
                                   cloudflared: makeManager())
        fresh.start(for: terminals[0], anchor: nil)
        await waitUntil { fresh.shares.first?.isFailed == true }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(fetches, 0, "the first download is always the user's choice")
        fresh.stop()

        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: old)
        let manager = makeManager()
        let updated = makeController(candidates: { terminals }, supply: TunnelSupply([FakeTunnel(startError: .notInstalled)]),
                                     cloudflared: manager)
        defer { updated.stop() }
        updated.start(for: terminals[0], anchor: nil)
        await waitUntil { if case .failed = manager.download { return true } else { return false } }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(fetches, 1, "a failed renewal waits for the user instead of repeating")
    }

    @MainActor func testRetryOfFailedNamedShareUsesNamedTunnelAgain() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let terminals = try makeTerminals(1)
        let named = namedTunnel()
        let failingNamed = FakeTunnel(startError: .launchFailed("named failed"))
        let retryNamed = FakeTunnel()
        let temporary = FakeTunnel()
        var namedTunnels = [failingNamed, retryNamed]
        let controller = makeController(candidates: { terminals },
                                        supply: TunnelSupply([temporary]),
                                        namedTunnel: { named },
                                        makeNamedTunnel: { _ in
                                            namedTunnels.isEmpty ? FakeTunnel() : namedTunnels.removeFirst()
                                        })
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        let share = try XCTUnwrap(controller.shares.first)
        await waitUntil { !share.isActive && share.isPanelVisible }
        XCTAssertEqual(share.namedHostname, named.hostname)

        let panel = try XCTUnwrap(visiblePanel(number: nil))
        let retry = try XCTUnwrap(button(titled: "Retry", in: panel))
        retry.performClick(nil)
        XCTAssertTrue(share.isActive)
        XCTAssertEqual(share.namedHostname, named.hostname)
        XCTAssertTrue(share.tunnel === retryNamed)
        XCTAssertEqual(share.paneCount, 1)
        await waitUntil { retryNamed.starts == 1 }
        XCTAssertEqual(temporary.starts, 0)
    }

    // MARK: Cloudflared managed copy

    @MainActor func testPathsInUseBlocksRemovalWhenOnlySecondShareUsesManagedCopy() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("akitty-multi-share-cloudflared-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent(
            "Akitty/cloudflared/\(CloudflaredRelease.pinned.version)/cloudflared")
        try FileManager.default.createDirectory(at: managed.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho fake\n".utf8).write(to: managed)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managed.path)

        var useHomebrew = true
        let homebrewPath = "/opt/homebrew/bin/cloudflared"
        let manager = CloudflaredManager(
            pathEnvironment: { nil },
            managedPath: managed.path,
            isExecutable: { path in
                if path == homebrewPath { return useHomebrew }
                return path == managed.path && FileManager.default.fileExists(atPath: path)
            },
            versionReader: { _, completion in completion("2026.12.2") })
        manager.refresh()

        let terminals = try makeTerminals(2)
        let controller = makeController(candidates: { terminals }, supply: TunnelSupply(), cloudflared: manager)
        defer { controller.stop(); terminals.forEach { $0.shutdown() } }

        controller.start(for: terminals[0], anchor: nil)
        let first = controller.shares[0]
        XCTAssertEqual(first.launchedPath, homebrewPath)
        useHomebrew = false
        controller.startAnother(for: terminals[1], anchor: nil)
        let second = controller.shares[1]
        XCTAssertEqual(second.launchedPath, managed.path)
        XCTAssertTrue(manager.isManagedCopyInUse)

        controller.stop(first)
        XCTAssertTrue(controller.isActive)
        XCTAssertTrue(manager.isManagedCopyInUse, "the second share still uses the managed copy")
        XCTAssertThrowsError(try manager.removeManagedCopy()) { error in
            XCTAssertEqual(error as? CloudflaredManager.RemovalError, .inUse)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: managed.path))

        controller.stop(second)
        XCTAssertFalse(manager.isManagedCopyInUse)
        XCTAssertNoThrow(try manager.removeManagedCopy())
        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
    }
}

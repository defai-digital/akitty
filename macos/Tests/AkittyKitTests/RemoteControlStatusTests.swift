import XCTest
import AppKit
import Darwin
@testable import AkittyKit

/// A tunnel that never reports a URL, so the controller's real readiness probe never touches the network.
private final class FakeTunnel: RemoteTunnel {
    var starts = 0
    var stops = 0
    private(set) var port: UInt16?

    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (RemoteTunnelError) -> Void) {
        starts += 1
        self.port = port
    }

    func stop() { stops += 1 }

    func stopForTermination() { stops += 1 }
}

@MainActor
final class RemoteControlStatusTests: XCTestCase {
    private func settle() async {
        try? await Task.sleep(nanoseconds: 50_000_000)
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

    private func makeWindowApp() throws -> (app: AkittyApplication, controller: RemoteControlController, window: TerminalWindow, tunnel: FakeTunnel) {
        _ = NSApplication.shared
        let app = AkittyApplication()
        let tunnel = FakeTunnel()
        let controller = RemoteControlController(candidates: { [weak app] in
            guard let app else { return [] }
            return app.windows
                .filter { $0.workspace == nil }
                .flatMap { $0.panes.map(\.terminal) }
                .filter { !$0.isShutdown }
        }, makeTunnel: { tunnel }, assets: { _ in Data("test".utf8) })
        app.remoteControl = controller
        let window = try app.createTerminalWindow(headless: true)
        return (app, controller, window, tunnel)
    }

    // MARK: Phase text

    func testPhaseTextCoversEveryPhaseAndCountdown() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let qr = URL(string: "https://tunnel.example/#token")!
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.startingTunnel, now: now), "Starting")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.waitingForScan(qrURL: qr), now: now), "Waiting for scan")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.awaitingApproval(code: "123456"), now: now), "Awaiting approval")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.live, now: now), "Connected")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.reconnecting(deadline: now.addingTimeInterval(27_900)), now: now),
                       "Reconnecting, up to 7 hr 45 min left")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.reconnecting(deadline: now.addingTimeInterval(92)), now: now),
                       "Reconnecting, up to 1:32 left")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.reconnecting(deadline: now.addingTimeInterval(0.2)), now: now),
                       "Reconnecting, up to 0:01 left")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.reconnecting(deadline: now.addingTimeInterval(-30)), now: now),
                       "Reconnecting, up to 0:00 left")
        XCTAssertEqual(RemoteControlStatusItem.buttonLabel(for: .startingTunnel), "AkiTTY Remote Control: Starting")
        XCTAssertEqual(RemoteControlStatusItem.buttonLabel(for: .publishingAddress(since: now)),
                       "AkiTTY Remote Control: Waiting for Cloudflare")
        XCTAssertEqual(RemoteControlStatusItem.buttonLabel(for: .waitingForScan(qrURL: qr)), "AkiTTY Remote Control: Waiting for scan")
        XCTAssertEqual(RemoteControlStatusItem.buttonLabel(for: .awaitingApproval(code: "123456")), "AkiTTY Remote Control: Awaiting approval")
        XCTAssertEqual(RemoteControlStatusItem.buttonLabel(for: .live), "AkiTTY Remote Control: Connected")
        XCTAssertEqual(RemoteControlStatusItem.buttonLabel(for: .reconnecting(deadline: now)), "AkiTTY Remote Control: Reconnecting")
    }

    func testPublishingPhaseNameAndTextCountUpAndNeverGoNegative() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(RemoteControlStatusItem.phaseName(.publishingAddress(since: now)), "Waiting for Cloudflare")
        XCTAssertEqual(RemoteControlStatusItem.phaseName(.publishingAddress(since: now.addingTimeInterval(500))),
                       "Waiting for Cloudflare")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.publishingAddress(since: now), now: now),
                       "Waiting for Cloudflare to publish the address… 0:00")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.publishingAddress(since: now.addingTimeInterval(-65)), now: now),
                       "Waiting for Cloudflare to publish the address… 1:05")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.publishingAddress(since: now.addingTimeInterval(-899)), now: now),
                       "Waiting for Cloudflare to publish the address… 14:59")
        // A clock before the state's start date must clamp to 0:00 instead of going negative.
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.publishingAddress(since: now.addingTimeInterval(30)), now: now),
                       "Waiting for Cloudflare to publish the address… 0:00")
        XCTAssertEqual(RemoteControlStatusItem.phaseText(.publishingAddress(since: now.addingTimeInterval(-65)),
                                                         problem: .notConnected, now: now),
                       "cloudflared can't connect to Cloudflare. A firewall or VPN may be blocking port 7844. 1:05")
    }

    @MainActor func testStatusImageIsATemplate() {
        let image = RemoteControlStatusItem.statusImage()
        XCTAssertNotNil(image)
        XCTAssertEqual(image?.isTemplate, true)
    }

    // MARK: Status item

    @MainActor func testStatusItemAppearsWithShareAndItsMenuShowsOnlySafeItems() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let pane = try TerminalPane(headless: true)
        defer { pane.terminal.shutdown() }
        let tunnel = FakeTunnel()
        let controller = RemoteControlController(candidates: { [pane.terminal] }, makeTunnel: { tunnel }, assets: { _ in Data("test".utf8) })
        defer { controller.stop() }
        let button = NSButton()
        var created = 0, removed = 0
        var attachedMenu: NSMenu?
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let status = RemoteControlStatusItem(controller: controller, makeItem: {
            created += 1
            return .init(button: button, setMenu: { attachedMenu = $0 }, remove: { removed += 1 })
        }, now: { now })
        XCTAssertFalse(status.isInstalled)
        XCTAssertNil(attachedMenu)

        controller.start(for: pane.terminal, anchor: nil)
        await settle()
        XCTAssertTrue(controller.isActive)
        XCTAssertTrue(status.isInstalled)
        XCTAssertEqual(created, 1)
        XCTAssertTrue(attachedMenu === status.menu)
        XCTAssertEqual(button.image?.isTemplate, true)
        XCTAssertEqual(button.accessibilityLabel(), "AkiTTY Remote Control: Starting")
        XCTAssertEqual(button.toolTip, "AkiTTY Remote Control: Starting")

        status.menuNeedsUpdate(status.menu)
        XCTAssertEqual(status.menu.items.map(\.title), ["Starting", "1 shared pane", "", "Show Remote Control…", "Stop Sharing"])
        XCTAssertFalse(status.menu.items[0].isEnabled)
        XCTAssertFalse(status.menu.items[1].isEnabled)
        XCTAssertTrue(status.menu.items[2].isSeparatorItem)
        XCTAssertTrue(status.menu.items[3].isEnabled)
        XCTAssertTrue(status.menu.items[4].isEnabled)
        for item in status.menu.items {
            let title = item.title.lowercased()
            XCTAssertFalse(title.contains("allow"))
            XCTAssertFalse(title.contains("deny"))
            XCTAssertFalse(title.contains("code"))
        }

        controller.stop()
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(status.isInstalled)
        XCTAssertEqual(removed, 1)

        controller.start(for: pane.terminal, anchor: nil)
        await settle()
        XCTAssertTrue(status.isInstalled)
        XCTAssertEqual(created, 2)

        pane.terminal.shutdown()
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(status.isInstalled)
        XCTAssertEqual(removed, 2)
    }

    @MainActor func testStatusMenuStopEndsShareAndLaterShowIsHarmless() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let pane = try TerminalPane(headless: true)
        defer { pane.terminal.shutdown() }
        let tunnel = FakeTunnel()
        let controller = RemoteControlController(candidates: { [pane.terminal] }, makeTunnel: { tunnel }, assets: { _ in Data("test".utf8) })
        defer { controller.stop() }
        let button = NSButton()
        let status = RemoteControlStatusItem(controller: controller, makeItem: {
            .init(button: button, setMenu: { _ in }, remove: {})
        })
        controller.start(for: pane.terminal, anchor: nil)
        await settle()
        status.menuNeedsUpdate(status.menu)
        let show = try XCTUnwrap(status.menu.items.first { $0.title == "Show Remote Control…" })
        let stop = try XCTUnwrap(status.menu.items.first { $0.title == "Stop Sharing" })
        XCTAssertTrue(stop.target === status)
        XCTAssertTrue(show.target === status)
        _ = status.perform(stop.action!, with: stop)
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(status.isInstalled)
        // The menu may still be open after the share ended; choosing Show must not trap or restart anything.
        _ = status.perform(show.action!, with: show)
        XCTAssertFalse(controller.isActive)
    }

    @MainActor func testClosingPanelKeepsShareAndStatusItem() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let pane = try TerminalPane(headless: true)
        defer { pane.terminal.shutdown() }
        let tunnel = FakeTunnel()
        let controller = RemoteControlController(candidates: { [pane.terminal] }, makeTunnel: { tunnel }, assets: { _ in Data("test".utf8) })
        defer { controller.stop() }
        let button = NSButton()
        var removed = 0
        let status = RemoteControlStatusItem(controller: controller, makeItem: {
            .init(button: button, setMenu: { _ in }, remove: { removed += 1 })
        })
        controller.start(for: pane.terminal, anchor: nil)
        await settle()
        XCTAssertTrue(controller.isActive)
        XCTAssertTrue(controller.isPanelVisible)
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? RemoteControlPanel }.last { $0.isVisible })
        XCTAssertTrue(panel.windowShouldClose(panel))
        panel.close()
        // The panel reports its close asynchronously after AppKit has finished closing it.
        let handled = expectation(description: "panel close handled")
        DispatchQueue.main.async { handled.fulfill() }
        await fulfillment(of: [handled], timeout: 2)
        XCTAssertTrue(controller.isActive)
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertTrue(status.isInstalled)
        XCTAssertEqual(removed, 0)
        XCTAssertEqual(tunnel.stops, 0)
    }

    // MARK: Pane and tab markers

    @MainActor func testPaneMarkerIsClickThroughTopLeftImage() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let pane = try TerminalPane(headless: true)
        defer { pane.terminal.shutdown(); window.close() }
        window.contentView = pane
        window.layoutIfNeeded()
        let mark = pane.sharedMark
        XCTAssertTrue(mark.isHidden)
        let terminalFrame = pane.terminal.frame
        pane.sharedWithPhone = true
        window.layoutIfNeeded()
        XCTAssertFalse(mark.isHidden)
        XCTAssertEqual(pane.terminal.frame, terminalFrame, "the marker must not change terminal layout")
        XCTAssertTrue((16...20).contains(mark.frame.width))
        XCTAssertEqual(mark.frame.width, mark.frame.height, accuracy: 0.5)
        XCTAssertLessThan(mark.frame.maxX, pane.bounds.midX, "the marker sits at the top left, away from the capsule")
        XCTAssertGreaterThan(mark.frame.midY, pane.bounds.midY)
        XCTAssertNil(mark.hitTest(NSPoint(x: mark.bounds.midX, y: mark.bounds.midY)))
        let center = mark.convert(NSPoint(x: mark.bounds.midX, y: mark.bounds.midY), to: pane)
        XCTAssertTrue(pane.hitTest(center) === pane.terminal, "clicks pass through to the terminal")
        XCTAssertFalse(mark.acceptsFirstResponder)
        XCTAssertFalse(mark.canBecomeKeyView)
        XCTAssertTrue(mark.isAccessibilityElement())
        XCTAssertEqual(mark.accessibilityRole(), .image)
        XCTAssertEqual(mark.accessibilityLabel(), "Shared via Remote Control")
        pane.accessibilityDisplayChanged()
        pane.sharedWithPhone = false
        XCTAssertTrue(mark.isHidden)
    }

    @MainActor func testTabChipSharedBadgeCoexistsAndHidesOnNarrowTabs() throws {
        let chip = TabChip()
        chip.label = "build"
        chip.shortcut = "⌘1"
        chip.activity = .blocked
        chip.frame = NSRect(x: 0, y: 0, width: 240, height: 32)
        chip.layoutSubtreeIfNeeded()
        XCTAssertTrue(chip.sharedMark.isHidden)
        XCTAssertFalse(chip.accessibilityLabel()?.contains("shared via Remote Control") == true)
        chip.sharedWithPhone = true
        chip.layoutSubtreeIfNeeded()
        XCTAssertFalse(chip.sharedMark.isHidden)
        XCTAssertTrue(chip.accessibilityLabel()?.contains("shared via Remote Control") == true)
        XCTAssertFalse(chip.sharedMark.frame.intersects(chip.activityMark.frame))
        XCTAssertFalse(chip.sharedMark.frame.intersects(chip.closeButton.frame))
        let shortcut = try XCTUnwrap(chip.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "⌘1" })
        XCTAssertFalse(chip.sharedMark.frame.intersects(shortcut.frame))
        // Compact tabs hide the shortcut and the badge takes its place.
        chip.frame = NSRect(x: 0, y: 0, width: 100, height: 32)
        chip.layoutSubtreeIfNeeded()
        XCTAssertTrue(shortcut.isHidden)
        XCTAssertFalse(chip.sharedMark.isHidden)
        XCTAssertLessThanOrEqual(chip.sharedMark.frame.maxX, chip.bounds.maxX)
        XCTAssertFalse(chip.sharedMark.frame.intersects(chip.activityMark.frame))
        // The narrowest tabs keep the title's room; VoiceOver still hears the state.
        chip.frame = NSRect(x: 0, y: 0, width: 56, height: 32)
        chip.layoutSubtreeIfNeeded()
        XCTAssertTrue(chip.sharedMark.isHidden)
        XCTAssertTrue(chip.accessibilityLabel()?.contains("shared via Remote Control") == true)
        chip.frame.size.width = 240
        chip.layoutSubtreeIfNeeded()
        XCTAssertFalse(chip.sharedMark.isHidden)
        chip.sharedWithPhone = false
        chip.layoutSubtreeIfNeeded()
        XCTAssertTrue(chip.sharedMark.isHidden)
        XCTAssertFalse(chip.accessibilityLabel()?.contains("shared via Remote Control") == true)
    }

    @MainActor func testShareMarksSharedPaneTabAndLeavesUnsharedTabAlone() async throws {
        try requireLoopbackBind()
        let env = try makeWindowApp()
        let app = env.app, controller = env.controller, window = env.window
        defer { controller.stop(); app.windows.forEach { $0.window?.close() } }
        try window.newTab()
        window.selectTab(at: 0)
        window.window?.layoutIfNeeded()
        XCTAssertEqual(window.tabChips.count, 2)
        let paneA = try XCTUnwrap(window.panes.first)
        let paneB = try XCTUnwrap(window.panes.last)
        let sharedChip = window.tabChips[0]
        let unsharedChip = window.tabChips[1]
        let beforeLabel = unsharedChip.label
        let beforeAccessibility = unsharedChip.accessibilityLabel()
        let beforeFrame = unsharedChip.frame
        XCTAssertFalse(paneA.sharedWithPhone)
        XCTAssertFalse(paneB.sharedWithPhone)
        XCTAssertTrue(paneA.sharedMark.isHidden)

        controller.start(for: paneA.terminal, anchor: nil)
        await settle()
        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(controller.sharedPaneCount, 1)
        XCTAssertTrue(paneA.sharedWithPhone)
        XCTAssertFalse(paneA.sharedMark.isHidden)
        XCTAssertTrue(sharedChip.sharedWithPhone)
        XCTAssertFalse(sharedChip.sharedMark.isHidden)
        XCTAssertTrue(sharedChip.accessibilityLabel()?.contains("shared via Remote Control") == true)
        XCTAssertFalse(paneB.sharedWithPhone)
        XCTAssertTrue(paneB.sharedMark.isHidden)
        XCTAssertFalse(unsharedChip.sharedWithPhone)
        XCTAssertTrue(unsharedChip.sharedMark.isHidden)
        XCTAssertEqual(unsharedChip.label, beforeLabel)
        XCTAssertEqual(unsharedChip.accessibilityLabel(), beforeAccessibility)
        XCTAssertEqual(unsharedChip.frame, beforeFrame)
        XCTAssertFalse(unsharedChip.accessibilityLabel()?.contains("shared via Remote Control") == true)

        // Starting from another pane during a share only shows the panel.
        controller.start(for: paneB.terminal, anchor: nil)
        XCTAssertEqual(controller.sharedPaneCount, 1)
        XCTAssertFalse(controller.isSharing(paneB.terminal))
        XCTAssertFalse(paneB.sharedWithPhone)
        XCTAssertFalse(unsharedChip.sharedWithPhone)
        // Adding is explicit and grows the share, after which the pane can no longer be added.
        XCTAssertTrue(controller.canAdd(paneB.terminal))
        controller.add(paneB.terminal, anchor: nil)
        XCTAssertEqual(controller.sharedPaneCount, 2)
        XCTAssertTrue(paneB.sharedWithPhone)
        XCTAssertFalse(paneB.sharedMark.isHidden)
        XCTAssertTrue(unsharedChip.sharedWithPhone)
        XCTAssertTrue(unsharedChip.accessibilityLabel()?.contains("shared via Remote Control") == true)
        XCTAssertFalse(controller.canAdd(paneB.terminal))
        XCTAssertFalse(controller.canAdd(paneA.terminal))

        controller.stop()
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(paneA.sharedWithPhone)
        XCTAssertFalse(paneB.sharedWithPhone)
        XCTAssertTrue(paneA.sharedMark.isHidden)
        XCTAssertTrue(paneB.sharedMark.isHidden)
        XCTAssertFalse(sharedChip.sharedWithPhone)
        XCTAssertFalse(unsharedChip.sharedWithPhone)
        XCTAssertFalse(sharedChip.accessibilityLabel()?.contains("shared via Remote Control") == true)
        XCTAssertFalse(unsharedChip.accessibilityLabel()?.contains("shared via Remote Control") == true)
    }

    @MainActor func testMarkersFollowSplitNewTabAndTransfer() async throws {
        try requireLoopbackBind()
        let env = try makeWindowApp()
        let app = env.app, controller = env.controller, window = env.window
        defer { controller.stop(); app.windows.forEach { $0.window?.close() } }
        let pane = try XCTUnwrap(window.panes.first)
        controller.start(for: pane.terminal, anchor: nil)
        await settle()
        XCTAssertTrue(window.tabChips[0].sharedWithPhone)
        XCTAssertTrue(pane.sharedWithPhone)

        let splitTerminal = try window.splitPane(containing: pane.terminal)
        let splitPane = try XCTUnwrap(window.panes.first { $0.terminal === splitTerminal })
        XCTAssertFalse(splitPane.sharedWithPhone)
        XCTAssertTrue(splitPane.sharedMark.isHidden)
        XCTAssertTrue(window.tabChips[0].sharedWithPhone)

        try window.newTab()
        XCTAssertEqual(window.tabChips.count, 2)
        XCTAssertTrue(window.tabChips[0].sharedWithPhone)
        XCTAssertFalse(window.tabChips[1].sharedWithPhone)

        let item = window.tabs.tabViewItems[0]
        let destination = try XCTUnwrap(try app.moveTabToNewWindow(item, from: window))
        XCTAssertTrue(destination.tabChips[0].sharedWithPhone)
        XCTAssertTrue(pane.sharedWithPhone)
        XCTAssertFalse(splitPane.sharedWithPhone)
        XCTAssertFalse(window.tabChips[0].sharedWithPhone)
        destination.window?.close()
        XCTAssertFalse(controller.isActive)
    }

    // MARK: Several shares

    func testSeveralShareButtonLabelMentionsAwaitingApproval() {
        XCTAssertEqual(
            RemoteControlStatusItem.buttonLabel(activeCount: 2, states: [.live, .awaitingApproval(code: "123456")]),
            "AkiTTY Remote Control: 2 phones, awaiting approval")
        XCTAssertEqual(
            RemoteControlStatusItem.buttonLabel(activeCount: 3, states: [.startingTunnel, .live, .reconnecting(deadline: Date())]),
            "AkiTTY Remote Control: 3 phones")
        XCTAssertEqual(
            RemoteControlStatusItem.buttonLabel(activeCount: 1, states: [.awaitingApproval(code: "123456")]),
            "AkiTTY Remote Control: Awaiting approval")
    }

    @MainActor func testSeveralSharesShowOneRowPerPhoneAndStopIndividually() async throws {
        try requireLoopbackBind()
        _ = NSApplication.shared
        let paneA = try TerminalPane(headless: true)
        let paneB = try TerminalPane(headless: true)
        defer { paneA.terminal.shutdown(); paneB.terminal.shutdown() }
        let controller = RemoteControlController(candidates: { [paneA.terminal, paneB.terminal] },
                                                makeTunnel: { FakeTunnel() }, assets: { _ in Data("test".utf8) })
        defer { controller.stop() }
        let button = NSButton()
        var removed = 0
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let status = RemoteControlStatusItem(controller: controller, makeItem: {
            .init(button: button, setMenu: { _ in }, remove: { removed += 1 })
        }, now: { now })
        controller.start(for: paneA.terminal, anchor: nil)
        await settle()
        controller.startAnother(for: paneB.terminal, anchor: nil)
        await settle()
        XCTAssertEqual(controller.activeShares.count, 2)
        XCTAssertEqual(button.accessibilityLabel(), "AkiTTY Remote Control: 2 phones")
        XCTAssertEqual(button.toolTip, "AkiTTY Remote Control: 2 phones")

        status.menuNeedsUpdate(status.menu)
        XCTAssertEqual(status.menu.items.map(\.title), ["Phone 1: Starting", "Phone 2: Starting", "", "Stop All Sharing"])
        let rowOne = status.menu.items[0], rowTwo = status.menu.items[1]
        XCTAssertEqual(rowOne.submenu?.items.map(\.title), ["1 shared pane", "Show Remote Control…", "Stop Sharing"])
        XCTAssertEqual(rowTwo.submenu?.items.map(\.title), ["1 shared pane", "Show Remote Control…", "Stop Sharing"])
        XCTAssertFalse(rowOne.submenu?.items[0].isEnabled ?? true)
        XCTAssertTrue(rowOne.submenu?.items[1].isEnabled ?? false)
        XCTAssertTrue(rowOne.submenu?.items[2].isEnabled ?? false)
        for item in status.menu.items {
            for entry in [item] + (item.submenu?.items ?? []) {
                let title = entry.title.lowercased()
                XCTAssertFalse(title.contains("allow"))
                XCTAssertFalse(title.contains("deny"))
                XCTAssertFalse(title.contains("code"))
            }
        }

        let stopTwo = try XCTUnwrap(rowTwo.submenu?.items.first { $0.title == "Stop Sharing" })
        _ = status.perform(stopTwo.action!, with: stopTwo)
        XCTAssertEqual(controller.activeShares.count, 1)
        XCTAssertEqual(controller.activeShares.first?.number, 1)
        XCTAssertEqual(button.accessibilityLabel(), "AkiTTY Remote Control: Starting")
        status.menuNeedsUpdate(status.menu)
        XCTAssertEqual(status.menu.items.map(\.title), ["Starting", "1 shared pane", "", "Show Remote Control…", "Stop Sharing"])

        // A stale Phone 2 row does nothing after that share ended.
        _ = status.perform(stopTwo.action!, with: stopTwo)
        XCTAssertEqual(controller.activeShares.count, 1)
        XCTAssertTrue(controller.isSharing(paneA.terminal))

        controller.startAnother(for: paneB.terminal, anchor: nil)
        await settle()
        XCTAssertEqual(controller.activeShares.count, 2)
        status.menuNeedsUpdate(status.menu)
        XCTAssertEqual(status.menu.items.map(\.title), ["Phone 1: Starting", "Phone 2: Starting", "", "Stop All Sharing"])
        let stopAll = try XCTUnwrap(status.menu.items.last)
        _ = status.perform(stopAll.action!, with: stopAll)
        XCTAssertFalse(controller.isActive)
        XCTAssertFalse(status.isInstalled)
        XCTAssertEqual(removed, 1)
    }

    @MainActor func testSeveralShareMarkersNameEachPhoneAndRestoreGenericText() async throws {
        try requireLoopbackBind()
        let env = try makeWindowApp()
        let app = env.app, controller = env.controller, window = env.window
        defer { controller.stop(); app.windows.forEach { $0.window?.close() } }
        let paneA = try XCTUnwrap(window.panes.first)
        let splitTerminal = try window.splitPane(containing: paneA.terminal)
        let paneB = try XCTUnwrap(window.panes.first { $0.terminal === splitTerminal })
        window.selectTab(at: 0)
        controller.start(for: paneA.terminal, anchor: nil)
        await settle()
        controller.startAnother(for: paneB.terminal, anchor: nil)
        await settle()
        XCTAssertEqual(controller.activeShares.count, 2)
        XCTAssertTrue(paneA.sharedWithPhone)
        XCTAssertEqual(paneA.sharedPhoneNumber, 1)
        XCTAssertEqual(paneA.sharedMark.accessibilityLabel(), "Shared via Remote Control on Phone 1")
        XCTAssertTrue(paneB.sharedWithPhone)
        XCTAssertEqual(paneB.sharedPhoneNumber, 2)
        XCTAssertEqual(paneB.sharedMark.accessibilityLabel(), "Shared via Remote Control on Phone 2")
        let chip = try XCTUnwrap(window.tabChips.first)
        XCTAssertTrue(chip.sharedWithPhone)
        XCTAssertEqual(chip.sharedPhoneNumbers, [1, 2])
        XCTAssertTrue(chip.accessibilityLabel()?.contains(", shared via Remote Control on Phone 1 and Phone 2") == true)

        let first = try XCTUnwrap(controller.shares.first)
        controller.stop(first)
        XCTAssertEqual(controller.shares.count, 1)
        XCTAssertFalse(paneA.sharedWithPhone)
        XCTAssertTrue(paneA.sharedMark.isHidden)
        XCTAssertTrue(paneB.sharedWithPhone)
        XCTAssertNil(paneB.sharedPhoneNumber)
        XCTAssertEqual(paneB.sharedMark.accessibilityLabel(), "Shared via Remote Control")
        XCTAssertTrue(chip.sharedWithPhone)
        XCTAssertEqual(chip.sharedPhoneNumbers, [])
        XCTAssertTrue(chip.accessibilityLabel()?.contains(", shared via Remote Control") == true)
        XCTAssertFalse(chip.accessibilityLabel()?.contains("Phone 1") == true)
    }
}

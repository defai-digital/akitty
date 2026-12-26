import XCTest
@testable import AkittyKit

/// The title-bar tab row, the on-demand pane status capsule, focus indication, the floating palette, navigation
/// commands, the Dock and Match System.
final class CalmChromeTests: XCTestCase {
    @MainActor private func waitUntil(_ controller: TerminalWindow, timeout: TimeInterval = 3, until predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            controller.panes.forEach { $0.terminal.poll() }
            try await Task.sleep(nanoseconds: 20_000_000)
            if predicate() { return }
        }
        XCTFail("timed out")
    }

    // MARK: Status schedule

    func testGeometryShowsOnlyBrieflyAfterTheSizeChanges() {
        var schedule = PaneStatusSchedule()
        schedule.receive(PaneStatus(text: "80 cols × 24 rows", kind: .geometry), now: 0)
        XCTAssertNil(schedule.current(at: 0).shown, "the opening size is not news")
        XCTAssertEqual(schedule.current(at: 0).label, "80 cols × 24 rows")
        XCTAssertNil(schedule.nextChange(after: 0))
        schedule.receive(PaneStatus(text: "100 cols × 30 rows", kind: .geometry), now: 10)
        XCTAssertEqual(schedule.current(at: 10.5).shown?.text, "100 cols × 30 rows")
        XCTAssertEqual(schedule.nextChange(after: 10.5) ?? 0, 10 + PaneStatusSchedule.geometryDuration, accuracy: 0.001)
        XCTAssertNil(schedule.current(at: 12).shown)
    }

    func testNotesAreHeldButHostStateTakesOver() {
        var schedule = PaneStatusSchedule()
        schedule.receive(PaneStatus(text: "building", kind: .program), now: 0)
        schedule.receive(PaneStatus(text: "Copied 3 characters to the clipboard", kind: .notice), now: 1)
        // The next frame repeats the program's status; the note stays readable for its hold.
        schedule.receive(PaneStatus(text: "building 50%", kind: .program), now: 1.1)
        XCTAssertEqual(schedule.current(at: 2).shown?.kind, .notice)
        XCTAssertEqual(schedule.current(at: 1 + PaneStatusSchedule.noticeDuration + 0.1).shown?.text, "building 50%")
        schedule.receive(PaneStatus(text: "Paste requires plain text", kind: .notice), now: 20)
        schedule.receive(PaneStatus(text: "Controlled by codex · Edit → Reclaim Terminal Control", kind: .agent, display: "Controlled by codex"), now: 20.1)
        XCTAssertEqual(schedule.current(at: 20.2).shown?.kind, .agent, "an agent taking the lease is never hidden behind a note")
        XCTAssertEqual(schedule.current(at: 20.2).label, "Controlled by codex")
        // A note during the lease does not cover the Reclaim button either.
        schedule.receive(PaneStatus(text: "Copied 2 characters to the clipboard", kind: .notice), now: 21)
        XCTAssertEqual(schedule.current(at: 21.5).shown?.kind, .agent)
        XCTAssertNil(schedule.nextChange(after: 21.5))
        schedule.receive(PaneStatus(text: "idle", kind: .program), now: 29)
        schedule.receive(PaneStatus(text: "Input failed", kind: .failure), now: 30)
        XCTAssertEqual(schedule.current(at: 30 + PaneStatusSchedule.noticeDuration + 0.5).shown?.kind, .failure, "failures are held longer than notes")
    }

    // MARK: Pane chrome

    private final class StatusWindow: NSWindow {
        var visibility: NSWindow.OcclusionState = [.visible]
        override var occlusionState: NSWindow.OcclusionState { visibility }
        func setVisibleRegion(_ visible: Bool) {
            visibility = visible ? [.visible] : []
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    @MainActor func testGlassWaitsForVisibilityAndDoesNotRestartAcrossOcclusion() throws {
        _ = NSApplication.shared
        let window = StatusWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let pane = try TerminalPane(headless: true)
        defer { pane.terminal.shutdown(); window.close() }
        let badge = pane.capsule
        badge.prefersGlass = { true }
        var now = 0.0
        pane.clock = { now }
        window.visibility = []
        window.contentView = pane
        pane.receive(PaneStatus(text: "Preparing", kind: .notice))
        window.layoutIfNeeded()
        XCTAssertFalse(badge.isHidden)
        XCTAssertFalse(badge.glassBacked)
        XCTAssertEqual(badge.label.stringValue, "Preparing")
        let width = badge.frame.width
        window.setVisibleRegion(true)
        window.layoutIfNeeded()
        let glass = try XCTUnwrap(badge.subviews.compactMap { $0 as? NSGlassEffectView }.first)
        XCTAssertEqual(badge.frame.width, width, accuracy: 1)
        window.setVisibleRegion(false)
        pane.receive(PaneStatus(text: "Working", kind: .notice))
        window.setVisibleRegion(true)
        XCTAssertTrue(glass.superview === badge)
        XCTAssertEqual(badge.label.stringValue, "Working")
        window.setVisibleRegion(false)
        now += PaneStatusSchedule.noticeDuration
        pane.renderStatus()
        XCTAssertNil(glass.superview)
        pane.receive(PaneStatus(text: "Copied", kind: .notice))
        XCTAssertFalse(badge.glassBacked)
        now += PaneStatusSchedule.noticeDuration
        window.setVisibleRegion(true)
        XCTAssertTrue(badge.isHidden)
        XCTAssertFalse(badge.glassBacked)
        pane.isHidden = true
        pane.receive(PaneStatus(text: "Ready", kind: .notice))
        XCTAssertFalse(badge.glassBacked)
        pane.isHidden = false
        XCTAssertEqual(badge.label.stringValue, "Ready")
        XCTAssertTrue(badge.glassBacked)
    }

    @MainActor func testStatusDoesNotPushSplitDividersDuringResize() throws {
        _ = NSApplication.shared
        let window = StatusWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let split = WorkspaceSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        window.contentView = split
        defer { split.terminalPanes.forEach { $0.terminal.shutdown() }; window.close() }
        for _ in 0..<4 {
            let pane = try TerminalPane(headless: true)
            pane.capsule.prefersGlass = { true }
            split.addArrangedSubview(pane)
        }
        window.layoutIfNeeded()
        split.adjustSubviews()
        let weights = [1.0, 1, 1, 7]
        for kind in [PaneStatus.Kind.notice, .problem, .agent, .program] {
            for pane in split.terminalPanes {
                pane.receive(PaneStatus(text: String(repeating: "status ", count: 26), kind: kind))
            }
            let button = try XCTUnwrap(split.terminalPanes.first?.capsule.reclaimButton)
            if kind == .agent { XCTAssertTrue(window.makeFirstResponder(button)) }
            // Account for divider pixels when stepping across the 92 and 176 point
            // pane widths where Reclaim gains its short and full text.
            let dividers = 3 * split.dividerThickness
            for width in [1000, 640, 400, 910 + dividers, 920 + dividers, 1300, 1750 + dividers, 1760 + dividers, 1800, 800] {
                window.setContentSize(NSSize(width: width, height: 240))
                split.setTerminalShares(weights)
                window.layoutIfNeeded()
                let available = split.bounds.width - 3 * split.dividerThickness
                for (pane, weight) in zip(split.terminalPanes, weights) {
                    let badge = pane.capsule
                    XCTAssertEqual(pane.frame.width, available * weight / 10, accuracy: 1)
                    XCTAssertTrue(pane.bounds.contains(badge.frame))
                    XCTAssertFalse(badge.hasAmbiguousLayout)
                    XCTAssertFalse(badge.isHidden)
                    if pane.frame.width >= 56 { XCTAssertLessThanOrEqual(badge.frame.width, min(440, pane.frame.width - 16)) }
                    if kind == .agent {
                        let action = badge.reclaimButton
                        XCTAssertTrue(window.firstResponder === button)
                        XCTAssertGreaterThanOrEqual(action.frame.width, 32)
                        XCTAssertEqual(action.accessibilityLabel(), "Reclaim terminal control")
                        XCTAssertTrue(action.target === pane.terminal)
                        if pane.frame.width < 92 {
                            XCTAssertEqual(action.imagePosition, .imageOnly)
                            XCTAssertNotNil(action.image)
                        } else if pane.frame.width < 176 {
                            XCTAssertEqual(action.title, "Reclaim")
                            XCTAssertEqual(action.imagePosition, .noImage)
                        } else {
                            XCTAssertEqual(action.title, "Reclaim Input")
                            XCTAssertFalse(badge.label.isHidden)
                        }
                        if badge.label.isHidden { XCTAssertEqual(action.accessibilityHelp(), badge.shown?.text) }
                    } else {
                        XCTAssertTrue(badge.glassBacked)
                        XCTAssertFalse(badge.label.isHidden)
                        XCTAssertTrue(badge.reclaimButton.isHidden)
                        XCTAssertNil(badge.reclaimButton.target)
                    }
                }
            }
            if kind == .agent {
                let first = try XCTUnwrap(split.terminalPanes.first)
                XCTAssertEqual(button.imagePosition, .imageOnly)
                first.receive(PaneStatus(text: "80 cols × 24 rows", kind: .geometry))
                XCTAssertTrue(window.firstResponder === first.terminal)
                XCTAssertNil(button.target)
            }
        }
    }

    @MainActor func testHiddenAndAgentStatusesNeverMountGlass() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 24), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let capsule = PaneStatusCapsule()
        window.contentView = capsule
        XCTAssertTrue(capsule.isHidden)
        XCTAssertFalse(capsule.subviews.contains { $0 is NSGlassEffectView })
        let target = NSObject(), button = capsule.reclaimButton
        let agent = PaneStatus(text: "Agent controls input", kind: .agent)
        capsule.show(agent, label: agent.display, reclaimTarget: target)
        window.layoutIfNeeded()
        XCTAssertFalse(capsule.glassBacked)
        XCTAssertFalse(capsule.subviews.contains { $0 is NSGlassEffectView })
        let parent = try XCTUnwrap(button.superview)
        XCTAssertTrue(button.window === window)
        XCTAssertTrue(window.makeFirstResponder(button))
        capsule.show(agent, label: agent.display, reclaimTarget: target)
        XCTAssertTrue(button.superview === parent)
        XCTAssertTrue(window.firstResponder === button)
        XCTAssertTrue(button.target === target)
        XCTAssertEqual(button.accessibilityIdentifier(), "pane-status-reclaim")
        XCTAssertEqual(button.accessibilityLabel(), "Reclaim terminal control")

        capsule.show(nil, label: "80 cols × 24 rows", reclaimTarget: target)
        XCTAssertTrue(capsule.isHidden)
        XCTAssertFalse(window.firstResponder === button)
        XCTAssertTrue(button.isHidden)
        XCTAssertNil(button.target)
        XCTAssertEqual(capsule.label.stringValue, "80 cols × 24 rows")
        XCTAssertFalse(capsule.subviews.contains { $0 is NSGlassEffectView })
    }

    @MainActor func testGlassFollowsStatusAndDisplayPreferencesWithoutMovingUnchangedContent() throws {
        _ = NSApplication.shared
        let window = StatusWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 24), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var prefersGlass = false
        let capsule = PaneStatusCapsule()
        capsule.prefersGlass = { prefersGlass }
        window.contentView = capsule
        let notice = PaneStatus(text: "Copied", kind: .notice)
        let failure = PaneStatus(text: "Input failed", kind: .failure)
        let agent = PaneStatus(text: "Agent controls input", kind: .agent)
        let target = NSObject()
        capsule.show(notice, label: notice.display, reclaimTarget: target)
        let solid = try XCTUnwrap(capsule.subviews.compactMap { $0 as? SolidChromeView }.first)
        window.layoutIfNeeded()
        let pins = solid.constraints.count, backgroundPins = capsule.constraints.count
        for fallback in [agent, notice] {
            prefersGlass = true
            capsule.show(notice, label: notice.display, reclaimTarget: target)
            window.layoutIfNeeded()
            let glass = try XCTUnwrap(capsule.subviews.compactMap { $0 as? NSGlassEffectView }.first)
            let content = try XCTUnwrap(glass.contentView)
            XCTAssertTrue(capsule.label.isDescendant(of: content))
            XCTAssertTrue(capsule.label.window === window)
            XCTAssertGreaterThan(capsule.label.frame.width, 0)
            XCTAssertTrue(capsule.reclaimButton.isHidden)
            XCTAssertNil(capsule.reclaimButton.target)
            capsule.show(failure, label: failure.display, reclaimTarget: target)
            XCTAssertTrue(glass.contentView === content)
            XCTAssertNotNil(glass.tintColor)

            prefersGlass = fallback.kind == .agent
            capsule.show(fallback, label: fallback.display, reclaimTarget: target)
            window.layoutIfNeeded()
            XCTAssertFalse(capsule.glassBacked)
            XCTAssertNil(glass.superview)
            XCTAssertNil(glass.contentView)
            XCTAssertTrue(content.superview === solid)
            XCTAssertEqual(capsule.constraints.count, backgroundPins)
            XCTAssertEqual(solid.constraints.count, pins)
            XCTAssertEqual(capsule.reclaimButton.target === target, fallback.kind == .agent)
        }
        prefersGlass = true
        capsule.show(notice, label: notice.display, reclaimTarget: target)
        XCTAssertTrue(capsule.glassBacked)
        capsule.show(PaneStatus(text: "Hidden", kind: .notice, display: ""), label: "", reclaimTarget: target)
        XCTAssertTrue(capsule.isHidden)
        XCTAssertNil(capsule.shown)
        XCTAssertFalse(capsule.glassBacked)
        XCTAssertFalse(capsule.subviews.contains { $0 is NSGlassEffectView })
    }

    @MainActor func testMovingPaneDropsItsOverlayAndRestoresOnlyUnexpiredStatus() throws {
        _ = NSApplication.shared
        let window = StatusWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let pane = try TerminalPane(headless: true)
        defer { pane.terminal.shutdown(); window.close() }
        var now = 0.0
        pane.clock = { now }
        let badge = pane.capsule
        badge.prefersGlass = { true }
        window.contentView = pane
        pane.receive(PaneStatus(text: "Syncing", kind: .notice))
        window.layoutIfNeeded()
        XCTAssertEqual(badge.shown?.display, "Syncing")
        XCTAssertTrue(badge.glassBacked)
        XCTAssertFalse(badge.hasAmbiguousLayout)
        XCTAssertGreaterThanOrEqual(badge.label.frame.width, badge.label.intrinsicContentSize.width)
        let shortWidth = badge.frame.width
        XCTAssertLessThan(shortWidth, badge.label.intrinsicContentSize.width + 32)
        pane.receive(PaneStatus(text: String(repeating: "Updating… ", count: 32), kind: .notice))
        window.layoutIfNeeded()
        XCTAssertGreaterThan(badge.frame.width, shortWidth)
        XCTAssertLessThanOrEqual(badge.frame.width, 440)
        XCTAssertLessThan(badge.label.frame.width, badge.label.intrinsicContentSize.width)
        window.contentView = nil
        XCTAssertNil(pane.window)
        XCTAssertTrue(badge.isHidden)
        XCTAssertFalse(badge.glassBacked)
        pane.receive(PaneStatus(text: "Copied", kind: .notice))
        pane.accessibilityDisplayChanged()
        XCTAssertTrue(badge.isHidden)
        XCTAssertFalse(badge.glassBacked)
        XCTAssertEqual(badge.label.stringValue, "Copied")
        now += 1
        window.contentView = pane
        XCTAssertEqual(badge.shown?.display, "Copied")
        XCTAssertTrue(badge.glassBacked)
        window.contentView = nil
        now += PaneStatusSchedule.noticeDuration
        window.contentView = pane
        XCTAssertTrue(badge.isHidden)
        XCTAssertFalse(badge.glassBacked)

        window.setContentSize(NSSize(width: 280, height: 200))
        pane.receive(PaneStatus(text: String(repeating: "Error ", count: 24), kind: .problem))
        window.layoutIfNeeded()
        XCTAssertTrue(badge.glassBacked)
        XCTAssertLessThanOrEqual(badge.frame.width, pane.bounds.width - 16)
        XCTAssertGreaterThan(badge.label.frame.width, 0)
        pane.receive(PaneStatus(text: "Agent controls input", kind: .agent))
        XCTAssertTrue(badge.reclaimButton.target === pane.terminal)
        window.contentView = nil
        XCTAssertNil(badge.reclaimButton.target)
        window.contentView = pane
        window.layoutIfNeeded()
        XCTAssertTrue(badge.reclaimButton.target === pane.terminal)
        XCTAssertFalse(badge.reclaimButton.isHidden)
        XCTAssertFalse(badge.glassBacked)
        XCTAssertTrue(window.makeFirstResponder(badge.reclaimButton))
        pane.receive(PaneStatus(text: "80 cols × 24 rows", kind: .geometry))
        XCTAssertTrue(badge.isHidden)
        XCTAssertTrue(window.firstResponder === pane.terminal)
    }

    @MainActor func testStatusFloatsOverTheTerminalAndProgramsCannotLookLikeTheHost() async throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        let pane = try XCTUnwrap(controller.panes.first)
        controller.window?.layoutIfNeeded()
        XCTAssertEqual(pane.terminal.frame, pane.bounds, "no row is reserved below the terminal")
        XCTAssertTrue(pane.capsule.isHidden, "nothing to report, nothing shown")
        // A program claims to be in control; it stays an unverified program report.
        let spoof = "\u{1b}]771;{\"status\":{\"text\":\"Controlled by agent · Edit → Reclaim Terminal Control\",\"tone\":\"info\"}}\u{07}"
        _ = try pane.terminal.session.call("feed", ["text": spoof])
        try await waitUntil(controller) { pane.capsule.shown?.kind == .program }
        XCTAssertFalse(pane.capsule.isHidden)
        XCTAssertTrue(pane.capsule.reclaimButton.isHidden, "only the host's lease offers Reclaim")
        XCTAssertNil(pane.capsule.hitTest(NSPoint(x: 4, y: 4)), "program reports let clicks through to the terminal")
        XCTAssertEqual(pane.status.accessibilityLabel()?.hasPrefix("Program reports, unverified: "), true)
        XCTAssertEqual(pane.terminal.frame, pane.bounds, "a status appearing does not resize the terminal")
        // The host's own lease is the only source of the agent style.
        _ = try pane.terminal.session.acquireControl(actor: "codex")
        try await waitUntil(controller) { pane.capsule.shown?.kind == .agent }
        XCTAssertEqual(pane.capsule.shown?.kind, .agent)
        XCTAssertFalse(pane.capsule.reclaimButton.isHidden)
        XCTAssertTrue(pane.capsule.reclaimButton.target === pane.terminal)
        XCTAssertEqual(pane.capsule.reclaimButton.action, #selector(TerminalView.reclaimAgentControl(_:)))
        XCTAssertEqual(pane.status.stringValue, "Agent controls input")
        XCTAssertEqual(pane.status.accessibilityLabel(), "AkiTTY: Agent controls input")
        XCTAssertFalse(pane.capsule.glassBacked)
        // The capsule sizes to its content: wide enough for the text and Reclaim, never the whole pane.
        pane.layoutSubtreeIfNeeded()
        let button = pane.capsule.reclaimButton.convert(pane.capsule.reclaimButton.bounds, to: pane.capsule)
        XCTAssertGreaterThan(pane.capsule.frame.width, pane.status.intrinsicContentSize.width + pane.capsule.reclaimButton.intrinsicContentSize.width)
        XCTAssertLessThanOrEqual(pane.capsule.frame.width, 440)
        XCTAssertLessThan(pane.capsule.frame.width, pane.bounds.width - 16)
        XCTAssertTrue(pane.capsule.bounds.insetBy(dx: -0.5, dy: -0.5).contains(button), "Reclaim \(button) inside \(pane.capsule.bounds)")
        XCTAssertGreaterThan(button.width, 0)
        pane.capsule.reclaimButton.performClick(nil)
        try await waitUntil(controller) { pane.capsule.shown?.kind == .program }
        XCTAssertEqual(try pane.terminal.session.shellState().control?.agent, false)
        XCTAssertTrue(controller.window?.firstResponder === pane.terminal)

        // Ending the lease without clicking Reclaim only returns focus if the button owned it.
        let lease = try pane.terminal.session.acquireControl(actor: "codex")
        try await waitUntil(controller) { pane.capsule.shown?.kind == .agent }
        XCTAssertTrue(controller.window?.makeFirstResponder(pane.capsule.reclaimButton) == true)
        try pane.terminal.session.releaseControl(lease)
        try await waitUntil(controller) { pane.capsule.shown?.kind == .program }
        XCTAssertTrue(controller.window?.firstResponder === pane.terminal)
        let other = try controller.splitPane(containing: pane.terminal)
        XCTAssertTrue(controller.window?.makeFirstResponder(other) == true)
        let background = try pane.terminal.session.acquireControl(actor: "codex")
        try await waitUntil(controller) { pane.capsule.shown?.kind == .agent }
        try pane.terminal.session.releaseControl(background)
        try await waitUntil(controller) { pane.capsule.shown?.kind == .program }
        XCTAssertTrue(controller.window?.firstResponder === other)
    }

    func testReducedTransparencyAndContrastUseAnOpaqueCapsule() {
        XCTAssertTrue(PaneStatusCapsule.usesGlass(reduceTransparency: false, increaseContrast: false))
        XCTAssertFalse(PaneStatusCapsule.usesGlass(reduceTransparency: true, increaseContrast: false))
        XCTAssertFalse(PaneStatusCapsule.usesGlass(reduceTransparency: false, increaseContrast: true))
        XCTAssertEqual(PaneFocusVeil.veilOpacity(increaseContrast: true), 0, "Increase Contrast never lowers text contrast")
        XCTAssertGreaterThan(PaneFocusVeil.outlineOpacity(increaseContrast: true), PaneFocusVeil.outlineOpacity(increaseContrast: false))
    }

    @MainActor func testRendererFallbackKeepsItsWarningAndTheReclaimAction() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let window = NSWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = terminal; window.orderFront(nil)
        defer { terminal.shutdown(); window.close() }
        let capsule = PaneStatusCapsule()
        terminal.onPaneStatus = { [weak terminal] in capsule.show($0, label: $0.display, reclaimTarget: terminal) }
        terminal.poll()
        for _ in 0..<100 where capsule.shown?.kind != .problem { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(capsule.shown?.kind, .problem)
        XCTAssertEqual(capsule.label.stringValue, "Software rendering")
        XCTAssertTrue(capsule.label.toolTip?.hasPrefix("Software rendering:") == true)
        XCTAssertEqual(capsule.label.accessibilityHelp(), capsule.label.toolTip)
        XCTAssertTrue(capsule.reclaimButton.isHidden)

        _ = try terminal.session.acquireControl(actor: "test")
        terminal.poll()
        for _ in 0..<100 where capsule.shown?.kind != .agent { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(capsule.shown?.kind, .agent)
        XCTAssertEqual(capsule.label.stringValue, "Agent controls input · Software rendering")
        XCTAssertTrue(capsule.label.toolTip?.contains("Software rendering:") == true)
        XCTAssertFalse(capsule.reclaimButton.isHidden)
    }

    @MainActor func testFocusedPaneIsOutlinedAndOthersDimmedOnlyInSplitTabs() async throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        let first = try XCTUnwrap(controller.panes.first)
        controller.refreshPaneFocus(animated: false)
        XCTAssertEqual(first.veil.state, .plain, "a lone pane needs no focus mark")
        let second = try controller.splitPane(containing: first.terminal)
        controller.window?.makeFirstResponder(second)
        controller.refreshPaneFocus(animated: false)
        let secondPane = try XCTUnwrap(controller.panes.first { $0.terminal === second })
        XCTAssertEqual(secondPane.veil.state, .focused)
        XCTAssertEqual(first.veil.state, .dimmed)
        XCTAssertNil(first.veil.hitTest(NSPoint(x: 5, y: 5)), "a click on a dimmed pane reaches the terminal")
        // A change to Increase Contrast or Reduce Transparency restyles in place and keeps each pane's state.
        controller.accessibilityDisplayChanged()
        XCTAssertEqual(first.veil.state, .dimmed)
        XCTAssertEqual(secondPane.veil.state, .focused)
        XCTAssertEqual(secondPane.veil.layer?.borderWidth, NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 2 : 1)
        controller.perform(.nextPane)
        XCTAssertTrue(controller.window?.firstResponder === first.terminal, "next pane wraps to the first")
        XCTAssertEqual(first.veil.state, .focused)
        XCTAssertEqual(secondPane.veil.state, .dimmed)
        controller.perform(.previousPane)
        XCTAssertTrue(controller.window?.firstResponder === second)
        // Another tab with one pane shows no marks; the split tab keeps its own.
        try controller.newTab()
        XCTAssertEqual(controller.panes.last?.veil.state, .plain)
    }

    @MainActor func testTabNavigationWrapsAtBothEnds() throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        try controller.newTab(); try controller.newTab()
        let index = { controller.tabs.selectedTabViewItem.map { controller.tabs.indexOfTabViewItem($0) } }
        XCTAssertEqual(index(), 2)
        controller.perform(.nextTab)
        XCTAssertEqual(index(), 0)
        controller.perform(.previousTab)
        XCTAssertEqual(index(), 2)
        controller.perform(.previousTab)
        XCTAssertEqual(index(), 1)
    }

    // MARK: Title bar

    @MainActor func testTabsSitInTheTitleBarAndStayClickable() throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        let window = try XCTUnwrap(controller.window)
        try controller.newTab()
        window.layoutIfNeeded()
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertEqual(window.title, "AkiTTY", "the title stays set for the Window menu and assistive technology")
        let chip = try XCTUnwrap(controller.tabChips.first)
        let chipFrame = chip.convert(chip.bounds, to: nil)
        XCTAssertGreaterThan(chipFrame.minY, window.contentLayoutRect.maxY - 1, "the tab row shares the title bar")
        if let zoom = window.standardWindowButton(.zoomButton), let superview = zoom.superview {
            XCTAssertGreaterThan(chipFrame.minX, superview.convert(zoom.frame, to: nil).maxX, "tabs clear the window buttons")
        }
        // The title bar must route every tab surface through the same drag handler.
        let frameView = try XCTUnwrap(window.contentView?.superview)
        func hitAtCenter(of view: NSView) -> NSView? {
            let center = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            return frameView.hitTest(frameView.convert(center, from: nil))
        }
        chip.activity = .working(pixels: nil, width: 0, height: 0)
        window.layoutIfNeeded()
        let labels = chip.subviews.compactMap { $0 as? NSTextField }
        let title = try XCTUnwrap(labels.first { $0.stringValue == chip.label })
        let shortcut = try XCTUnwrap(labels.first { $0.stringValue == chip.shortcut })
        for surface in [title, shortcut, chip.activityMark, chip.closeButton] {
            XCTAssertFalse(surface.bounds.isEmpty)
            let hit = try XCTUnwrap(hitAtCenter(of: surface))
            XCTAssertTrue(hit === chip, "hit \(hit)")
            XCTAssertFalse(hit.mouseDownCanMoveWindow)
            XCTAssertTrue(hit.acceptsFirstMouse(for: nil))
        }
        // The top of the tab face, clear of its labels; the chip's top rows above it are the window's resize edge.
        let padding = chip.convert(NSPoint(x: chip.bounds.midX, y: chip.bounds.midY + TabChip.faceHeight / 2 - 1), to: nil)
        let paddingHit = try XCTUnwrap(frameView.hitTest(frameView.convert(padding, from: nil)))
        XCTAssertTrue(paddingHit === chip)
        let firstPress = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: padding, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertTrue(paddingHit.acceptsFirstMouse(for: firstPress))
        // A real drag is claimed by the window server before any hit test: it moves the window everywhere in the title
        // bar except the rectangles AppKit reports as opaque for moves, which a plain view never reports.
        // A missing selector fails rather than skipping, so an AppKit change cannot silently retire this check.
        let opaqueForMove = NSSelectorFromString("_opaqueRectForWindowMoveWhenInTitlebar")
        XCTAssertTrue(chip.responds(to: opaqueForMove), """
            AppKit no longer has -_opaqueRectForWindowMoveWhenInTitlebar. Probe how it now tells the window server which \
            title-bar views to leave alone, and check that a real pointer drag still reorders tabs.
            """)
        func opaqueRect(_ view: NSView) -> NSRect {
            guard view.responds(to: opaqueForMove) else { return .zero }
            typealias OpaqueRect = @convention(c) (AnyObject, Selector) -> NSRect
            return unsafeBitCast(view.method(for: opaqueForMove), to: OpaqueRect.self)(view, opaqueForMove)
        }
        let bar = try XCTUnwrap(chip.superview?.superview)
        for tab in controller.tabChips {
            // AppKit reports a control only while both hold; either one off and a real drag moves the window again.
            XCTAssertTrue(tab.isEnabled); XCTAssertTrue(tab.acceptsFirstResponder)
            XCTAssertTrue(opaqueRect(tab).contains(tab.bounds), "a drag on the tab must reach it, not move the window: \(opaqueRect(tab))")
            // The chip fills the title-bar row, so no strip point above or below a tab is left to move the window.
            XCTAssertEqual(tab.frame.height, bar.bounds.height, accuracy: 0.5)
        }
        let first = controller.tabChips[0], second = controller.tabChips[1]
        XCTAssertEqual(first.frame.maxX, second.frame.minX, accuracy: 0.5, "neighbouring tabs leave no gap that moves the window")
        // The window's whole region, as AppKit sends it to the window server, covers every tab and not the free space.
        window.orderFront(nil); defer { window.orderOut(nil) }
        window.displayIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let dragArea = try XCTUnwrap(descendants(frameView).first { $0 is TitlebarDragArea })
        let covered = try TitlebarRegion(window)
        for tab in controller.tabChips { XCTAssertTrue(covered.contains(tab), "the window server would move the window from \(tab.label)") }
        XCTAssertFalse(covered.contains(dragArea), "the free title bar must still move the window")
        XCTAssertTrue(opaqueRect(dragArea).isEmpty)
        XCTAssertFalse(chip.canBecomeKeyView, "Full Keyboard Access must not tab onto a chip")
        XCTAssertFalse(chip.isAccessibilitySelectorAllowed(#selector(NSView.setAccessibilityFocused(_:))))
        XCTAssertTrue(chip.isAccessibilitySelectorAllowed(#selector(NSView.accessibilityPerformPress)))
        let selected = try XCTUnwrap(controller.tabChips.last)
        // Pressing, nudging and releasing the selected tab leaves keyboard focus in its terminal, in the key window.
        window.makeKeyAndOrderFront(nil)
        let terminal = try XCTUnwrap(controller.selectedPane)
        window.makeFirstResponder(terminal)
        let selectedPadding = selected.convert(NSPoint(x: selected.bounds.midX, y: selected.bounds.midY + TabChip.faceHeight / 2 - 1), to: nil)
        for (type, dx) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseDragged, 2), (.leftMouseUp, 2)] {
            let location = NSPoint(x: selectedPadding.x + dx, y: selectedPadding.y)
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        XCTAssertFalse(window.firstResponder === selected)
        XCTAssertTrue(window.firstResponder === terminal, "first responder \(String(describing: window.firstResponder))")
        // Anything that still tries to focus a chip leaves typing with the terminal once the call returns.
        window.makeFirstResponder(selected)
        XCTAssertFalse(window.firstResponder === selected)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(window.firstResponder === terminal, "first responder \(String(describing: window.firstResponder))")
        XCTAssertTrue(hitAtCenter(of: selected.closeButton) === selected.closeButton)
        // Terminal content starts below the title bar.
        let tabsFrame = controller.tabs.convert(controller.tabs.bounds, to: nil)
        XCTAssertLessThanOrEqual(tabsFrame.maxY, window.contentLayoutRect.maxY + 0.5)
    }

    @MainActor func testCompactTabsKeepSpaceForTheTitle() throws {
        _ = NSApplication.shared
        let chip = TabChip()
        chip.label = "project with a long descriptive title"
        chip.shortcut = "⌘1"
        chip.activity = .blocked
        let title = try XCTUnwrap(chip.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == chip.label })
        let shortcut = try XCTUnwrap(chip.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == chip.shortcut })
        for shared in [false, true, false] {
            chip.sharedWithPhone = shared
            for width: CGFloat in [240, 120, 119, 100, 84, 83, 64, 63, 56, 64, 83, 84, 119, 120, 240] {
                chip.frame = NSRect(x: 0, y: 0, width: width, height: 32)
                chip.layoutSubtreeIfNeeded()
                let context = "title at \(width) points, shared: \(shared)"
                XCTAssertGreaterThanOrEqual(title.frame.width, 12, context)
                XCTAssertLessThanOrEqual(title.frame.maxX, chip.bounds.maxX - 6, context)
                XCTAssertFalse(title.frame.intersects(chip.closeButton.frame), context)
                if !chip.activityMark.isHidden {
                    XCTAssertFalse(title.frame.intersects(chip.activityMark.frame), context)
                }
                if !chip.sharedMark.isHidden {
                    XCTAssertFalse(title.frame.intersects(chip.sharedMark.frame), context)
                }
                XCTAssertEqual(shortcut.isHidden, width < 120, context)
                if !shortcut.isHidden {
                    XCTAssertFalse(title.frame.intersects(shortcut.frame), context)
                    if !chip.activityMark.isHidden { XCTAssertFalse(chip.activityMark.frame.intersects(shortcut.frame), context) }
                    if !chip.sharedMark.isHidden { XCTAssertFalse(chip.sharedMark.frame.intersects(shortcut.frame), context) }
                }
                XCTAssertEqual(chip.sharedMark.isHidden, !shared || width < 64, context)
                XCTAssertEqual(chip.activityMark.isHidden, width < (shared && width >= 64 ? 84 : 64), context)
                XCTAssertTrue(chip.accessibilityLabel()?.contains("project") == true)
                XCTAssertTrue(chip.accessibilityLabel()?.contains("program reports waiting for you") == true)
            }
        }
        chip.shortcut = ""
        chip.frame.size.width = 72
        chip.layoutSubtreeIfNeeded()
        chip.sharedWithPhone = true
        chip.activity = .none
        chip.activity = .blocked
        chip.layoutSubtreeIfNeeded()
        XCTAssertTrue(chip.activityMark.isHidden)
        XCTAssertFalse(chip.sharedMark.isHidden)
        XCTAssertFalse(title.frame.intersects(chip.sharedMark.frame))
        chip.sharedWithPhone = false
        chip.layoutSubtreeIfNeeded()
        XCTAssertFalse(chip.activityMark.isHidden)
        XCTAssertFalse(title.frame.intersects(chip.activityMark.frame))
    }

    @MainActor func testTabsLeaveTitleBarSpaceToMoveTheWindow() throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        let window = try XCTUnwrap(controller.window)
        window.layoutIfNeeded()
        let chip = try XCTUnwrap(controller.tabChips.first)
        XCTAssertEqual(chip.frame.width, TabChip.maximumWidth, accuracy: 1, "a lone tab takes a tab's width, not the whole bar")
        // The space past the tabs and the + button belongs to the window.
        let frameView = try XCTUnwrap(window.contentView?.superview)
        let chipFrame = chip.convert(chip.bounds, to: nil)
        let empty = NSPoint(x: window.frame.width - 60, y: chipFrame.midY)
        let hit = try XCTUnwrap(frameView.hitTest(frameView.convert(empty, from: nil)))
        XCTAssertTrue(hit is TitlebarDragArea || hit is TitlebarStrip, "hit \(hit)")
        XCTAssertFalse(hit.mouseDownCanMoveWindow, "the strip handles the drag so a double-click can zoom")
        XCTAssertTrue(hit.acceptsFirstMouse(for: nil), "a background window moves on its first click, as with a title bar")
        // Many tabs share the bar and shrink below the cap.
        for _ in 0..<6 { try controller.newTab() }
        window.layoutIfNeeded()
        XCTAssertTrue(controller.tabChips.allSatisfy { $0.frame.width < TabChip.maximumWidth && $0.frame.width >= 64 })
        let widths = controller.tabChips.map(\.frame.width)
        XCTAssertLessThan((widths.max() ?? 0) - (widths.min() ?? 0), 1.5, "tabs stay equal")
    }

    @MainActor func testChromeTakesTheFocusedPaneBackground() throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        let pane = try XCTUnwrap(controller.panes.first)
        let background = try XCTUnwrap(NSColor(cgColor: pane.terminal.renderAppearance.backgroundColor))
        XCTAssertEqual(controller.chromeBackground, background)
        XCTAssertEqual(controller.window?.backgroundColor, background)
        XCTAssertEqual(controller.window?.appearance?.name, TerminalWindow.isDark(background) ? .darkAqua : .aqua)
        XCTAssertTrue(TerminalWindow.isDark(TerminalTheme.named("akitty-dark").backgroundColor))
        XCTAssertFalse(TerminalWindow.isDark(TerminalTheme.named("akitty-light").backgroundColor))
        XCTAssertTrue(TerminalWindow.isDark(TerminalTheme.named("solarized-dark").backgroundColor))
    }

    func testDoubleClickFollowsTheSystemSetting() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "akitty-double-click-\(UUID().uuidString)"))
        XCTAssertEqual(TitlebarStrip.doubleClickAction(defaults), .zoom)
        defaults.set("Minimize", forKey: "AppleActionOnDoubleClick")
        XCTAssertEqual(TitlebarStrip.doubleClickAction(defaults), .minimize)
        defaults.set("None", forKey: "AppleActionOnDoubleClick")
        XCTAssertEqual(TitlebarStrip.doubleClickAction(defaults), .none)
        defaults.set("Fill", forKey: "AppleActionOnDoubleClick")
        XCTAssertEqual(TitlebarStrip.doubleClickAction(defaults), .zoom)
    }

    @MainActor func testOnlyTabReadsAsTheWindowTitle() throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        XCTAssertEqual(controller.tabChips.first?.isSole, true)
        XCTAssertEqual(controller.tabChips.first?.shortcut, "")
        XCTAssertEqual(controller.tabChips.first?.label, "AkiTTY")
        try controller.newTab()
        XCTAssertEqual(controller.tabChips.map(\.isSole), [false, false])
        XCTAssertEqual(controller.tabChips.map(\.shortcut), ["⌘1", "⌘2"])
    }

    // MARK: Commands

    @MainActor func testRustCatalogAndNativeCommandsStayInStep() {
        let provider = CommandProvider()
        let ids = provider.search("").map(\.id)
        XCTAssertNil(provider.warning)
        XCTAssertEqual(ids, NativeCommand.allCases, "Rust and native commands retain one declaration order")
        for descriptor in provider.search("") {
            XCTAssertEqual(descriptor.title, descriptor.id.title, "menus and the palette use one name")
            XCTAssertEqual(descriptor.keywords, descriptor.id.keywords, "native fallback searches the same keywords")
            XCTAssertNotNil(NSImage(systemSymbolName: descriptor.id.symbolName, accessibilityDescription: nil), descriptor.id.symbolName)
        }
    }

    @MainActor func testNavigationShortcutsReachTheMenu() throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu
        defer { NSApp.mainMenu = previous }
        let app = AkittyApplication()
        app.makeMenu()
        let menu = try XCTUnwrap(NSApp.mainMenu)
        func key(_ characters: String, _ ignoring: String, _ flags: NSEvent.ModifierFlags, code: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                          characters: characters, charactersIgnoringModifiers: ignoring, isARepeat: false, keyCode: code))
        }
        let arrow = { (code: Int) in AkittyApplication.arrowKey(code) }
        // US layout: Shift turns ] and [ into } and {.
        XCTAssertTrue(menu.performKeyEquivalent(with: try key("}", "}", [.command, .shift], code: 30)), "⇧⌘] shows the next tab")
        XCTAssertTrue(menu.performKeyEquivalent(with: try key("{", "{", [.command, .shift], code: 33)), "⇧⌘[ shows the previous tab")
        // A layout where the brace needs no Shift still reaches the same command.
        XCTAssertTrue(menu.performKeyEquivalent(with: try key("}", "}", [.command], code: 30)))
        XCTAssertTrue(menu.performKeyEquivalent(with: try key(arrow(NSRightArrowFunctionKey), arrow(NSRightArrowFunctionKey), [.command, .option, .function, .numericPad], code: 124)))
        XCTAssertTrue(menu.performKeyEquivalent(with: try key(arrow(NSLeftArrowFunctionKey), arrow(NSLeftArrowFunctionKey), [.command, .option, .function, .numericPad], code: 123)))
        // Plain ⌥→ (word motion) stays with the terminal.
        XCTAssertFalse(menu.performKeyEquivalent(with: try key(arrow(NSRightArrowFunctionKey), arrow(NSRightArrowFunctionKey), [.option, .function, .numericPad], code: 124)))
        let window = try XCTUnwrap(menu.items.compactMap(\.submenu).first { $0.title == "Window" })
        XCTAssertNotNil(window.items.first { $0.title == NativeCommand.nextPane.title })
        for command in [NativeCommand.moveTabLeft, .moveTabRight] {
            let item = try XCTUnwrap(window.item(withTitle: command.title))
            XCTAssertEqual(item.representedObject as? String, command.rawValue)
            XCTAssertEqual(item.keyEquivalent, "")
        }
        let view = try XCTUnwrap(menu.items.compactMap(\.submenu).first { $0.title == "View" })
        XCTAssertEqual(view.items.first { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }?.keyEquivalentModifierMask, [.control, .command])
        let fullScreens = menu.items.compactMap(\.submenu).flatMap(\.items).filter { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }
        XCTAssertEqual(fullScreens.count, 1)
    }

    @MainActor func testPaletteFloatsOverItsWindowAndStepsAsideForSheets() async throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        let window = try XCTUnwrap(controller.window)
        controller.showPalette()
        let palette = try XCTUnwrap(controller.paletteController)
        let panel = try XCTUnwrap(palette.window)
        XCTAssertTrue(panel.parent === window)
        XCTAssertTrue(palette.isPresented)
        XCTAssertNil(window.attachedSheet, "the palette is not a sheet, so it never blocks the window")
        XCTAssertTrue(palette.warning.isHidden, "no implementation note while Rust ranking works")
        XCTAssertEqual(palette.entries.first?.id, .newWindow)
        palette.searchField.stringValue = "next pane"
        palette.refresh()
        XCTAssertEqual(palette.entries.first?.id, .nextPane)
        palette.searchField.stringValue = "zzzz-no-match"
        palette.refresh()
        XCTAssertFalse(palette.emptyState.isHidden)
        // An approval or confirmation sheet arriving on the window dismisses the palette first.
        let alert = NSAlert(); alert.messageText = "Sheet"; alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window) { _ in }
        XCTAssertFalse(palette.isPresented)
        XCTAssertNil(panel.parent)
        window.endSheet(alert.window)
        // With no palette showing, the command opens one; while one shows, it closes it.
        controller.showPalette()
        let second = try XCTUnwrap(controller.paletteController)
        XCTAssertTrue(second.isPresented)
        controller.showPalette()
        XCTAssertFalse(second.isPresented)
    }

    @MainActor func testDismissedPaletteCannotRunAnotherCommand() throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        let window = try XCTUnwrap(controller.window)
        var commands: [NativeCommand] = []
        let palette = PaletteController { commands.append($0) }
        palette.present(over: window)
        XCTAssertTrue(palette.isPresented)
        palette.runSelected()
        XCTAssertFalse(palette.isPresented)
        XCTAssertEqual(commands, [.newWindow])
        palette.runSelected()
        XCTAssertEqual(commands, [.newWindow], "a queued action from the dismissed panel cannot dispatch again")
    }

    // MARK: Attention and appearance

    @MainActor func testAccessibilityDisplayChangeReloadsReduceMotionForOpenTabs() throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        let workspace = NSWorkspace.shared
        let current = workspace.accessibilityDisplayShouldReduceMotion
        controller.reduceMotion = !current
        workspace.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertEqual(controller.reduceMotion, current, "open windows refresh the setting used for every tab's sprite")
    }

    @MainActor func testDockBadgeCountsPendingApprovals() {
        _ = NSApplication.shared
        let tile = NSApp.dockTile
        let previous = tile.badgeLabel
        defer { tile.badgeLabel = previous }
        AkittyApplication.showPendingApprovals(2, on: tile)
        XCTAssertEqual(tile.badgeLabel, "2")
        AkittyApplication.showPendingApprovals(0, on: tile)
        XCTAssertNil(tile.badgeLabel)
        XCTAssertEqual(AkittyApplication().agentRequests.pendingCount, 0)
    }

    func testMatchSystemResolvesToTheLightOrDarkTheme() throws {
        XCTAssertEqual(TerminalTheme.resolved(TerminalTheme.systemID, systemDark: true).id, TerminalTheme.defaultID)
        XCTAssertEqual(TerminalTheme.resolved(TerminalTheme.systemID, systemDark: false).id, TerminalTheme.lightID)
        XCTAssertEqual(TerminalTheme.resolved("solarized-dark", systemDark: false).id, "solarized-dark", "explicit themes ignore the system")
        XCTAssertEqual(TerminalTheme.named("removed-theme").id, TerminalTheme.defaultID)
        var preferences = TerminalPreferences()
        preferences.theme = TerminalTheme.systemID
        XCTAssertNoThrow(try preferences.validated())
    }
}

/// The title-bar region AppKit hands the window server as not for moving the window, read through the private calls
/// AppKit and SkyLight use for it. A real drag anywhere outside it moves the window before the app sees the event, so
/// a tab outside it cannot be dragged. Missing calls throw, so an OS change fails the test instead of skipping it.
@MainActor private struct TitlebarRegion {
    private typealias Blocking = @convention(c) (AnyObject, Selector, NSRect) -> Unmanaged<AnyObject>?
    private typealias NewRegion = @convention(c) (UnsafePointer<CGRect>, UnsafeMutablePointer<OpaquePointer?>) -> Int32
    private typealias DiffRegion = @convention(c) (OpaquePointer, OpaquePointer, UnsafeMutablePointer<OpaquePointer?>) -> Int32
    private typealias IsEmpty = @convention(c) (OpaquePointer) -> Bool
    private typealias Release = @convention(c) (OpaquePointer) -> Int32
    private let region: AnyObject
    private let newRegion: NewRegion, diff: DiffRegion, isEmpty: IsEmpty, release: Release
    init(_ window: NSWindow) throws {
        let skyLight = try XCTUnwrap(dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW))
        func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
            unsafeBitCast(try XCTUnwrap(dlsym(skyLight, name), "SkyLight no longer exports \(name)"), to: type)
        }
        newRegion = try symbol("CGSNewRegionWithRect", NewRegion.self)
        diff = try symbol("CGSDiffRegion", DiffRegion.self)
        isEmpty = try symbol("CGSRegionIsEmpty", IsEmpty.self)
        release = try symbol("CGSReleaseRegion", Release.self)
        let blocking = NSSelectorFromString("_regionForOpaqueViewsBlockingDraggableFrame:")
        XCTAssertTrue(window.responds(to: blocking), "AppKit no longer has -\(NSStringFromSelector(blocking))")
        let draggable = try XCTUnwrap(window.value(forKey: "_draggableFrame") as? NSRect)
        let call = unsafeBitCast(window.method(for: blocking), to: Blocking.self)
        region = try XCTUnwrap(call(window, blocking, draggable)?.takeUnretainedValue())
    }
    /// True when the view's whole frame lies inside the region.
    func contains(_ view: NSView) -> Bool {
        var rect = view.convert(view.bounds, to: nil), piece: OpaquePointer?, rest: OpaquePointer?
        guard newRegion(&rect, &piece) == 0, let piece else { return false }
        defer { _ = release(piece) }
        return withExtendedLifetime(region) {
            guard diff(piece, OpaquePointer(Unmanaged.passUnretained(region).toOpaque()), &rest) == 0, let rest else { return false }
            defer { _ = release(rest) }
            return isEmpty(rest)
        }
    }
}

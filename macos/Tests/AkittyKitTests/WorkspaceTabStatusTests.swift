import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor func testTabStatusSymbolsUseContrastingInkInBothAppearances() throws {
        _ = NSApplication.shared
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 48, height: 24),
                             styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let content = try XCTUnwrap(panel.contentView)
        content.wantsLayer = true
        let status = WorkspaceTabMark(frame: NSRect(x: 2, y: 5, width: 20, height: 14))
        let activity = TabActivityMark()
        activity.frame = NSRect(x: 29, y: 5, width: 14, height: 14)
        content.addSubview(status)
        content.addSubview(activity)
        // The window's cache alone only exercises the current display. Draw
        // both scales in sRGB so thin strokes are also checked on Retina hosts.
        func bitmap(scale: Int) throws -> NSBitmapImageRep {
            let size = content.bounds.size
            let storage = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let image = try XCTUnwrap(storage.retagging(with: .sRGB))
            image.size = size
            return image
        }
        let cases: [(WorkspaceTabSummary.Mark, TabActivity, CGFloat)] = [
            (.stale, .blocked, 20), (.failed, .reportedError, 20), (.exited, .reportedDone, 20),
            (.disconnected, .blocked, 20), (.pending(64), .reportedError, 20), (.pending(64), .blocked, 12)
        ]
        for (mark, report, width) in cases {
            status.setFrameSize(NSSize(width: width, height: 14))
            // Keep the same mark through a change of appearance.
            status.mark = mark
            activity.activity = report
            for theme in [NSAppearance.Name.aqua, .darkAqua] {
                let appearance = try XCTUnwrap(NSAppearance(named: theme))
                panel.appearance = appearance
                panel.layoutIfNeeded()
                let native = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                for image in [native, try bitmap(scale: 1), try bitmap(scale: 2)] {
                    appearance.performAsCurrentDrawingAppearance {
                        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                        content.cacheDisplay(in: content.bounds, to: image)
                    }
                    let background = try XCTUnwrap(image.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
                    XCTAssertGreaterThan(background.alphaComponent, 0.8)
                    XCTAssertTrue(theme == .darkAqua ? background.greenComponent < 0.4 : background.greenComponent > 0.6)
                    var ink = [0, 0]
                    for y in 0..<image.pixelsHigh {
                        for x in 0..<image.pixelsWide {
                            guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), pixel.alphaComponent > 0.8 else { continue }
                            if theme == .darkAqua ? pixel.greenComponent > 0.6 : pixel.greenComponent < 0.4 {
                                ink[x < image.pixelsWide / 2 ? 0 : 1] += 1
                            }
                        }
                    }
                    let scale = image.pixelsWide / Int(content.bounds.width)
                    XCTAssertGreaterThan(ink[0], 5 * scale * scale, "\(theme) \(mark) width \(width) at \(scale)×")
                    XCTAssertGreaterThan(ink[1], 5 * scale * scale, "\(theme) \(report) at \(scale)×")
                }
            }
        }
    }

    @MainActor func testWorkspaceTabMarksDescribeAllPanesAndKeepShortcutsAndActivitySeparate() throws {
        _ = NSApplication.shared
        typealias Pane = WorkspaceTabSummary.Pane
        let quiet = [Pane(number: 1, state: .notifications, pending: 0), Pane(number: 2, state: .polling, pending: 0)]
        XCTAssertNil(WorkspaceTabSummary(quiet))
        let exited = quiet + [Pane(number: 4, state: .exited, pending: 0)]
        let stale = exited + [Pane(number: 9, state: .stale, pending: 0)]
        let failure = stale + [Pane(number: 17, state: .failed, pending: 0)]
        let pending = failure + [Pane(number: 18, state: .notifications, pending: 8), Pane(number: 20, state: .stale, pending: 8)]
        let lost = pending + [Pane(number: 21, state: .disconnected, pending: 0)]
        for (cases, expected) in [(exited, WorkspaceTabSummary.Mark.exited), (stale, .stale),
                                  (failure, .failed), (lost, .disconnected)] {
            let summary = try XCTUnwrap(WorkspaceTabSummary(cases))
            XCTAssertEqual(summary.mark, expected)
            let name = try XCTUnwrap(expected.symbol)
            XCTAssertNotNil(NSImage(systemSymbolName: name, accessibilityDescription: nil))
            XCTAssertFalse(summary.detail.contains("pending"))
        }
        let summary = try XCTUnwrap(WorkspaceTabSummary(pending))
        XCTAssertEqual(summary.mark, .pending(16))
        XCTAssertEqual(summary.detail, "Pane 4, exited. Pane 9, stale screen. Pane 17, terminal error. Pane 18, 8 pending reviews. Pane 20, 8 pending reviews, stale screen")

        let chip = TabChip()
        chip.label = "project · Pane 1 [tests]"
        chip.labelHelp = chip.label
        chip.shortcut = "⌘1"
        chip.workspaceSummary = summary
        chip.activity = .blocked
        let badge = try XCTUnwrap(chip.workspaceMark)
        let shortcut = try XCTUnwrap(chip.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "⌘1" })
        let title = try XCTUnwrap(chip.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == chip.label })
        chip.workspacePaneNumber = 1
        for width in [240, 119, 80, 72, 70, 64, 55, 45, 36, 120, 240] {
            chip.frame = NSRect(x: 0, y: 0, width: CGFloat(width), height: 32)
            chip.layoutSubtreeIfNeeded()
            XCTAssertFalse(badge.isHidden)
            XCTAssertTrue(chip.bounds.contains(badge.frame))
            let note = "\(width)pt \(chip.frame) mark \(badge.frame) activity \(chip.activityMark.frame) title \(title.frame) close \(chip.closeButton.frame)"
            XCTAssertEqual(chip.activityMark.isHidden, width < 64, note)
            XCTAssertGreaterThanOrEqual(badge.frame.width, 8, note)
            if !chip.activityMark.isHidden { XCTAssertFalse(chip.activityMark.frame.intersects(badge.frame), note) }
            XCTAssertFalse(chip.closeButton.frame.intersects(badge.frame), note)
            if !title.isHidden { XCTAssertFalse(title.frame.intersects(badge.frame), note) }
            XCTAssertEqual(shortcut.isHidden, width < 120)
            if !shortcut.isHidden { XCTAssertFalse(shortcut.frame.intersects(badge.frame)) }
            XCTAssertTrue(chip.toolTip?.contains("⌘1") == true)
            XCTAssertTrue(chip.accessibilityLabel()?.contains(summary.detail) == true)
            if !title.isHidden { XCTAssertTrue(title.stringValue.contains("1"), note) }
        }
        chip.workspaceSummary = nil
        XCTAssertTrue(badge.isHidden)
        XCTAssertEqual(chip.activity, .blocked)
        XCTAssertEqual(chip.toolTip, chip.label)
        XCTAssertFalse(chip.accessibilityLabel()?.contains("pending") == true)
        for width in [80, 64, 42, 120, 240] {
            chip.frame.size.width = CGFloat(width)
            chip.layoutSubtreeIfNeeded()
            XCTAssertFalse(title.isHidden)
            XCTAssertGreaterThanOrEqual(title.frame.width, 8)
            XCTAssertTrue(title.stringValue.contains("1"))
            if !chip.activityMark.isHidden {
                XCTAssertFalse(title.frame.intersects(chip.activityMark.frame))
            }
        }
    }

    @MainActor func testBackgroundTabKeepsOnlyLiveSiblingActivityAcrossStaleAndExitedScreens() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let group = try await client.open(.init(host: nil, name: "activity"), create: true, directory: nil,
                                          instance: nil, allowRequests: false, preferences: .init(), starter: .three)
        let owner = try app.showWorkspaceTerminal(group)
        try await waitForLayout(owner, count: 3)
        let first = try XCTUnwrap(owner.panes.first?.terminal)
        let other = owner.panes[1].terminal
        owner.selectTab(at: 1)
        let chip = try XCTUnwrap(owner.tabChips.first)
        let mark = TabActivity.working(pixels: nil, width: 0, height: 0)
        first.setAgentActivity(.init(agent: "codex", sessionID: "active", state: .working))
        other.setAgentActivity(.init(agent: "codex", sessionID: "second", state: .waiting))
        XCTAssertEqual(chip.activity, .blocked)
        other.applySnapshot(.failure(AkittyError.core("Delayed sibling")))
        XCTAssertEqual(chip.activity, mark)
        XCTAssertEqual(chip.workspaceSummary?.mark, .stale)
        XCTAssertTrue(chip.accessibilityLabel()?.contains("Pane 2, stale screen") == true)
        XCTAssertFalse(chip.toolTip?.contains("Delayed sibling") == true)
        other.applySnapshot(.success(nil))
        XCTAssertNil(chip.workspaceSummary)
        XCTAssertEqual(chip.activity, .blocked)
        other.setAgentActivity(nil)
        XCTAssertEqual(chip.activity, mark)
        first.applySnapshot(.failure(AkittyError.core("Delayed active pane")))
        XCTAssertEqual(chip.activity, .none)
        first.applySnapshot(.success(nil))
        XCTAssertEqual(chip.activity, mark)
        first.send("exit 13\r")
        let final = try await waitForScreen(first) { $0.exited }
        XCTAssertEqual(final.exit_code, 13)
        XCTAssertEqual(chip.activity, .none, "An exit cannot confirm that a turn finished.")
        XCTAssertEqual(chip.workspaceSummary?.mark, .exited)
        XCTAssertTrue(chip.toolTip?.contains("Pane 1, exited") == true)
        other.setAgentActivity(.init(agent: "codex", sessionID: "second", state: .working))
        XCTAssertEqual(chip.activity, mark)
        other.setAgentActivity(nil)
        XCTAssertEqual(chip.activity, .finished)
        XCTAssertEqual(chip.workspaceSummary?.mark, .exited)
        XCTAssertNil(owner.tabChips[1].workspaceSummary)
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 3)
        owner.moveTab(owner.tabs.tabViewItems[0], to: 1)
        XCTAssertNil(owner.tabChips[0].workspaceSummary)
        XCTAssertNil(owner.tabChips[0].toolTip)
        XCTAssertEqual(owner.tabChips[1].workspaceSummary?.mark, .exited)
        XCTAssertTrue(owner.tabChips[1].accessibilityLabel()?.contains("Pane 1, exited") == true)
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 3)
        let session = other.session
        let warning = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertNil(warning)
    }

    @MainActor func testWorkspaceBellSurvivesStaleScreenAndDoneReportCannotMaskWorkingSibling() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let group = try await client.open(.init(host: nil, name: "reports"), create: true, directory: nil,
                                          instance: nil, allowRequests: false, preferences: .init(), starter: .three)
        let owner = try app.showWorkspaceTerminal(group)
        try await waitForLayout(owner, count: 3)
        let worker = owner.panes[0].terminal
        let reporting = owner.panes[1].terminal
        let background = owner.panes[2].terminal
        let other = owner.tabChips[1]
        background.onBell?()
        XCTAssertEqual(other.activity, .bell)
        background.applySnapshot(.failure(AkittyError.core("Delayed")))
        XCTAssertEqual(other.activity, .bell)
        XCTAssertEqual(other.workspaceSummary?.mark, .stale)
        background.applySnapshot(.success(nil))
        XCTAssertEqual(other.activity, .bell)
        background.send("exit 1\r")
        _ = try await waitForScreen(background) { $0.exited }
        XCTAssertEqual(other.activity, .bell)
        XCTAssertEqual(other.workspaceSummary?.mark, .exited)
        reporting.send("printf '\\033]7501;state=done\\007'\r")
        _ = try await waitForScreen(reporting) { $0.program_status?.active?.state == "done" }
        let chip = owner.tabChips[0]
        XCTAssertEqual(chip.activity, .reportedDone)
        worker.setAgentActivity(.init(agent: "codex", sessionID: "active", state: .working))
        XCTAssertEqual(chip.activity, .working(pixels: nil, width: 0, height: 0))
        reporting.applySnapshot(.failure(AkittyError.core("Delayed")))
        XCTAssertEqual(chip.activity, .working(pixels: nil, width: 0, height: 0))
        reporting.applySnapshot(.success(nil))
        worker.setAgentActivity(nil)
        XCTAssertEqual(chip.activity, .reportedDone)
        try XCTUnwrap(worker.session.workspacePane?.attachment).disconnect()
        for _ in 0..<100 where !owner.panes.allSatisfy({ $0.terminal.workspaceDisconnectReported }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(owner.canMoveSelectedTab(.moveTabLeft) || owner.canMoveSelectedTab(.moveTabRight))
        for tab in owner.tabChips {
            XCTAssertEqual(tab.workspaceSummary?.mark, .disconnected)
            XCTAssertEqual(tab.activity, .none)
            XCTAssertFalse(tab.label.contains("🔔"))
        }
    }
}

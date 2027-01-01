import AppKit
import XCTest
@testable import AkittyKit

final class SettingsWindowTests: XCTestCase {
    // These layout checks do not depend on the system's font catalogue.
    private let fonts = SettingsFontChoices(monospaced: ["System Monospaced"], cjk: [])

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        [view].compactMap { $0 as? NSScrollView } + view.subviews.flatMap(scrollViews(in:))
    }

    @MainActor func testVisitingSiriKeepsTheClientNameBeingEditedInAgents() throws {
        _ = NSApplication.shared
        let suite = "SettingsDraft-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PreferencesWindow(updater: UpdateController(), defaults: defaults, fonts: fonts)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        window.setContentSize(NSSize(width: 920, height: 1150))
        let content = try XCTUnwrap(window.contentView)
        func visit(_ tab: SettingsTab) {
            controller.select(tab)
            window.layoutIfNeeded()
            content.layoutSubtreeIfNeeded()
        }
        func clientField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(clientField(in:)).first
        }
        visit(.agents)
        let field = try XCTUnwrap(clientField(in: content))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("Test client", replacementRange: NSRange(location: 0, length: 0))
        window.makeFirstResponder(nil)
        XCTAssertEqual(field.stringValue, "Test client")
        visit(.siri)
        visit(.agents)
        XCTAssertEqual(try XCTUnwrap(clientField(in: content)).stringValue, "Test client")
    }

    /// At the Settings window's minimum size, Sessions is taller than the viewport and must scroll.
    /// Making the window taller must enlarge that viewport. The window itself is resizable.
    @MainActor func testSessionsTabScrollsWhenContentExceedsTheWindowAndTheWindowCanGrow() throws {
        _ = NSApplication.shared
        let suite = "akitty-settings-scroll-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PreferencesWindow(updater: UpdateController(), defaults: defaults, fonts: fonts)
        defer { controller.window?.close() }
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.styleMask.contains(.resizable), "the Settings window must be resizable so a tall tab can be given more room")
        XCTAssertGreaterThanOrEqual(window.contentMinSize.height, 420)
        // Lay out the hosting view without presenting a window or running unrelated app events.
        controller.select(.sessions)
        window.setContentSize(window.contentMinSize)
        window.layoutIfNeeded()

        let scroll = try XCTUnwrap(
            window.contentView.flatMap { view in scrollViews(in: view).max { $0.bounds.width < $1.bounds.width } },
            "Sessions should host a scroll view for the form"
        )
        let document = try XCTUnwrap(scroll.documentView)
        let visible = scroll.contentView.bounds.height
        let contentHeight = max(document.bounds.height, document.frame.height)
        XCTAssertGreaterThan(
            contentHeight, visible,
            "Sessions content is taller than the minimum viewport: document \(contentHeight) visible \(visible)"
        )
        let origin = scroll.contentView.bounds.origin
        let delta: CGFloat = 80
        let targetY = document.isFlipped
            ? min(origin.y + delta, max(0, contentHeight - visible))
            : max(0, origin.y - delta)
        document.scroll(NSPoint(x: origin.x, y: targetY))
        scroll.reflectScrolledClipView(scroll.contentView)
        scroll.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(
            abs(scroll.contentView.bounds.origin.y - origin.y), 0.5,
            "scrolling the Sessions form must move the document: \(scroll.contentView.bounds.origin) vs \(origin)"
        )

        let before = scroll.contentView.bounds.height
        window.setContentSize(NSSize(width: window.contentMinSize.width, height: 900))
        window.layoutIfNeeded()
        let grown = try XCTUnwrap(
            window.contentView.flatMap { view in scrollViews(in: view).max { $0.bounds.width < $1.bounds.width } }
        )
        XCTAssertGreaterThan(grown.contentView.bounds.height, before, "resizing Settings taller must enlarge the Sessions viewport")
    }

    /// At its usual size the window once hid every tab behind the title bar's overflow button.
    @MainActor func testEverySidebarItemIsVisibleAtTheMinimumSize() throws {
        _ = NSApplication.shared
        let suite = "SettingsSidebar-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PreferencesWindow(updater: UpdateController(), defaults: defaults, fonts: fonts)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        window.setContentSize(window.contentMinSize)
        window.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(window.contentMinSize.width, 740)
        XCTAssertGreaterThanOrEqual(window.contentMinSize.height, 420)
        let content = try XCTUnwrap(window.contentView)
        let sidebar = try XCTUnwrap(scrollViews(in: content).compactMap { $0.documentView as? NSTableView }
            .first { $0.numberOfRows == SettingsTab.allCases.count })
        XCTAssertEqual(SettingsTab.allCases.map(\.rawValue),
                       ["Appearance", "Profiles", "Sessions", "Sound", "Keyboard", "Siri", "Agents", "Remote Control", "Updates"])
        XCTAssertEqual(sidebar.rows(in: sidebar.visibleRect).length, SettingsTab.allCases.count)
        XCTAssertTrue(sidebar.visibleRect.contains(sidebar.rect(ofRow: sidebar.numberOfRows - 1)))
        for tab in SettingsTab.allCases {
            controller.select(tab)
            window.layoutIfNeeded()
            XCTAssertEqual(sidebar.selectedRow, SettingsTab.allCases.firstIndex(of: tab))
        }
    }
}

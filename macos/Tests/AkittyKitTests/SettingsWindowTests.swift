import AppKit
import XCTest
@testable import AkittyKit

final class SettingsWindowTests: XCTestCase {
    private func scrollViews(in view: NSView) -> [NSScrollView] {
        [view].compactMap { $0 as? NSScrollView } + view.subviews.flatMap(scrollViews(in:))
    }

    /// At the Settings window's minimum size, Sessions is taller than the viewport and must scroll.
    /// Making the window taller must enlarge that viewport. The window itself is resizable.
    @MainActor func testSessionsTabScrollsWhenContentExceedsTheWindowAndTheWindowCanGrow() throws {
        _ = NSApplication.shared
        let suite = "akitty-settings-scroll-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PreferencesWindow(updater: UpdateController(), defaults: defaults)
        defer { controller.window?.close() }
        let window = try XCTUnwrap(controller.window)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        XCTAssertTrue(window.styleMask.contains(.resizable), "the Settings window must be resizable so a tall tab can be given more room")
        XCTAssertGreaterThanOrEqual(window.contentMinSize.height, 420)
        controller.select(.sessions)
        window.setContentSize(window.contentMinSize)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        window.layoutIfNeeded()

        let scroll = try XCTUnwrap(
            window.contentView.flatMap { view in scrollViews(in: view).max { $0.bounds.height < $1.bounds.height } },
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
        window.setContentSize(NSSize(width: max(window.contentMinSize.width, 720), height: 900))
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        window.layoutIfNeeded()
        let grown = try XCTUnwrap(
            window.contentView.flatMap { view in scrollViews(in: view).max { $0.bounds.height < $1.bounds.height } }
        )
        XCTAssertGreaterThan(grown.contentView.bounds.height, before, "resizing Settings taller must enlarge the Sessions viewport")
    }
}

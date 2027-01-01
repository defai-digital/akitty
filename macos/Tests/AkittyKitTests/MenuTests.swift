import AppKit
import XCTest
@testable import AkittyKit

/// A tunnel that never becomes ready, so a share stays active without launching or contacting anything.
private final class MenuFakeTunnel: RemoteTunnel {
    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (RemoteTunnelError) -> Void) {}
    func stop() {}
    func stopForTermination() {}
}

final class MenuTests: XCTestCase {
    private struct Node: Equatable {
        let title: String
        let key: String
        let modifiers: NSEvent.ModifierFlags
        let hidden: Bool
        let children: [Node]

        init(title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [], hidden: Bool = false, children: [Node] = []) {
            self.title = title; self.key = key; self.modifiers = modifiers; self.hidden = hidden; self.children = children
        }
        init(_ item: NSMenuItem) {
            title = item.isSeparatorItem ? "│" : (item.submenu?.title ?? item.title)
            key = item.keyEquivalent
            modifiers = key.isEmpty ? [] : item.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift])
            hidden = item.isHidden
            // AppKit lists open windows in the Window menu, including ones other tests left behind.
            children = item.submenu?.items.filter { $0.action != #selector(NSWindow.makeKeyAndOrderFront(_:)) }.map { Node($0) } ?? []
        }
    }

    @MainActor private func tree(_ menu: NSMenu) -> [Node] { menu.items.map { Node($0) } }
    @MainActor private func shellMenu() throws -> NSMenu {
        try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Shell" })
    }
    @MainActor private func menuItem(_ action: Selector, in menu: NSMenu) throws -> NSMenuItem {
        try XCTUnwrap(menu.items.first { $0.action == action })
    }
    @MainActor private func allItems(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in [item] + (item.submenu.map { self.allItems($0) } ?? []) }
    }

    @MainActor private func focus(_ window: TerminalWindow, _ terminal: TerminalView) {
        window.window?.makeFirstResponder(terminal)
    }

    @MainActor func testMenuBarSnapshotMatchesDesign() throws {
        _ = NSApplication.shared
        let previousMain = NSApp.mainMenu, previousHelp = NSApp.helpMenu
        let previousWindows = NSApp.windowsMenu, previousServices = NSApp.servicesMenu
        defer {
            NSApp.mainMenu = previousMain; NSApp.helpMenu = previousHelp
            NSApp.windowsMenu = previousWindows; NSApp.servicesMenu = previousServices
        }
        let app = AkittyApplication()
        app.makeMenu()
        let sep = Node(title: "│")
        func item(_ title: String, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [], hidden: Bool = false) -> Node {
            Node(title: title, key: key, modifiers: modifiers, hidden: hidden)
        }
        func submenu(_ title: String, _ children: [Node] = []) -> Node { Node(title: title, children: children) }
        let expected: [Node] = [
            submenu("AkiTTY", [
                item("About AkiTTY"), sep, item("Check for Updates…"), sep,
                item("Settings…", ",", [.command]), item("Make AkiTTY the Default Terminal"), sep,
                submenu("Services"), sep,
                item("Hide AkiTTY", "h", [.command]), item("Hide Others", "h", [.command, .option]), item("Show All"), sep,
                item("Quit AkiTTY", "q", [.command])
            ]),
            submenu("Shell", [
                item("New Window", "n", [.command]), item("New Tab", "t", [.command]),
                submenu("New Window with Profile"), submenu("New Tab with Profile"), sep,
                item("Split Pane", "d", [.command]), item("Close Pane", "w", [.command]),
                item("Restart Terminal", "r", [.command, .shift]), sep,
                item("Share Pane to Remote Control…"), item("Share Pane to New Remote Control Session…", hidden: true), item("Show Remote Control…", hidden: true), item("Stop Sharing", hidden: true),
                item("Share Detached Workspace to Remote Control…"), sep,
                item("New Workspace…"), item("Attach Workspace…"),
                submenu("Current Workspace", [
                    item("Split Workspace Pane Below"),
                    submenu("Move Workspace Pane", [item("To New Tab"), item("To Tab on Left"), item("To Tab on Right")]),
                    item("Label Workspace Pane…"), item("Clear Saved Pane Labels…"), sep,
                    item("Export Workspace Diagnostics…"), sep,
                    item("Detach Workspace"), item("End Workspace…")
                ])
            ]),
            submenu("Edit", [
                item("Undo", "z", [.command]), item("Redo", "z", [.command, .shift]), sep,
                item("Cut", "x", [.command]), item("Copy Selection", "c", [.command]),
                item("Paste Text", "v", [.command]), item("Select All", "a", [.command]), sep,
                item("Find in Scrollback", "f", [.command]), item("Find Next", "g", [.command]),
                item("Find Previous", "g", [.command, .shift]), item("Find in All Terminals", "f", [.command, .option])
            ]),
            submenu("View", [
                item("Command Palette…", "p", [.command, .shift]), sep,
                item("Increase Font Size", "+", [.command]), item("Decrease Font Size", "-", [.command]),
                item("Reset Font Size", "0", [.command]), sep,
                item("Enter Full Screen", "f", [.control, .command])
            ]),
            submenu("Siri", [
                item("Siri and Shortcuts…"), item("Open Shortcuts"), sep,
                item("Open Siri in System Settings…"), item("Siri and Shortcuts Guide…")
            ]),
            submenu("Agent", [
                item("Agent Overview", "a", [.command, .option]),
                item("Next Agent Needing Attention", "a", [.command, .option, .shift]), sep,
                item("New Agent Task…"), item("Review Agent Task…"), item("Resume Agent Conversation"),
                item("Reclaim Terminal Control"), sep,
                item("Enable Local Agent Requests"), item("Review SSH Agent Requests (Preview)…"), sep,
                item("Agent Event Timeline…"), item("Agent Request History…"), item("Export Agent Events…"), sep,
                item("Agent Integrations…")
            ]),
            submenu("Window", [
                item("Minimize", "m", [.command]), item("Zoom"), sep,
                item("Toggle Quick Terminal"), sep,
                item("Show Previous Tab", "{", [.command]), item("Show Next Tab", "}", [.command]),
                item("Move Tab Left"), item("Move Tab Right"),
                item("Focus Previous Pane", AkittyApplication.arrowKey(NSLeftArrowFunctionKey), [.command, .option]),
                item("Focus Next Pane", AkittyApplication.arrowKey(NSRightArrowFunctionKey), [.command, .option]), sep,
                submenu("Window Layouts"), sep,
                item("Bring All to Front"),
                item("Show Tab 1", "1", [.command], hidden: true), item("Show Tab 2", "2", [.command], hidden: true),
                item("Show Tab 3", "3", [.command], hidden: true), item("Show Tab 4", "4", [.command], hidden: true),
                item("Show Tab 5", "5", [.command], hidden: true), item("Show Tab 6", "6", [.command], hidden: true),
                item("Show Tab 7", "7", [.command], hidden: true), item("Show Tab 8", "8", [.command], hidden: true),
                item("Show Last Tab", "9", [.command], hidden: true)
            ]),
            submenu("Help", [
                item("AkiTTY User Guide"), item("Remote Control Guide"), sep, item("Siri and Shortcuts Guide…")
            ])
        ]
        XCTAssertEqual(tree(try XCTUnwrap(NSApp.mainMenu)), expected)
        XCTAssertEqual(NSApp.windowsMenu?.title, "Window")
        XCTAssertEqual(NSApp.helpMenu?.title, "Help")
        XCTAssertEqual(NSApp.servicesMenu?.title, "Services")
        XCTAssertEqual(NSApp.servicesMenu?.supermenu?.title, "AkiTTY")
    }

    @MainActor func testMenuHasNoDuplicateKeyEquivalents() throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu
        defer { NSApp.mainMenu = previous }
        let app = AkittyApplication(); app.makeMenu()
        let items = allItems(try XCTUnwrap(NSApp.mainMenu))
        var seen = Set<String>()
        for item in items where !item.keyEquivalent.isEmpty {
            let modifiers = item.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift])
            let signature = "\(modifiers.rawValue):\(item.keyEquivalent.lowercased())"
            XCTAssertTrue(seen.insert(signature).inserted, "duplicate key equivalent \(item.title) \(signature)")
        }
    }

    @MainActor func testCurrentWorkspaceParentIsAlwaysEnabled() throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu
        defer { NSApp.mainMenu = previous }
        let app = AkittyApplication(); app.makeMenu()
        let shell = try shellMenu()
        let current = try XCTUnwrap(shell.item(withTitle: "Current Workspace"))
        XCTAssertTrue(current.isEnabled)
        XCTAssertTrue(app.validateMenuItem(current))
        shell.delegate?.menuNeedsUpdate?(shell)
        shell.update()
        XCTAssertTrue(current.isEnabled)
    }

    @MainActor func testRemoteMenuItemsFollowShareState() throws {
        _ = NSApplication.shared
        let previousMain = NSApp.mainMenu, previousHelp = NSApp.helpMenu
        let previousWindows = NSApp.windowsMenu, previousServices = NSApp.servicesMenu
        defer {
            NSApp.mainMenu = previousMain; NSApp.helpMenu = previousHelp
            NSApp.windowsMenu = previousWindows; NSApp.servicesMenu = previousServices
        }
        let app = AkittyApplication()
        let windowA = try TerminalWindow(app: app, headless: true)
        let windowB = try TerminalWindow(app: app, headless: true)
        let paneA = try XCTUnwrap(windowA.panes.first?.terminal)
        let paneB = try XCTUnwrap(windowB.panes.first?.terminal)
        let controller = RemoteControlController(candidates: { [paneA, paneB] }, makeTunnel: { MenuFakeTunnel() }, assets: { _ in Data("test".utf8) })
        app.remoteControl = controller
        app.keyTerminalWindow = { windowB }
        defer {
            controller.stop()
            for window in [windowA, windowB] { window.panes.forEach { $0.terminal.shutdown() }; window.window?.close() }
        }
        app.makeMenu()
        let shell = try shellMenu()
        let share = try menuItem(#selector(AkittyApplication.sharePaneToPhone(_:)), in: shell)
        let show = try menuItem(#selector(AkittyApplication.showRemoteControl(_:)), in: shell)
        let stop = try menuItem(#selector(AkittyApplication.stopRemoteControl(_:)), in: shell)
        func refresh() -> Bool {
            shell.delegate?.menuNeedsUpdate?(shell)
            return app.validateMenuItem(share)
        }

        focus(windowB, paneB)
        XCTAssertTrue(refresh())
        XCTAssertEqual(share.title, "Share Pane to Remote Control…")
        XCTAssertNil(share.toolTip)
        XCTAssertTrue(show.isHidden); XCTAssertTrue(stop.isHidden)
        XCTAssertEqual(show.title, "Show Remote Control…"); XCTAssertEqual(stop.title, "Stop Sharing")
        XCTAssertTrue(app.validateMenuItem(show)); XCTAssertTrue(app.validateMenuItem(stop))

        controller.start(for: paneA, anchor: nil)
        XCTAssertTrue(controller.isActive)
        app.keyTerminalWindow = { windowB }
        focus(windowB, paneB)
        XCTAssertTrue(refresh())
        XCTAssertEqual(share.title, "Add Pane to Remote Control")
        XCTAssertFalse(show.isHidden); XCTAssertFalse(stop.isHidden)
        XCTAssertNil(share.toolTip)
        XCTAssertTrue(app.validateMenuItem(show)); XCTAssertTrue(app.validateMenuItem(stop))

        let dock = try XCTUnwrap(app.applicationDockMenu(NSApp))
        let quick = try XCTUnwrap(dock.items.firstIndex { $0.title == "Toggle Quick Terminal" })
        XCTAssertGreaterThan(dock.items.count, quick + 1)
        XCTAssertEqual(dock.items[quick + 1].title, "Stop Remote Control")

        app.keyTerminalWindow = { windowA }
        focus(windowA, paneA)
        XCTAssertFalse(refresh())
        XCTAssertEqual(share.title, "Add Pane to Remote Control")
        XCTAssertNotNil(share.toolTip)

        controller.stop()
        XCTAssertFalse(controller.isActive)
        app.keyTerminalWindow = { windowB }
        focus(windowB, paneB)
        XCTAssertTrue(refresh())
        XCTAssertEqual(share.title, "Share Pane to Remote Control…")
        XCTAssertTrue(show.isHidden); XCTAssertTrue(stop.isHidden)
        let dockAfter = try XCTUnwrap(app.applicationDockMenu(NSApp))
        XCTAssertFalse(dockAfter.items.contains { $0.title == "Stop Remote Control" })
    }

    @MainActor func testRemoteShowAndStopWorkWithoutAKeyTerminalWindow() throws {
        _ = NSApplication.shared
        let previousMain = NSApp.mainMenu, previousHelp = NSApp.helpMenu
        let previousWindows = NSApp.windowsMenu, previousServices = NSApp.servicesMenu
        defer {
            NSApp.mainMenu = previousMain; NSApp.helpMenu = previousHelp
            NSApp.windowsMenu = previousWindows; NSApp.servicesMenu = previousServices
        }
        let app = AkittyApplication()
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let controller = RemoteControlController(candidates: { [terminal] }, makeTunnel: { MenuFakeTunnel() }, assets: { _ in Data("test".utf8) })
        app.remoteControl = controller
        app.keyTerminalWindow = { nil }
        defer { controller.stop(); terminal.shutdown() }
        app.makeMenu()
        let shell = try shellMenu()
        let share = try menuItem(#selector(AkittyApplication.sharePaneToPhone(_:)), in: shell)
        let show = try menuItem(#selector(AkittyApplication.showRemoteControl(_:)), in: shell)
        let stop = try menuItem(#selector(AkittyApplication.stopRemoteControl(_:)), in: shell)
        controller.start(for: terminal, anchor: nil)
        XCTAssertTrue(controller.isActive)
        shell.delegate?.menuNeedsUpdate?(shell)
        XCTAssertEqual(share.title, "Add Pane to Remote Control")
        XCTAssertFalse(app.validateMenuItem(share))
        XCTAssertNotNil(share.toolTip)
        XCTAssertFalse(show.isHidden); XCTAssertFalse(stop.isHidden)
        XCTAssertTrue(app.validateMenuItem(show)); XCTAssertTrue(app.validateMenuItem(stop))
        XCTAssertTrue(controller.isPanelVisible)
        app.showRemoteControl(show)
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertTrue(controller.isSharing(terminal), "Show never adds or removes panes")
        app.stopRemoteControl(stop)
        XCTAssertFalse(controller.isActive)
    }

    @MainActor func testStaleRemoteChoiceNeverAddsOrStartsAShare() throws {
        _ = NSApplication.shared
        let previousMain = NSApp.mainMenu, previousHelp = NSApp.helpMenu
        let previousWindows = NSApp.windowsMenu, previousServices = NSApp.servicesMenu
        defer {
            NSApp.mainMenu = previousMain; NSApp.helpMenu = previousHelp
            NSApp.windowsMenu = previousWindows; NSApp.servicesMenu = previousServices
        }
        let app = AkittyApplication()
        let windowA = try TerminalWindow(app: app, headless: true)
        let windowB = try TerminalWindow(app: app, headless: true)
        let paneA = try XCTUnwrap(windowA.panes.first?.terminal)
        let paneB = try XCTUnwrap(windowB.panes.first?.terminal)
        let controller = RemoteControlController(candidates: { [paneA, paneB] }, makeTunnel: { MenuFakeTunnel() }, assets: { _ in Data("test".utf8) })
        app.remoteControl = controller
        app.keyTerminalWindow = { windowB }
        defer {
            controller.stop()
            for window in [windowA, windowB] { window.panes.forEach { $0.terminal.shutdown() }; window.window?.close() }
        }
        app.makeMenu()
        let shell = try shellMenu()
        let share = try menuItem(#selector(AkittyApplication.sharePaneToPhone(_:)), in: shell)
        let show = try menuItem(#selector(AkittyApplication.showRemoteControl(_:)), in: shell)
        focus(windowB, paneB)
        shell.delegate?.menuNeedsUpdate?(shell)
        XCTAssertTrue(app.validateMenuItem(share))
        XCTAssertEqual(share.title, "Share Pane to Remote Control…")

        // A stale Share choice made during a share only shows the panel.
        controller.start(for: paneA, anchor: nil)
        focus(windowB, paneB)
        app.sharePaneToPhone(share)
        XCTAssertEqual(controller.sharedPaneCount, 1)
        XCTAssertTrue(controller.isSharing(paneA))
        XCTAssertFalse(controller.isSharing(paneB))

        // A stale Add choice after the share ended does nothing.
        focus(windowB, paneB)
        shell.delegate?.menuNeedsUpdate?(shell)
        XCTAssertTrue(app.validateMenuItem(share))
        XCTAssertEqual(share.title, "Add Pane to Remote Control")
        controller.stop()
        focus(windowB, paneB)
        app.sharePaneToPhone(share)
        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(controller.sharedPaneCount, 0)

        // Show never adds the focused pane to an active share.
        controller.start(for: paneA, anchor: nil)
        focus(windowB, paneB)
        shell.delegate?.menuNeedsUpdate?(shell)
        XCTAssertTrue(app.validateMenuItem(share))
        XCTAssertEqual(share.title, "Add Pane to Remote Control")
        app.showRemoteControl(show)
        XCTAssertEqual(controller.sharedPaneCount, 1)
        XCTAssertFalse(controller.isSharing(paneB))
    }

    @MainActor func testCommandZReachesKittyTerminalAndHiddenCommandOneSelectsTab() async throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu
        defer { NSApp.mainMenu = previous }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = root.appendingPathComponent("reader")
        try """
        #!/usr/bin/python3
        import os, tty
        tty.setraw(0)
        os.write(1, b'\\x1b[>1u')
        data = b''
        while not data.endswith(b'!'):
            data += os.read(0, 4096)
        with open('received', 'wb') as output:
            output.write(data[:-1])
        """.write(to: reader, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: reader.path)
        var preferences = TerminalPreferences()
        preferences.shell = reader.path; preferences.directory = root.path; preferences.shellIntegration = false
        let terminal = try TerminalView(headless: false, forceSoftware: true, forceShaderFailure: false, initial: preferences)
        let window = NSWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = terminal
        let app = AkittyApplication(); app.makeMenu()
        defer { terminal.shutdown(); window.close() }
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(terminal)
        let startupDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while terminal.snapshot?.kitty_flags != 1, ContinuousClock.now < startupDeadline {
            terminal.poll()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(terminal.snapshot?.kitty_flags, 1)
        func event(_ chars: String, _ ignoring: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: ignoring,
                isARepeat: false, keyCode: 6))
        }
        XCTAssertTrue(terminal.performKeyEquivalent(with: try event("z", "z", [.command])))
        XCTAssertTrue(terminal.performKeyEquivalent(with: try event("Z", "z", [.command, .shift])))
        terminal.send("!")
        let received = root.appendingPathComponent("received")
        let reportDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: received.path), ContinuousClock.now < reportDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(try String(contentsOf: received, encoding: .utf8), "\u{1b}[122;9u\u{1b}[122;10u")

        let controller = try TerminalWindow(app: app, headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() }; controller.window?.close() }
        try controller.newTab(profile: nil, copyDirectory: false)
        XCTAssertEqual(controller.tabs.numberOfTabViewItems, 2)
        controller.selectTab(at: 1)
        XCTAssertEqual(controller.tabs.indexOfTabViewItem(try XCTUnwrap(controller.tabs.selectedTabViewItem)), 1)
        app.keyTerminalWindow = { controller }
        let tabItem = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Window" }?.item(withTitle: "Show Tab 1"))
        XCTAssertTrue(tabItem.isHidden)
        XCTAssertTrue(tabItem.allowsKeyEquivalentWhenHidden)
        let one = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: controller.window?.windowNumber ?? 0, context: nil, characters: "1", charactersIgnoringModifiers: "1",
            isARepeat: false, keyCode: 18))
        XCTAssertTrue(NSApp.mainMenu?.performKeyEquivalent(with: one) == true)
        XCTAssertEqual(controller.tabs.indexOfTabViewItem(try XCTUnwrap(controller.tabs.selectedTabViewItem)), 0)
    }

    @MainActor func testCommandZUndoesInATextFieldAndSparesTheTerminal() throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu
        defer { NSApp.mainMenu = previous }
        AkittyApplication().makeMenu()
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { terminal.shutdown(); window.close() }
        let content = try XCTUnwrap(window.contentView)
        terminal.frame = NSRect(x: 0, y: 30, width: 400, height: 270)
        content.addSubview(terminal); content.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("typed", replacementRange: editor.selectedRange())
        XCTAssertEqual(field.stringValue, "typed")
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6))
        XCTAssertFalse(terminal.performKeyEquivalent(with: event), "only a focused pane claims ⌘Z")
        let undo = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Edit" }?.item(withTitle: "Undo"))
        // A background test cannot own the key window, so follow the responder chain the menu would use.
        XCTAssertTrue(editor.tryToPerform(try XCTUnwrap(undo.action), with: undo))
        XCTAssertEqual(field.stringValue, "")
    }

    @MainActor func testRemoteSubmenusListPhonesAndRestorePlainItems() throws {
        _ = NSApplication.shared
        let previousMain = NSApp.mainMenu, previousHelp = NSApp.helpMenu
        let previousWindows = NSApp.windowsMenu, previousServices = NSApp.servicesMenu
        defer {
            NSApp.mainMenu = previousMain; NSApp.helpMenu = previousHelp
            NSApp.windowsMenu = previousWindows; NSApp.servicesMenu = previousServices
        }
        let app = AkittyApplication()
        let windowA = try TerminalWindow(app: app, headless: true)
        let windowB = try TerminalWindow(app: app, headless: true)
        let paneA = try XCTUnwrap(windowA.panes.first?.terminal)
        let paneB = try XCTUnwrap(windowB.panes.first?.terminal)
        let paneC = try windowB.splitPane(containing: paneB)
        let controller = RemoteControlController(candidates: { [paneA, paneB, paneC] },
                                                makeTunnel: { MenuFakeTunnel() }, assets: { _ in Data("test".utf8) })
        app.remoteControl = controller
        defer {
            controller.stop()
            for window in [windowA, windowB] { window.panes.forEach { $0.terminal.shutdown() }; window.window?.close() }
        }
        app.makeMenu()
        let shell = try shellMenu()
        XCTAssertEqual(shell.item(withTitle: "Share Pane to New Remote Control Session…")?.isHidden, true)

        controller.start(for: paneA, anchor: nil)
        app.keyTerminalWindow = { windowB }
        focus(windowB, paneC)
        shell.delegate?.menuNeedsUpdate?(shell)
        let another = try XCTUnwrap(shell.item(withTitle: "Share Pane to New Remote Control Session…"))
        let share = try XCTUnwrap(shell.items.first { $0.title == "Add Pane to Remote Control" })
        XCTAssertEqual(shell.index(of: another), shell.index(of: share) + 1)
        XCTAssertEqual(another.action, #selector(AkittyApplication.sharePaneToAnotherPhone(_:)))
        XCTAssertTrue(app.validateMenuItem(another))
        XCTAssertNil(another.toolTip)

        app.keyTerminalWindow = { windowA }
        focus(windowA, paneA)
        shell.delegate?.menuNeedsUpdate?(shell)
        XCTAssertFalse(app.validateMenuItem(another))
        XCTAssertNotNil(another.toolTip)

        app.keyTerminalWindow = { windowB }
        focus(windowB, paneC)
        app.sharePaneToAnotherPhone(another)
        XCTAssertEqual(controller.activeShares.count, 2)
        XCTAssertTrue(controller.isSharing(paneC))
        XCTAssertTrue(controller.isSharing(paneA))
        XCTAssertFalse(controller.isSharing(paneB))
        app.keyTerminalWindow = { windowB }
        focus(windowB, paneB)
        shell.delegate?.menuNeedsUpdate?(shell)

        XCTAssertEqual(share.title, "Add Pane to Remote Control")
        XCTAssertEqual(share.submenu?.items.map(\.title), ["Phone 1", "Phone 2"])
        let show = try XCTUnwrap(shell.items.first { $0.title == "Show Remote Control…" })
        XCTAssertEqual(show.submenu?.items.map(\.title), ["Phone 1", "Phone 2"])
        let stop = try XCTUnwrap(shell.items.first { $0.title == "Stop Sharing" })
        XCTAssertEqual(stop.submenu?.items.map(\.title), ["Phone 1", "Phone 2", "", "Stop All Sharing"])
        XCTAssertTrue(stop.submenu?.items[2].isSeparatorItem == true)
        XCTAssertEqual(stop.submenu?.items.last?.action, #selector(AkittyApplication.stopAllSharing(_:)))
        XCTAssertNotEqual(show.action, #selector(AkittyApplication.showRemoteControl(_:)))
        XCTAssertNotEqual(stop.action, #selector(AkittyApplication.stopRemoteControl(_:)))
        XCTAssertNotEqual(share.action, #selector(AkittyApplication.sharePaneToPhone(_:)))

        let addOne = try XCTUnwrap(share.submenu?.items.first { $0.title == "Phone 1" })
        let addTwo = try XCTUnwrap(share.submenu?.items.first { $0.title == "Phone 2" })
        XCTAssertTrue(app.validateMenuItem(addOne))
        XCTAssertNil(addOne.toolTip)
        XCTAssertTrue(app.validateMenuItem(addTwo))
        XCTAssertNil(addTwo.toolTip)
        XCTAssertTrue(app.validateMenuItem(another))
        XCTAssertNil(another.toolTip)

        // The pane owned by Phone 2 cannot be added to either share, and the pane is already shared.
        focus(windowB, paneC)
        shell.delegate?.menuNeedsUpdate?(shell)
        XCTAssertFalse(app.validateMenuItem(addOne))
        XCTAssertNotNil(addOne.toolTip)
        XCTAssertFalse(app.validateMenuItem(addTwo))
        XCTAssertNotNil(addTwo.toolTip)
        XCTAssertFalse(app.validateMenuItem(another))
        XCTAssertNotNil(another.toolTip)

        // A row whose share ended before it was chosen does nothing.
        let secondShare = controller.shares[1]
        let showTwo = try XCTUnwrap(show.submenu?.items.first { $0.title == "Phone 2" })
        let stopTwo = try XCTUnwrap(stop.submenu?.items.first { $0.title == "Phone 2" })
        controller.stop(secondShare)
        app.stopShare(stopTwo)
        app.showShare(showTwo)
        app.addPaneToShare(addTwo)
        XCTAssertEqual(controller.activeShares.count, 1)
        XCTAssertTrue(controller.isSharing(paneA))
        XCTAssertFalse(controller.isSharing(paneB))
        XCTAssertFalse(controller.isSharing(paneC))

        shell.delegate?.menuNeedsUpdate?(shell)
        XCTAssertEqual(share.title, "Add Pane to Remote Control")
        XCTAssertTrue(share.submenu == nil)
        XCTAssertEqual(share.action, #selector(AkittyApplication.sharePaneToPhone(_:)))
        XCTAssertTrue(show.submenu == nil)
        XCTAssertEqual(show.action, #selector(AkittyApplication.showRemoteControl(_:)))
        XCTAssertFalse(show.isHidden)
        XCTAssertTrue(stop.submenu == nil)
        XCTAssertEqual(stop.action, #selector(AkittyApplication.stopRemoteControl(_:)))
        XCTAssertFalse(stop.isHidden)
        let restoredAnother = try XCTUnwrap(shell.item(withTitle: "Share Pane to New Remote Control Session…"))
        XCTAssertEqual(restoredAnother.action, #selector(AkittyApplication.sharePaneToAnotherPhone(_:)))
    }

    @MainActor func testRemoteAnotherPhoneIsDisabledAtFourShares() throws {
        _ = NSApplication.shared
        let previousMain = NSApp.mainMenu, previousHelp = NSApp.helpMenu
        let previousWindows = NSApp.windowsMenu, previousServices = NSApp.servicesMenu
        defer {
            NSApp.mainMenu = previousMain; NSApp.helpMenu = previousHelp
            NSApp.windowsMenu = previousWindows; NSApp.servicesMenu = previousServices
        }
        let app = AkittyApplication()
        let window = try TerminalWindow(app: app, headless: true)
        var terminals = [try XCTUnwrap(window.panes.first?.terminal)]
        for _ in 0..<4 { terminals.append(try window.splitPane(containing: terminals.last)) }
        let controller = RemoteControlController(candidates: { terminals },
                                                makeTunnel: { MenuFakeTunnel() }, assets: { _ in Data("test".utf8) })
        app.remoteControl = controller
        app.keyTerminalWindow = { window }
        defer {
            controller.stop()
            terminals.forEach { $0.shutdown() }
            window.window?.close()
        }
        controller.start(for: terminals[0], anchor: nil)
        for terminal in terminals.dropFirst().prefix(3) { controller.startAnother(for: terminal, anchor: nil) }
        XCTAssertEqual(controller.activeShares.count, 4)
        app.makeMenu()
        let shell = try shellMenu()
        focus(window, terminals[4])
        shell.delegate?.menuNeedsUpdate?(shell)
        let another = try XCTUnwrap(shell.item(withTitle: "Share Pane to New Remote Control Session…"))
        XCTAssertFalse(app.validateMenuItem(another))
        XCTAssertNotNil(another.toolTip)
    }
}

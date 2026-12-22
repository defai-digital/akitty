import AppKit

/// Bind a choice to the pane and neighbours shown when Current Workspace opened.
/// While the menu is tracking, a review can change focus or a layout edit can finish.
@MainActor final class WorkspacePaneMenu: NSObject, NSMenuDelegate, NSMenuItemValidation {
    let item = NSMenuItem(title: "Move Workspace Pane", action: nil, keyEquivalent: "")
    let splitBelow = NSMenuItem(title: "Split Workspace Pane Below", action: nil, keyEquivalent: "")
    private let activeWindow: () -> TerminalWindow?
    private weak var pane: TerminalView?
    private var groups: [[[UInt32]]] = []

    private func columns(_ window: TerminalWindow?) -> [[[UInt32]]] {
        window?.workspaceLayout()?.tabs.map { tab in tab.columnRanges.map { Array(tab.panes[$0]) } } ?? []
    }

    init(activeWindow: @escaping () -> TerminalWindow?) {
        self.activeWindow = activeWindow
        super.init()
        splitBelow.target = self; splitBelow.action = #selector(choose(_:)); splitBelow.isEnabled = false
        let menu = NSMenu(title: item.title)
        menu.autoenablesItems = false
        for move in WorkspacePaneMove.allCases {
            let choice = menu.addItem(withTitle: move.title, action: #selector(choose(_:)), keyEquivalent: "")
            choice.target = self; choice.representedObject = move; choice.isEnabled = false
        }
        item.submenu = menu; item.isEnabled = false
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let window = activeWindow()
        pane = window?.focusedTerminal
        groups = columns(window)
        splitBelow.isEnabled = window?.canSplitWorkspaceBelow == true
        let available = WorkspacePaneMove.allCases.filter { window?.canMoveWorkspacePane($0) == true }
        // A disabled parent can make every child read back as disabled.
        item.isEnabled = !available.isEmpty
        for choice in item.submenu?.items ?? [] {
            guard let move = choice.representedObject as? WorkspacePaneMove else { continue }
            choice.isEnabled = available.contains(move)
        }
    }

    private var boundWindow: TerminalWindow? {
        guard let window = activeWindow(), let pane, window.focusedTerminal === pane,
              columns(window) == groups else { return nil }
        return window
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let window = boundWindow else { return false }
        if menuItem === splitBelow { return window.canSplitWorkspaceBelow }
        guard let move = menuItem.representedObject as? WorkspacePaneMove else { return false }
        return window.canMoveWorkspacePane(move)
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard sender.isEnabled, let window = boundWindow else { return }
        if sender === splitBelow { window.splitWorkspaceBelow() }
        else if let move = sender.representedObject as? WorkspacePaneMove { window.moveWorkspacePane(move) }
    }
}

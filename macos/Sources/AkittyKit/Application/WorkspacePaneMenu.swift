import AppKit

/// Bind a choice to the pane and neighbours shown when Shell opened.
/// While the menu is tracking, a review can change focus or a layout edit can finish.
@MainActor final class WorkspacePaneMenu: NSObject, NSMenuDelegate {
    let item = NSMenuItem(title: "Move Workspace Pane", action: nil, keyEquivalent: "")
    private let activeWindow: () -> TerminalWindow?
    private weak var pane: TerminalView?
    private var groups: [[UInt32]] = []

    init(activeWindow: @escaping () -> TerminalWindow?) {
        self.activeWindow = activeWindow
        super.init()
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
        groups = window?.workspaceLayout()?.tabs.map(\.panes) ?? []
        let available = WorkspacePaneMove.allCases.filter { window?.canMoveWorkspacePane($0) == true }
        // A disabled parent can make every child read back as disabled.
        item.isEnabled = !available.isEmpty
        for choice in item.submenu?.items ?? [] {
            guard let move = choice.representedObject as? WorkspacePaneMove else { continue }
            choice.isEnabled = available.contains(move)
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard sender.isEnabled, let move = sender.representedObject as? WorkspacePaneMove,
              let window = activeWindow(), let pane, window.focusedTerminal === pane,
              window.workspaceLayout()?.tabs.map(\.panes) == groups else { return }
        window.moveWorkspacePane(move)
    }
}

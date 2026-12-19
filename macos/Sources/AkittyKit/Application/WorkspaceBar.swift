import AppKit

/// The bar lives outside the PTY surface. Only host state supplies its
/// labels and targets, including while a program is changing its title.
@MainActor final class WorkspaceBar: NSView {
    let location = NSTextField(labelWithString: "")
    let identity = NSTextField(labelWithString: "")
    let status = NSTextField(labelWithString: "")
    let pending = NSButton(title: "", target: nil, action: nil)
    let detach = NSButton(title: "Detach", target: nil, action: nil)
    let end = NSButton(title: "End…", target: nil, action: nil)
    let attach = NSButton(title: "Attach…", target: nil, action: nil)
    let lastScreen = NSButton(title: "Text…", target: nil, action: nil)
    private weak var owner: TerminalWindow?
    private var attachTask: Task<Void, Never>?
    private var wide: [NSLayoutConstraint] = []
    private var narrow: [NSLayoutConstraint] = []
    private var compact = false

    init(owner: TerminalWindow) {
        self.owner = owner
        super.init(frame: .zero)
        setAccessibilityIdentifier("workspace-bar")
        let rule = NSBox()
        rule.boxType = .separator
        let heading = NSStackView(views: [location, identity])
        let actions = NSStackView(views: [status, pending, lastScreen, detach, end, attach])
        for row in [heading, actions] {
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
        }
        for view in [rule, heading, actions] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        wide = [
            heading.centerYAnchor.constraint(equalTo: centerYAnchor),
            actions.centerYAnchor.constraint(equalTo: centerYAnchor),
            actions.leadingAnchor.constraint(equalTo: heading.trailingAnchor, constant: 12),
            heightAnchor.constraint(equalToConstant: 32),
        ]
        narrow = [
            heading.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            heading.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            actions.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            actions.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            heightAnchor.constraint(equalToConstant: 52),
        ]
        NSLayoutConstraint.activate([
            rule.leadingAnchor.constraint(equalTo: leadingAnchor), rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            rule.topAnchor.constraint(equalTo: topAnchor),
            heading.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ] + wide)
        location.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        location.setContentCompressionResistancePriority(.required, for: .horizontal)
        for field in [identity, status] {
            field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            field.maximumNumberOfLines = 1
            field.lineBreakMode = .byTruncatingMiddle
            field.cell?.usesSingleLineMode = true
        }
        identity.setContentHuggingPriority(.init(1), for: .horizontal)
        identity.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        status.setContentHuggingPriority(.init(100), for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        location.setAccessibilityIdentifier("workspace-connection-kind")
        identity.setAccessibilityIdentifier("workspace-location")
        status.setAccessibilityIdentifier("workspace-update-state")
        for (button, action, label) in [
            (pending, #selector(showOverview), "Show pending requests in Agent Overview"),
            (detach, #selector(detachWorkspace), "Detach workspace"),
            (end, #selector(endWorkspace), "End workspace"),
            (attach, #selector(attachWorkspace), "Choose a workspace to attach"),
            (lastScreen, #selector(showLastScreen), "View last screen as text"),
        ] {
            button.target = self
            button.action = action
            button.controlSize = .small
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.setAccessibilityLabel(label)
        }
        pending.isHidden = true
        attach.isHidden = true
        lastScreen.isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(updateWidth),
                                                name: NSWindow.didResizeNotification, object: window)
        updateWidth()
    }

    @objc private func updateWidth() {
        // At the minimum window width the controls need their own line so
        // the SSH destination and pane number stay together above them.
        guard let window else { return }
        let next = window.contentLayoutRect.width < 600
        guard next != compact else { return }
        compact = next
        NSLayoutConstraint.deactivate(next ? wide : narrow)
        NSLayoutConstraint.activate(next ? narrow : wide)
    }

    func update(target: WorkspaceTarget, pane: UInt32?, paneLimit: Int = WorkspaceLayout.limit, count: Int, state: WorkspaceDisplayState,
                exit: UInt32?, waiting: Int, editing: Bool, note: String? = nil, hasScreen: Bool = false) {
        let lost = state == .disconnected
        location.stringValue = target.host == nil ? "Local" : "SSH"
        location.textColor = target.host == nil ? .secondaryLabelColor : .labelColor
        let capacity = pane == nil ? 1 : paneLimit
        let label = "\(target.title) · Pane \(pane ?? 1) · \(count)/\(capacity)"
        identity.stringValue = label
        let detail = note.map { ", label: \($0)" } ?? ""
        let unit = capacity == 1 ? "pane" : "panes"
        identity.toolTip = "\(location.stringValue) · \(label) \(unit)" + detail
        identity.setSpokenName("\(target.spokenPane(pane)), \(count) of \(capacity) \(unit)" + detail)
        switch state {
        case .exited: status.stringValue = exit.map { "Exited (\($0))" } ?? state.label
        case .connecting: status.stringValue = "Connecting · Input unavailable"
        case .stale: status.stringValue = "Stale screen · Input may lag"
        default: status.stringValue = state.label(hasScreen: hasScreen)
        }
        status.textColor = lost || state == .stale || state == .failed ? .labelColor : .secondaryLabelColor
        let help: String
        switch state {
        case .polling: help = "Updates use periodic snapshots while notifications are unavailable."
        case .stale: help = WorkspaceDisplayState.delayedInput
        default: help = status.stringValue
        }
        if status.toolTip != help {
            status.toolTip = help
            status.setAccessibilityHelp(help)
        }
        pending.title = "\(waiting) pending"
        pending.isHidden = lost || waiting == 0
        let requests = waiting == 1 ? "request" : "requests"
        pending.setAccessibilityLabel("Show \(waiting) pending \(requests) for \(target.title) in Agent Overview")
        detach.title = lost ? "Close" : "Detach"
        let closeLabel = hasScreen ? "Close last screen of \(target.title)" : "Close disconnected window for \(target.title)"
        detach.setAccessibilityLabel(lost ? closeLabel : "Detach workspace \(target.title)")
        let closeHelp = hasScreen ? "Close this copy of the last screen." : "Close this disconnected window."
        detach.toolTip = lost ? closeHelp : "Close this window and leave the workspace running."
        end.toolTip = "Stop every shell in \(target.title) after confirmation."
        end.setAccessibilityLabel("End workspace \(target.title)")
        end.isHidden = lost
        attach.isHidden = !lost
        if lost {
            let identified = owner?.focusedTerminal?.session.workspacePane?.attachment.workspaceID != nil
            let checking = attachTask != nil
            attach.title = checking ? "Cancel" : identified ? "Reattach…" : "Attach…"
            attach.toolTip = checking ? "Cancel the connection attempt." : identified
                ? "Check for the original workspace before reattaching."
                : "Choose a workspace. This helper did not provide a stable identity."
            attach.setAccessibilityLabel(checking ? "Cancel attachment to \(target.title)" : identified
                ? "Reattach to the original workspace \(target.title)" : "Choose a workspace to attach")
        }
        lastScreen.isHidden = !lost
        lastScreen.isEnabled = lost && !editing && hasScreen && attachTask == nil
        lastScreen.toolTip = hasScreen ? "View and copy the last visible rows." : WorkspaceDisplayState.noScreen
        lastScreen.setAccessibilityLabel(hasScreen ? "View last screen of \(target.title), pane \(pane ?? 1), as text"
                                                   : "No screen for \(target.title), pane \(pane ?? 1)")
        detach.isEnabled = !editing
        end.isEnabled = !editing && !lost
        attach.isEnabled = !editing && lost
    }

    @objc private func showOverview() {
        guard let owner else { return }
        owner.app?.showPendingOverview(in: owner)
    }
    @objc private func detachWorkspace() { owner?.detachWorkspace() }
    @objc private func endWorkspace() { owner?.confirmWorkspaceEnd() }
    @objc private func showLastScreen() {
        guard let owner, owner.allowsWorkspaceAction, let window = owner.window, let target = owner.workspace,
              let view = owner.focusedTerminal, view.workspaceDisplayState == .disconnected,
              let screen = view.snapshot else { return }
        WorkspaceLastScreen.present(in: window, target: target, pane: view.session.workspacePane?.id ?? 1, lines: screen.lines)
    }
    @objc private func attachWorkspace() {
        if attachTask != nil { cancelAttach(); return }
        guard let owner, let app = owner.app, owner.allowsWorkspaceAction, let target = owner.workspace, let window = owner.window,
              owner.focusedTerminal?.session.workspaceDisconnected == true else { return }
        let source: AkittyApplication.WorkspacePickerSource
        if let id = owner.focusedTerminal?.session.workspacePane?.attachment.workspaceID {
            source = .reattach(target, id: id)
        } else {
            source = .menu(suggestedHost: target.host ?? "")
        }
        attachTask = Task { [weak self, weak owner] in
            let failure: Error?
            do {
                _ = try await app.chooseWorkspace(source, in: window)
                failure = nil
            } catch is CancellationError { failure = nil }
            catch { failure = error }
            self?.attachTask = nil
            guard let owner, app.windows.contains(where: { $0 === owner }) else { return }
            // Reset the controls even if another dialog opened during a slow lookup.
            owner.refreshWorkspaceBar()
            guard let failure, !Task.isCancelled, app.allowsTabTransfer, let window = owner.window else { return }
            let alert = NSAlert(error: failure)
            alert.window.identifier = NSUserInterfaceItemIdentifier("workspace-reattach-error")
            alert.beginSheetModal(for: window, completionHandler: nil)
        }
        owner.refreshWorkspaceBar()
    }
    func cancelAttach() { attachTask?.cancel() }
}

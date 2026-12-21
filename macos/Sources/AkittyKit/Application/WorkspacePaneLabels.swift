import AppKit

/// A local navigation aid. Keep these names out of the session, layout, approval
/// targets and terminal metadata. A fresh shell can reuse both a name and a pane number.
struct WorkspacePaneLabels {
    struct Key: Hashable, Sendable {
        let host: String?
        let name: String
        let workspaceID: String
        let pane: UInt32

        init?(_ session: TerminalSession) {
            guard let target = session.workspace, let pane = session.workspacePane,
                  let id = pane.attachment.workspaceID else { return nil }
            self.init(host: target.host, name: target.name, workspaceID: id, pane: pane.id)
        }

        init(host: String?, name: String, workspaceID: String, pane: UInt32) {
            self.host = host; self.name = name; self.workspaceID = workspaceID; self.pane = pane
        }
    }

    static let limit = 256
    private var labels: [Key: String] = [:]
    var saved = SavedPaneLabels()

    func label(for session: TerminalSession) -> String? {
        guard !labels.isEmpty || saved.count > 0, let key = Key(session) else { return nil }
        return labels[key] ?? saved.label(for: key)
    }

    static func validated(_ text: String) throws -> String? {
        guard text.utf8.count <= 512, !text.unicodeScalars.contains(where: AgentCommandHost.invalidLineScalar),
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "[]·")) == nil else {
            throw AkittyError.core("Use one line of up to 512 bytes without controls, invisible formatting, brackets or ·.")
        }
        let value = text.trimmingCharacters(in: .whitespaces)
        guard value.utf8.count <= 96, value.count <= 24 else {
            throw AkittyError.core("Use up to 24 characters (96 bytes) after trimming spaces.")
        }
        return value.isEmpty ? nil : value
    }

    func checked(_ text: String, for key: Key, remember: Bool = false) throws -> String? {
        guard let value = try Self.validated(text) else { return nil }
        if remember {
            var snapshot = saved
            try snapshot.set(value, for: key, now: Date())
        } else if labels[key] == nil, labels.count >= Self.limit {
            throw AkittyError.core("All \(Self.limit) temporary labels are in use. Clear a temporary label or quit AkiTTY.")
        }
        return value
    }

    mutating func set(_ text: String, for key: Key) throws {
        let value = try checked(text, for: key)
        labels[key] = value
    }

    func checkSpace(for starter: WorkspaceStarter) throws {
        guard labels.count + starter.count <= Self.limit else {
            throw AkittyError.core("This layout needs \(starter.count) free temporary labels. \(Self.limit - labels.count) of \(Self.limit) are available.")
        }
    }

    mutating func apply(_ starter: WorkspaceStarter, to sessions: [TerminalSession]) throws {
        try checkSpace(for: starter)
        let names = starter == .three ? ["Agent", "Tests", "Logs"] : ["Agent 1", "Agent 2", "Agent 3", "Tests", "Logs"]
        let keys = sessions.compactMap(Key.init)
        guard let first = keys.first, first.host == nil, sessions.count == names.count,
              keys.count == names.count, Set(keys.map(\.pane)) == Set((1...names.count).map(UInt32.init)),
              keys.allSatisfy({ $0.host == nil && $0.name == first.name && $0.workspaceID == first.workspaceID
                                && labels[$0] == nil && saved.label(for: $0) == nil }) else {
            throw AkittyError.core("The panes or their labels changed before setup finished.")
        }
        // Pane numbers are assigned during creation. Window traversal order can change.
        for key in keys { labels[key] = names[Int(key.pane) - 1] }
    }

    mutating func clearTemporary(_ key: Key) { labels[key] = nil }

    mutating func remove(_ session: TerminalSession, entireWorkspace: Bool = false) {
        guard let key = Key(session) else { return }
        if entireWorkspace {
            labels = labels.filter { $0.key.host != key.host || $0.key.name != key.name || $0.key.workspaceID != key.workspaceID }
        } else { labels[key] = nil }
    }
}

@MainActor final class WorkspacePaneLabelEditor: NSObject, NSTextFieldDelegate {
    let prompt = NSAlert()
    let field = NSTextField(string: "")
    let remember = NSButton(checkboxWithTitle: "Remember this label on this Mac", target: nil, action: nil)
    let hint = NSTextField(wrappingLabelWithString: "")
    let save: NSButton
    private weak var app: AkittyApplication?
    private let key: WorkspacePaneLabels.Key

    init(app: AkittyApplication, key: WorkspacePaneLabels.Key, target: String, current: String?) {
        self.app = app; self.key = key
        save = prompt.addButton(withTitle: "Save Label")
        super.init()
        prompt.messageText = "Label \(target)"
        prompt.informativeText = "Shown in the tab and Agent Overview. Leave blank to clear. Unchecked labels last until AkiTTY quits."
        field.stringValue = current ?? ""
        field.placeholderString = "API tests or server logs"
        field.setSpokenName("Workspace pane label")
        field.setAccessibilityIdentifier("workspace-pane-label")
        field.delegate = self
        remember.target = self
        remember.action = #selector(validate)
        remember.state = app.workspacePaneLabels.saved.label(for: key) == nil ? .off : .on
        remember.isEnabled = app.paneLabelStorage != nil
        remember.setAccessibilityIdentifier("workspace-pane-label-remember")
        let note = NSTextField(wrappingLabelWithString: app.paneLabelStorage?.warning ??
            "Save in plain text for 30 days from this edit. Only this workspace session can restore it. Avoid secrets.")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        remember.setAccessibilityHelp(note.stringValue)
        let stack = NSStackView(views: [field, remember, note, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        for view in [field, note, hint] { view.widthAnchor.constraint(equalToConstant: 320).isActive = true }
        note.preferredMaxLayoutWidth = 320
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.heightAnchor.constraint(equalToConstant: 48).isActive = true
        stack.frame.size = stack.fittingSize
        prompt.accessoryView = stack
        prompt.window.initialFirstResponder = field
        prompt.addButton(withTitle: "Cancel")
        validate()
    }

    func controlTextDidChange(_ notification: Notification) { validate() }

    func restoreDraft(_ value: String, remember checked: Bool, error: Error) {
        field.stringValue = value
        remember.state = checked ? .on : .off
        validate()
        hint.stringValue = "Change not saved. \(error.localizedDescription)"
        hint.textColor = .labelColor
        field.setAccessibilityHelp(hint.stringValue)
        field.cell?.setAccessibilityHelp(hint.stringValue)
    }

    @objc private func validate() {
        guard let app else { return }
        do {
            _ = try app.workspacePaneLabels.checked(field.stringValue, for: key, remember: remember.state == .on)
            hint.stringValue = "Up to 24 characters (96 bytes)."
            hint.textColor = .secondaryLabelColor
            save.isEnabled = true
        } catch {
            hint.stringValue = error.localizedDescription
            hint.textColor = .labelColor
            save.isEnabled = false
        }
        field.setAccessibilityHelp(hint.stringValue)
        field.cell?.setAccessibilityHelp(hint.stringValue)
    }
}

extension AkittyApplication {
    func loadPaneLabels(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Akitty/pane-labels")) {
        guard paneLabelStorage == nil else { return }
        paneLabelStorage = PaneLabelStorage(directory: directory)
        updateSavedLabels(.load, quietly: true)
    }

    func expirePaneLabels() {
        guard allowsTabTransfer, paneLabelStorage?.busy == false, paneLabelStorage?.warning == nil,
              let expiry = workspacePaneLabels.saved.nextExpiry, expiry.timeIntervalSinceNow <= 0 else { return }
        updateSavedLabels(.load, quietly: true)
    }

    func forgetEndedPane(_ session: TerminalSession, entireWorkspace: Bool = false) {
        workspacePaneLabels.remove(session, entireWorkspace: entireWorkspace)
        guard let key = WorkspacePaneLabels.Key(session),
              workspacePaneLabels.saved.count > 0 || paneLabelStorage?.busy == true || paneLabelStorage?.warning != nil else { return }
        updateSavedLabels(.end(key, entireWorkspace: entireWorkspace))
    }

    private func refreshPaneLabels() {
        for window in windows where window.workspace != nil { window.refreshWorkspaceLabels() }
        agentOverview?.refresh()
    }

    func labelStarter(_ starter: WorkspaceStarter, in window: TerminalWindow) throws {
        try workspacePaneLabels.apply(starter, to: window.panes.map(\.terminal.session))
        window.refreshWorkspaceLabels()
        agentOverview?.refresh()
    }

    private func updateSavedLabels(_ change: PaneLabelStorage.Change, quietly: Bool = false,
                                   retry: ((Error) -> Bool)? = nil, afterCommit: ((AkittyApplication) -> Void)? = nil) {
        paneLabelStorage?.apply(change) { [weak self] result in
            guard let self else { return }
            do {
                self.workspacePaneLabels.saved = try result.get()
                afterCommit?(self)
                self.refreshPaneLabels()
            } catch {
                // A background launch for a read-only intent cannot open a dialog.
                // The editor and Clear menu expose any load failure.
                guard !quietly, self.allowsTabTransfer, retry?(error) != true else { return }
                NSAlert(error: error).runModal()
            }
        }
    }

    func setPaneLabel(_ text: String, for key: WorkspacePaneLabels.Key, remember: Bool,
                      retry: ((Error) -> Bool)? = nil) throws {
        let value = try workspacePaneLabels.checked(text, for: key, remember: remember) ?? ""
        if remember {
            guard paneLabelStorage != nil else { throw AkittyError.core("Saved pane labels are unavailable.") }
            updateSavedLabels(.set(key, value), retry: retry) { app in app.workspacePaneLabels.clearTemporary(key) }
        } else {
            // Claim a temporary slot before removing a saved copy. A second
            // editor can consume the last free slot while the write is queued.
            try workspacePaneLabels.set(value, for: key)
            refreshPaneLabels()
            if workspacePaneLabels.saved.label(for: key) != nil { updateSavedLabels(.set(key, ""), retry: retry) }
        }
    }

    var canClearSavedPaneLabels: Bool {
        allowsTabTransfer && NSApp.modalWindow == nil && paneLabelStorage?.busy == false
            && (workspacePaneLabels.saved.count > 0 || paneLabelStorage?.warning != nil)
            && !windows.contains(where: { $0.paneLabelEditor != nil })
    }

    @objc func clearSavedPaneLabels(_ sender: Any?) {
        guard canClearSavedPaneLabels, let store = paneLabelStorage else { return }
        let prompt = NSAlert()
        prompt.window.identifier = NSUserInterfaceItemIdentifier("clear-saved-pane-labels")
        prompt.messageText = "Clear all saved pane labels on this Mac?"
        prompt.informativeText = "This removes remembered labels for local and SSH workspaces. Temporary labels, running shells and review settings stay as they are."
        let cancel = prompt.addButton(withTitle: "Cancel")
        let clear = prompt.addButton(withTitle: "Clear Saved Labels")
        clear.hasDestructiveAction = true
        clear.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        prompt.window.defaultButtonCell = cancel.cell as? NSButtonCell
        if let warning = paneLabelStorage?.warning {
            prompt.informativeText += "\n\n\(warning)"
            prompt.addButton(withTitle: "Retry Loading")
        }
        let result = prompt.runModal()
        guard allowsTabTransfer, paneLabelStorage === store, !windows.contains(where: { $0.paneLabelEditor != nil }) else { return }
        if result == .alertSecondButtonReturn { updateSavedLabels(.clear) }
        if result == .alertThirdButtonReturn { updateSavedLabels(.load) }
    }

    @objc func labelWorkspacePane(_ sender: Any?) {
        (NSApp.keyWindow?.windowController as? TerminalWindow)?.editWorkspacePaneLabel()
    }
}

extension TerminalWindow {
    var labelTarget: TerminalView? {
        guard app?.paneLabelStorage?.busy != true else { return nil }
        return liveLabelTarget
    }
    private var liveLabelTarget: TerminalView? {
        guard paneLabelEditor == nil, allowsWorkspaceAction, let terminal = focusedTerminal,
              !terminal.isShutdown, !terminal.session.workspaceDisconnected,
              WorkspacePaneLabels.Key(terminal.session) != nil,
              app?.windows.contains(where: { $0 === self }) == true else { return nil }
        return terminal
    }

    func editWorkspacePaneLabel() {
        guard let terminal = labelTarget else { return }
        presentLabelEditor(terminal)
    }

    private func presentLabelEditor(_ terminal: TerminalView, draft: (String, Bool, Error)? = nil) {
        guard let target = terminal.session.workspaceLabel,
              let key = WorkspacePaneLabels.Key(terminal.session), let app, let window else { return }
        let editor = WorkspacePaneLabelEditor(app: app, key: key, target: target, current: app.workspacePaneLabels.label(for: terminal.session))
        if let draft { editor.restoreDraft(draft.0, remember: draft.1, error: draft.2) }
        paneLabelEditor = editor
        editor.prompt.beginSheetModal(for: window) { [weak self, weak terminal] result in
            editor.prompt.window.orderOut(nil)
            guard let self, self.paneLabelEditor === editor else { return }
            self.paneLabelEditor = nil
            guard result == .alertFirstButtonReturn, let app = self.app, let terminal,
                  self.liveLabelTarget === terminal, WorkspacePaneLabels.Key(terminal.session) == key else { return }
            let text = editor.field.stringValue, remember = editor.remember.state == .on
            let retry: (Error) -> Bool = { [weak self, weak terminal] error in
                guard let self, let terminal, self.liveLabelTarget === terminal,
                      WorkspacePaneLabels.Key(terminal.session) == key else { return false }
                self.presentLabelEditor(terminal, draft: (text, remember, error))
                return true
            }
            do { try app.setPaneLabel(text, for: key, remember: remember, retry: retry) }
            catch { if !retry(error) { terminal.show(error) } }
        }
    }
}

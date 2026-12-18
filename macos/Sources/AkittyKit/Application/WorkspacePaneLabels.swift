import AppKit

/// A local navigation aid. Keep these names out of the session, layout, approval
/// targets and terminal metadata. A fresh shell can reuse both a name and a pane number.
struct WorkspacePaneLabels {
    struct Key: Hashable {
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

    func label(for session: TerminalSession) -> String? {
        guard !labels.isEmpty, let key = Key(session) else { return nil }
        return labels[key]
    }

    func checked(_ text: String, for key: Key) throws -> String? {
        guard text.utf8.count <= 512, !text.unicodeScalars.contains(where: AgentCommandHost.invalidLineScalar),
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "[]·")) == nil else {
            throw AkittyError.core("Use one line of up to 512 bytes without controls, invisible formatting, brackets or ·.")
        }
        let value = text.trimmingCharacters(in: .whitespaces)
        guard value.utf8.count <= 96, value.count <= 24 else {
            throw AkittyError.core("Use up to 24 characters (96 bytes) after trimming spaces.")
        }
        guard value.isEmpty || labels[key] != nil || labels.count < Self.limit else {
            throw AkittyError.core("All \(Self.limit) labels are in use. Clear another label or quit AkiTTY to clear all labels.")
        }
        return value.isEmpty ? nil : value
    }

    mutating func set(_ text: String, for key: Key) throws {
        let value = try checked(text, for: key)
        labels[key] = value
    }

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
    let hint = NSTextField(wrappingLabelWithString: "")
    let save: NSButton
    private weak var app: AkittyApplication?
    private let key: WorkspacePaneLabels.Key

    init(app: AkittyApplication, key: WorkspacePaneLabels.Key, target: String, current: String?) {
        self.app = app; self.key = key
        save = prompt.addButton(withTitle: "Save Label")
        super.init()
        prompt.messageText = "Label \(target)"
        prompt.informativeText = "Shown in the tab and Agent Overview until AkiTTY quits. Leave blank to clear."
        field.stringValue = current ?? ""
        field.placeholderString = "API tests or server logs"
        field.setSpokenName("Workspace pane label")
        field.setAccessibilityIdentifier("workspace-pane-label")
        field.delegate = self
        let stack = NSStackView(views: [field, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        for view in [field, hint] { view.widthAnchor.constraint(equalToConstant: 320).isActive = true }
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.heightAnchor.constraint(equalToConstant: 48).isActive = true
        stack.frame.size = stack.fittingSize
        prompt.accessoryView = stack
        prompt.window.initialFirstResponder = field
        prompt.addButton(withTitle: "Cancel")
        validate()
    }

    func controlTextDidChange(_ notification: Notification) { validate() }

    private func validate() {
        guard let app else { return }
        do {
            _ = try app.workspacePaneLabels.checked(field.stringValue, for: key)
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
    @objc func labelWorkspacePane(_ sender: Any?) {
        (NSApp.keyWindow?.windowController as? TerminalWindow)?.editWorkspacePaneLabel()
    }
}

extension TerminalWindow {
    var labelTarget: TerminalView? {
        guard paneLabelEditor == nil, allowsWorkspaceAction, let terminal = focusedTerminal,
              !terminal.isShutdown, !terminal.session.workspaceDisconnected,
              WorkspacePaneLabels.Key(terminal.session) != nil,
              app?.windows.contains(where: { $0 === self }) == true else { return nil }
        return terminal
    }

    func editWorkspacePaneLabel() {
        guard let terminal = labelTarget, let target = terminal.session.workspaceLabel,
              let key = WorkspacePaneLabels.Key(terminal.session), let app, let window else { return }
        let editor = WorkspacePaneLabelEditor(app: app, key: key, target: target, current: app.workspacePaneLabels.label(for: terminal.session))
        paneLabelEditor = editor
        editor.prompt.beginSheetModal(for: window) { [weak self, weak terminal] result in
            editor.prompt.window.orderOut(nil)
            guard let self, self.paneLabelEditor === editor else { return }
            self.paneLabelEditor = nil
            guard result == .alertFirstButtonReturn, let app = self.app, let terminal,
                  self.labelTarget === terminal, WorkspacePaneLabels.Key(terminal.session) == key else { return }
            do {
                try app.workspacePaneLabels.set(editor.field.stringValue, for: key)
                self.refreshWorkspaceLabels()
                app.agentOverview?.refresh()
            } catch { terminal.show(error) }
        }
    }
}

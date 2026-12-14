import AppKit

extension AkittyApplication {
    @objc func newPersistentWorkspace(_ sender: Any?) {
        let hostField = Self.workspaceField("SSH host (blank for this Mac)", identifier: "workspace-host")
        let nameField = Self.workspaceField("Workspace name", identifier: "workspace-name")
        let folderField = Self.workspaceField("Starting directory (optional)", identifier: "workspace-folder")
        let prompt = NSAlert()
        prompt.messageText = "New Workspace"
        prompt.informativeText = "A workspace keeps running when you close its window. Enter an SSH host to run it on that machine."
        Self.workspaceFields([hostField, nameField, folderField], in: prompt)
        prompt.window.initialFirstResponder = nameField
        prompt.addButton(withTitle: "Create")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        let host = hostField.stringValue.isEmpty ? nil : hostField.stringValue
        let name = nameField.stringValue
        guard WorkspaceTarget.validName(name) else {
            presentWorkspaceError(AkittyError.core("Use 1–64 letters, digits, dots, hyphens, or underscores, starting with a letter or digit."))
            return
        }
        let folder = folderField.stringValue
        guard folder.isEmpty || folder.hasPrefix("/") else {
            presentWorkspaceError(AkittyError.core("The starting directory must be an absolute path on the workspace host."))
            return
        }
        openWorkspace(WorkspaceTarget(host: host, name: name), create: true, directory: folder.isEmpty ? nil : folder)
    }

    @objc func attachPersistentWorkspace(_ sender: Any?) {
        let hostField = Self.workspaceField("SSH host (blank for this Mac)", identifier: "workspace-host")
        hostField.stringValue = UserDefaults.standard.string(forKey: "lastWorkspaceHost") ?? ""
        let prompt = NSAlert()
        prompt.messageText = "Attach Workspace"
        prompt.informativeText = "Select the machine that is running your workspace."
        Self.workspaceFields([hostField], in: prompt)
        prompt.window.initialFirstResponder = hostField
        prompt.addButton(withTitle: "List Workspaces")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        let host = hostField.stringValue.isEmpty ? nil : hostField.stringValue
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                let connection = try WorkspaceConnection(host: host)
                try connection.hello()
                return try JSONDecoder().decode([WorkspaceListing].self, from: connection.payload(["op": "list"]))
            }
            DispatchQueue.main.async {
                guard let self, self.allowsTabTransfer else { return }
                do { self.chooseWorkspace(try result.get(), host: host) }
                catch { self.presentWorkspaceError(error) }
            }
        }
    }

    private func chooseWorkspace(_ entries: [WorkspaceListing], host: String?) {
        let prompt = NSAlert()
        prompt.messageText = host.map { "Workspaces on \($0)" } ?? "Workspaces on This Mac"
        guard !entries.isEmpty else {
            prompt.informativeText = "There are no workspaces on this machine."
            prompt.runModal()
            return
        }
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        picker.setAccessibilityLabel("Workspace")
        picker.setAccessibilityIdentifier("workspace-picker")
        for entry in entries {
            let state = entry.attached ? " (attached)" : (entry.exited ? " (exited)" : "")
            picker.addItem(withTitle: entry.name + state)
        }
        prompt.accessoryView = picker
        prompt.addButton(withTitle: "Attach")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn, entries.indices.contains(picker.indexOfSelectedItem) else { return }
        openWorkspace(WorkspaceTarget(host: host, name: entries[picker.indexOfSelectedItem].name))
    }

    private func openWorkspace(_ target: WorkspaceTarget, create: Bool = false, directory: String? = nil) {
        if !create, let current = windows.first(where: {
            $0.workspace == target && $0.active?.session.workspaceDisconnected == false
        }) {
            current.showWindow(nil)
            current.window?.makeKeyAndOrderFront(nil)
            return
        }
        let preferences = TerminalPreferences.load()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                let connection = try WorkspaceConnection(host: target.host)
                try connection.hello()
                var command: [String: Any] = ["op": create ? "create" : "attach", "name": target.name]
                if create {
                    if let directory { command["cwd"] = directory }
                    if target.host == nil, !preferences.shell.isEmpty { command["shell"] = preferences.shell }
                    command["scrollback"] = preferences.scrollback
                }
                _ = try connection.payload(command)
                // A new client always starts without a snapshot revision. It cannot
                // issue input until it has read the terminal's keyboard/mouse modes.
                return TerminalSession(workspace: target, connection: connection)
            }
            DispatchQueue.main.async {
                guard let self, self.allowsTabTransfer else { return }
                do {
                    let session = try result.get()
                    let stale = self.windows.filter { $0.workspace == target && $0.active?.session.workspaceDisconnected == true }
                    try self.showWorkspaceTerminal(session)
                    stale.forEach { $0.window?.close() }
                    UserDefaults.standard.set(target.host, forKey: "lastWorkspaceHost")
                } catch { self.presentWorkspaceError(error) }
            }
        }
    }

    @objc func endPersistentWorkspace(_ sender: Any?) {
        guard let controller = NSApp.keyWindow?.windowController as? TerminalWindow,
              let target = controller.workspace, let terminal = controller.active else { return }
        let prompt = NSAlert()
        prompt.messageText = "End \(target.title)?"
        prompt.informativeText = "The shell and its running terminal processes will be stopped."
        prompt.addButton(withTitle: "End Workspace")
        prompt.buttons.first?.hasDestructiveAction = true
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        let session = terminal.session
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak controller] in
            let result = Result { try session.endWorkspace() }
            DispatchQueue.main.async {
                do { try result.get(); controller?.window?.close() }
                catch { self?.presentWorkspaceError(error) }
            }
        }
    }

    private static func workspaceField(_ label: String, identifier: String) -> NSTextField {
        let field = NSTextField(string: "")
        field.placeholderString = label
        field.setAccessibilityLabel(label)
        field.setAccessibilityIdentifier(identifier)
        field.widthAnchor.constraint(equalToConstant: 320).isActive = true
        return field
    }

    private static func workspaceFields(_ fields: [NSTextField], in prompt: NSAlert) {
        let stack = NSStackView(views: fields)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame.size = stack.fittingSize
        prompt.accessoryView = stack
    }

    private func presentWorkspaceError(_ error: Error) { NSAlert(error: error).runModal() }
}

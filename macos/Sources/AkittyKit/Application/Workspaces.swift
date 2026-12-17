import AppKit

extension AkittyApplication {
    @objc func newPersistentWorkspace(_ sender: Any?) {
        let hostField = Self.workspaceField("SSH host (blank for this Mac)", identifier: "workspace-host")
        let nameField = Self.workspaceField("Workspace name", identifier: "workspace-name")
        let folderField = Self.workspaceField("Starting directory (optional)", identifier: "workspace-folder")
        let approval = Self.workspaceApprovalCheckbox()
        let prompt = NSAlert()
        prompt.messageText = "New Workspace"
        prompt.informativeText = "A workspace keeps running after its window closes. Enter an SSH host to run it there. Reviewing requests requires a local bash or zsh workspace with shell integration and Local Agent Requests enabled."
        Self.workspaceFields([hostField, nameField, folderField, approval], in: prompt)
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
        guard host == nil || approval.state == .off else {
            presentWorkspaceError(AkittyError.core("Workspace approvals are available only on this Mac. Clear the approval checkbox for SSH."))
            return
        }
        openWorkspace(WorkspaceTarget(host: host, name: name), create: true, directory: folder.isEmpty ? nil : folder,
                      allowRequests: approval.state == .on)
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
                let entries = try JSONDecoder().decode([WorkspaceListing].self, from: connection.payload(["op": "list"], limit: 32_768))
                guard entries.count <= 32, Set(entries.map(\.name)).count == entries.count,
                      entries.allSatisfy({ WorkspaceTarget.validName($0.name) && (1...WorkspaceLayout.limit).contains($0.pane_count ?? 1) }) else {
                    throw AkittyError.core("Invalid workspace list. Check the workspace helper.")
                }
                return entries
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
            let local = host == nil && entry.approval_instance != nil ? " · local approvals" : ""
            let count = entry.pane_count ?? 1
            let panes = count > 1 ? " · \(count) panes" : ""
            picker.addItem(withTitle: entry.name + panes + state + local)
        }
        let approval = Self.workspaceApprovalCheckbox()
        if host == nil, entries.contains(where: { $0.approval_instance != nil }) {
            prompt.informativeText = "Only workspaces marked “local approvals” can receive requests. Select the checkbox for each new attachment. Showing an already attached window keeps its current setting."
            Self.workspaceFields([picker, approval], in: prompt)
        } else { prompt.accessoryView = picker }
        prompt.addButton(withTitle: "Attach")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn, entries.indices.contains(picker.indexOfSelectedItem) else { return }
        let entry = entries[picker.indexOfSelectedItem]
        let instance = host == nil ? entry.approval_instance : nil
        guard approval.state == .off || instance != nil else {
            presentWorkspaceError(AkittyError.core("Create a new workspace with local approvals enabled to receive requests."))
            return
        }
        openWorkspace(WorkspaceTarget(host: host, name: entry.name), instance: instance, allowRequests: approval.state == .on)
    }

    private func openWorkspace(_ target: WorkspaceTarget, create: Bool = false, directory: String? = nil,
                               instance: String? = nil, allowRequests: Bool = false) {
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
                let features = try connection.features()
                let layouts = features.workspace_layouts == true
                if allowRequests || instance != nil {
                    guard target.host == nil, features.local_approval == true else {
                        throw AkittyError.core("The running helper predates local approvals. You can still attach to existing workspaces. Finish and end those workspaces before restarting your Mac to load the new helper.")
                    }
                    return try WorkspaceApproval.open(target, instance: instance, allowRequests: allowRequests,
                                                      preferences: preferences, directory: directory, layouts: layouts)
                }
                let operation = create ? "create" : "attach"
                var command: [String: Any] = ["op": layouts ? operation + "_layout" : operation, "name": target.name]
                if create {
                    if let directory { command["cwd"] = directory }
                    if target.host == nil, !preferences.shell.isEmpty { command["shell"] = preferences.shell }
                    command["scrollback"] = preferences.scrollback
                }
                let response = try connection.payload(command, limit: 32_768)
                if layouts { return try WorkspaceAttachment.open(target, data: connection, response: response) }
                // A new client always starts without a snapshot revision. It cannot
                // issue input until it has read the terminal's keyboard/mouse modes.
                return WorkspaceOpening(single: TerminalSession(workspace: target, connection: connection))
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
              let target = controller.workspace, let terminal = controller.active, !controller.workspaceEditing else { return }
        let prompt = NSAlert()
        prompt.messageText = "End \(target.title)?"
        prompt.informativeText = controller.panes.count == 1
            ? "The shell and its running terminal processes will be stopped."
            : "All \(controller.panes.count) shells in this workspace and their running terminal processes will be stopped."
        prompt.addButton(withTitle: "End Workspace")
        prompt.buttons.first?.hasDestructiveAction = true
        prompt.buttons.first?.keyEquivalent = ""
        prompt.addButton(withTitle: "Cancel")
        prompt.buttons.last?.keyEquivalent = "\r"
        guard prompt.runModal() == .alertFirstButtonReturn, controller.beginEndingWorkspace() else { return }
        let session = terminal.session
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak controller] in
            let result = Result { try session.endWorkspace() }
            DispatchQueue.main.async {
                do {
                    let warning = try result.get()
                    controller?.window?.close()
                    if let warning {
                        let alert = NSAlert()
                        alert.messageText = "Workspace ended"
                        alert.informativeText = warning
                        alert.runModal()
                    }
                } catch {
                    controller?.finishEndingWorkspace()
                    self?.presentWorkspaceError(error)
                }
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

    private static func workspaceApprovalCheckbox() -> NSButton {
        let checkbox = NSButton(checkboxWithTitle: "Review local agent requests while attached", target: nil, action: nil)
        checkbox.state = .off
        checkbox.setAccessibilityIdentifier("workspace-local-approval")
        checkbox.toolTip = "This Mac only. Requires Local Agent Requests and bash or zsh integration. Review each command once. Detaching revokes approval."
        checkbox.setAccessibilityHelp(checkbox.toolTip)
        return checkbox
    }

    private static func workspaceFields(_ fields: [NSView], in prompt: NSAlert) {
        let stack = NSStackView(views: fields)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame.size = stack.fittingSize
        prompt.accessoryView = stack
    }

    private func presentWorkspaceError(_ error: Error) { NSAlert(error: error).runModal() }
}

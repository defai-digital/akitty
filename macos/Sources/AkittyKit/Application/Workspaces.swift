import AppKit

extension AkittyApplication {
    @objc func newPersistentWorkspace(_ sender: Any?) {
        let hostField = Self.workspaceField("SSH host (blank for this Mac)", identifier: "workspace-host")
        let nameField = Self.workspaceField("Workspace name", identifier: "workspace-name")
        let folderField = Self.workspaceField("Starting directory (optional)", identifier: "workspace-folder")
        let approval = Self.workspaceApprovalCheckbox()
        let prompt = NSAlert()
        prompt.messageText = "New Workspace"
        prompt.informativeText = "A workspace keeps running after its window closes. Local approvals require bash or zsh with shell integration and Local Agent Requests. For SSH permission hooks, use Shell → Review SSH Agent Requests after connecting."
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
            presentWorkspaceError(AkittyError.core("Clear the local approval checkbox for SSH. To review permission hooks, choose Shell → Review SSH Agent Requests after connecting."))
            return
        }
        let target = WorkspaceTarget(host: host, name: name)
        let allowRequests = approval.state == .on
        Task {
            do {
                _ = try await openWorkspace(target, create: true, directory: folder.isEmpty ? nil : folder,
                                            allowRequests: allowRequests)
            } catch is CancellationError { return }
            catch { presentWorkspaceError(error) }
        }
    }

    @objc func attachPersistentWorkspace(_ sender: Any?) {
        Task {
            do { _ = try await chooseWorkspace(fromShortcuts: false) }
            catch is CancellationError { return }
            catch { presentWorkspaceError(error) }
        }
    }

    /// Always ask the person in AkiTTY. A shortcut cannot supply a destination,
    /// choose a workspace by name, or enable a new approval attachment.
    func chooseWorkspace(fromShortcuts: Bool) async throws -> TerminalWindow {
        try Task.checkCancellation()
        guard allowsTabTransfer, !choosingWorkspace, NSApp.modalWindow == nil else {
            throw AkittyError.core("Finish the current dialog in AkiTTY before attaching a workspace.")
        }
        choosingWorkspace = true
        defer { choosingWorkspace = false }
        let hostField = Self.workspaceField("SSH host (blank for this Mac)", identifier: "workspace-host")
        if !fromShortcuts {
            hostField.stringValue = UserDefaults.standard.string(forKey: "lastWorkspaceHost") ?? ""
        }
        let prompt = NSAlert()
        prompt.messageText = "Attach Workspace"
        prompt.window.identifier = NSUserInterfaceItemIdentifier("workspace-host-dialog")
        prompt.informativeText = "Select the machine that is running your workspace."
        Self.workspaceFields([hostField], in: prompt)
        prompt.window.initialFirstResponder = hostField
        prompt.addButton(withTitle: "List Workspaces")
        prompt.addButton(withTitle: "Cancel")
        try await confirmWorkspaceDialog(prompt)
        let host = hostField.stringValue.isEmpty ? nil : hostField.stringValue
        let catalog = try await workspaceClient.catalog(host: host)
        try Task.checkCancellation()
        guard allowsTabTransfer, NSApp.modalWindow == nil else { throw CancellationError() }
        guard !catalog.entries.isEmpty else {
            throw AkittyError.core("No workspaces found on this machine. If the daemon stopped, its shells are no longer available.")
        }
        return try await pickWorkspace(catalog, host: host, fromShortcuts: fromShortcuts)
    }

    private func confirmWorkspaceDialog(_ prompt: NSAlert) async throws {
        let window = prompt.window
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard prompt.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
            try Task.checkCancellation()
        } onCancel: {
            // AppKit runs a nested event loop while a prompt is open. A
            // cancelled shortcut must never dismiss a later, unrelated alert.
            RunLoop.main.perform(inModes: [.modalPanel, .default]) {
                MainActor.assumeIsolated {
                    if NSApp.modalWindow === window { NSApp.abortModal() }
                }
            }
        }
    }

    private func pickWorkspace(_ catalog: WorkspaceCatalog, host: String?, fromShortcuts: Bool) async throws -> TerminalWindow {
        let entries = catalog.entries
        let prompt = NSAlert()
        prompt.window.identifier = NSUserInterfaceItemIdentifier("workspace-picker-dialog")
        prompt.messageText = host.map { "Workspaces on \($0)" } ?? "Workspaces on This Mac"
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 460, height: 28))
        picker.setAccessibilityLabel("Workspace")
        picker.setAccessibilityIdentifier("workspace-picker")
        for entry in entries {
            let local = host == nil && entry.approval_instance != nil ? " · local approvals" : ""
            picker.addItem(withTitle: entry.pickerTitle + local)
        }
        let approval = Self.workspaceApprovalCheckbox()
        if fromShortcuts {
            prompt.informativeText = "New attachments have agent requests turned off. Showing an already attached window keeps its current setting."
            prompt.accessoryView = picker
        } else if host == nil, entries.contains(where: { $0.approval_instance != nil }) {
            prompt.informativeText = "Only workspaces marked “local approvals” can receive requests. Select the checkbox for each new attachment. Showing an already attached window keeps its current setting."
            Self.workspaceFields([picker, approval], in: prompt)
        } else { prompt.accessoryView = picker }
        prompt.informativeText = [catalog.capacity, prompt.informativeText].filter { !$0.isEmpty }.joined(separator: "\n\n")
        prompt.addButton(withTitle: "Attach")
        prompt.addButton(withTitle: "Cancel")
        try await confirmWorkspaceDialog(prompt)
        guard entries.indices.contains(picker.indexOfSelectedItem) else { throw CancellationError() }
        let entry = entries[picker.indexOfSelectedItem]
        guard entry.unavailable != true else { throw AkittyError.core("This workspace is unavailable. List workspaces again.") }
        let instance = host == nil ? entry.approval_instance : nil
        guard approval.state == .off || instance != nil else {
            throw AkittyError.core("Create a new workspace with local approvals enabled to receive requests.")
        }
        return try await openWorkspace(WorkspaceTarget(host: host, name: entry.name), instance: instance, workspaceID: entry.workspace_id,
                                       allowRequests: !fromShortcuts && approval.state == .on, rememberHost: !fromShortcuts)
    }

    private func openWorkspace(_ target: WorkspaceTarget, create: Bool = false, directory: String? = nil,
                               instance: String? = nil, workspaceID: String? = nil, allowRequests: Bool = false,
                               rememberHost: Bool = true) async throws -> TerminalWindow {
        try Task.checkCancellation()
        guard allowsTabTransfer else { throw CancellationError() }
        if !create, let current = windows.first(where: {
            $0.workspace == target && $0.active?.session.workspaceDisconnected == false
        }) {
            guard !current.workspaceEditing else { throw AkittyError.core("Wait for the current workspace change to finish.") }
            guard current.active?.session.workspacePane?.attachment.workspaceID == workspaceID else {
                throw AkittyError.core("The open window and selected workspace differ. List workspaces again.")
            }
            current.showWindow(nil)
            current.window?.makeKeyAndOrderFront(nil)
            return current
        }
        let opening = try await workspaceClient.open(target, create: create, directory: directory, instance: instance, workspaceID: workspaceID,
                                                     allowRequests: allowRequests, preferences: .load())
        guard allowsTabTransfer, !Task.isCancelled else {
            opening.discard()
            throw CancellationError()
        }
        // A replacement may have reused the name. Preserve the old view so
        // the person can still inspect its last snapshot.
        let stale = windows.filter {
            $0.workspace == target && $0.active?.session.workspaceDisconnected == true &&
                $0.active?.session.workspacePane?.attachment.workspaceID == workspaceID && !create && workspaceID != nil
        }
        let controller = try showWorkspaceTerminal(opening)
        stale.forEach { $0.window?.close() }
        if rememberHost { UserDefaults.standard.set(target.host, forKey: "lastWorkspaceHost") }
        return controller
    }

    static func sshReviewPrompt(target: String) -> NSAlert {
        let prompt = NSAlert()
        prompt.messageText = "Review SSH permission requests for \(target)?"
        prompt.informativeText = """
            Trust this SSH host and account before continuing. A configured Claude Code or Codex hook can ask you about one Bash command at a time. The remote agent runs it. Agent identity and directory are unverified.

            Review stops when you detach or reclaim control. If no answer arrives, the agent handles its own prompt. This does not grant terminal input or connect the remote host to Local Agent Requests.
            """
        prompt.addButton(withTitle: "Cancel")
        prompt.addButton(withTitle: "Review This Pane")
        prompt.window.identifier = NSUserInterfaceItemIdentifier("workspace-ssh-review")
        return prompt
    }

    @objc func toggleSSHReview(_ sender: Any?) {
        guard let window = NSApp.keyWindow?.windowController as? TerminalWindow, let terminal = window.active else { return }
        if let review = terminal.sshReview { review.stop(); return }
        guard !window.workspaceEditing, let writer = terminal.session.sshReviewTransport,
              let label = terminal.session.workspaceLabel else { return }
        let prompt = Self.sshReviewPrompt(target: label)
        guard prompt.runModal() == .alertSecondButtonReturn, !window.workspaceEditing,
              windows.contains(where: { $0 === window }), window.active === terminal,
              terminal.session.sshReviewTransport === writer else { return }
        do { try SSHWorkspaceReview.start(in: terminal, service: agentRequests, writer: writer) }
        catch { presentWorkspaceError(error) }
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

import AppKit

extension AkittyApplication {
    @MainActor final class WorkspaceCreationForm: NSObject, NSTextFieldDelegate {
        typealias Selection = (target: WorkspaceTarget, directory: String?, starter: WorkspaceStarter?, allowRequests: Bool)
        let prompt = NSAlert()
        let name = AkittyApplication.workspaceField("Workspace name", identifier: "workspace-name")
        let host = AkittyApplication.workspaceField("SSH host (blank for this Mac)", identifier: "workspace-host")
        let folder = AkittyApplication.workspaceField("Starting folder (optional)", identifier: "workspace-folder", width: 220)
        let remoteFolder = AkittyApplication.workspaceField("Remote starting directory (optional)", identifier: "workspace-ssh-folder")
        let choose = NSButton(title: "Choose…", target: nil, action: nil)
        let layout = NSPopUpButton(frame: .zero, pullsDown: false)
        let approval = AkittyApplication.workspaceApprovalCheckbox()
        private let localRow = NSStackView()

        override init() {
            super.init()
            host.delegate = self
            choose.target = self
            choose.action = #selector(chooseFolder)
            choose.setAccessibilityLabel("Choose starting folder on this Mac")
            choose.setAccessibilityIdentifier("workspace-choose-folder")
            localRow.orientation = .horizontal
            localRow.addArrangedSubview(folder)
            localRow.addArrangedSubview(choose)
            layout.addItem(withTitle: "1 shell")
            for starter in WorkspaceStarter.allCases { layout.addItem(withTitle: starter.title) }
            layout.target = self
            layout.action = #selector(layoutChanged)
            layout.setAccessibilityLabel("Starting layout")
            layout.setAccessibilityIdentifier("workspace-starter")
            layout.toolTip = "Multiple shells are available on this Mac with a current helper. Each uses the same starting folder."
            layout.setAccessibilityHelp(layout.toolTip)
            let layoutRow = NSStackView(views: [NSTextField(labelWithString: "Layout"), layout])
            layoutRow.orientation = .horizontal
            remoteFolder.isHidden = true
            prompt.messageText = "New Workspace"
            prompt.window.identifier = NSUserInterfaceItemIdentifier("workspace-create-dialog")
            prompt.informativeText = """
                Each shell starts in the same folder and runs its usual startup files. Closing the window keeps the shells running. Use ⌘D to split or ⌘T for a tab.

                Local review applies to all panes and requires integrated bash or zsh and Local Agent Requests. For SSH, choose Shell → Review SSH Agent Requests after connecting.
                """
            AkittyApplication.workspaceFields([name, host, localRow, remoteFolder, layoutRow, approval], in: prompt)
            prompt.window.initialFirstResponder = name
            prompt.addButton(withTitle: "Create")
            prompt.addButton(withTitle: "Cancel")
        }

        @objc private func layoutChanged() {
            // A change in scope requires the person to opt in again.
            approval.state = .off
        }

        func correct(_ error: Error, in control: NSView) {
            prompt.informativeText = error.localizedDescription
            prompt.window.initialFirstResponder = control
            prompt.window.makeFirstResponder(control)
        }

        func controlTextDidChange(_ notification: Notification) {
            let local = host.stringValue.isEmpty
            localRow.isHidden = !local
            remoteFolder.isHidden = local
            choose.isEnabled = local
            layout.isEnabled = local
            approval.isEnabled = local
            if !local { approval.state = .off; layout.selectItem(at: 0) }
        }

        @objc private func chooseFolder() {
            guard host.stringValue.isEmpty, prompt.window.attachedSheet == nil else { return }
            let panel = NSOpenPanel()
            panel.title = "Choose Starting Folder"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.beginSheetModal(for: prompt.window) { [weak self] result in
                guard let self, result == .OK, let url = panel.url, url.isFileURL, self.host.stringValue.isEmpty else { return }
                self.folder.stringValue = url.path
            }
        }

        func selection() throws -> Selection {
            let machine = host.stringValue.isEmpty ? nil : host.stringValue
            guard WorkspaceTarget.validName(name.stringValue) else {
                throw AkittyError.core("Use 1–64 letters, digits, dots, hyphens, or underscores, starting with a letter or digit.")
            }
            let index = layout.indexOfSelectedItem
            guard (0...WorkspaceStarter.allCases.count).contains(index) else {
                throw AkittyError.core("Choose a starting layout.")
            }
            let starter = index == 0 ? nil : WorkspaceStarter.allCases[index - 1]
            if let machine {
                guard WorkspaceTarget.validHost(machine) else {
                    throw AkittyError.core("Enter an SSH host alias or user@host. Put ports and IPv6 addresses in your SSH configuration.")
                }
                guard approval.state == .off else { throw AkittyError.core("Local approval is unavailable for SSH.") }
                guard starter == nil else { throw AkittyError.core("Choose 1 shell for SSH.") }
            }
            // Read the field for the chosen host even when AppKit coalesces
            // change notifications. A Mac path must never become an SSH path.
            let path = (machine == nil ? folder : remoteFolder).stringValue
            if !path.isEmpty { try WorkspaceClient.validateStartingPath(path) }
            return (WorkspaceTarget(host: machine, name: name.stringValue), path.isEmpty ? nil : path, starter, approval.state == .on)
        }
    }

    @objc func newPersistentWorkspace(_ sender: Any?) {
        Task { await createWorkspace(using: WorkspaceCreationForm()) }
    }

    func createWorkspace(using form: WorkspaceCreationForm) async {
        guard !choosingWorkspace, NSApp.modalWindow == nil else { return }
        choosingWorkspace = true
        defer { choosingWorkspace = false }
        while allowsTabTransfer, !Task.isCancelled, form.prompt.runModal() == .alertFirstButtonReturn {
            let choice: WorkspaceCreationForm.Selection
            do { choice = try form.selection() }
            catch { form.prompt.informativeText = error.localizedDescription; continue }
            do {
                _ = try await openWorkspace(choice.target, create: true, directory: choice.directory,
                                            allowRequests: choice.allowRequests, starter: choice.starter)
                return
            } catch let issue as WorkspaceClient.StartingFolderError {
                // Only preflight failures are known to precede any helper
                // request. Preserve the values and require a fresh Create.
                form.correct(issue, in: form.folder)
            } catch let issue as WorkspaceClient.UnsupportedStarter {
                form.correct(issue, in: issue == .review ? form.approval : form.layout)
            } catch let issue as WorkspaceAttachment.StarterFailure {
                guard allowsTabTransfer else { return }
                if case .refused = issue { presentWorkspaceError(issue); return }
                let alert = NSAlert(error: issue)
                alert.window.identifier = NSUserInterfaceItemIdentifier("workspace-creation-interrupted")
                alert.runModal()
                return
            } catch is CancellationError { return }
            catch { presentWorkspaceError(error); return }
        }
    }

    @objc func attachPersistentWorkspace(_ sender: Any?) {
        showWorkspacePicker(suggestedHost: nil)
    }

    func showWorkspacePicker(suggestedHost: String?) {
        Task {
            do { _ = try await chooseWorkspace(fromShortcuts: false, suggestedHost: suggestedHost) }
            catch is CancellationError { return }
            catch { presentWorkspaceError(error) }
        }
    }

    /// Always ask the person in AkiTTY. A shortcut cannot supply a destination,
    /// choose a workspace by name, or enable a new approval attachment.
    func chooseWorkspace(fromShortcuts: Bool, suggestedHost: String? = nil) async throws -> TerminalWindow {
        try Task.checkCancellation()
        guard allowsTabTransfer, !choosingWorkspace, NSApp.modalWindow == nil else {
            throw AkittyError.core("Finish the current dialog in AkiTTY before attaching a workspace.")
        }
        choosingWorkspace = true
        defer { choosingWorkspace = false }
        let hostField = Self.workspaceField("SSH host (blank for this Mac)", identifier: "workspace-host")
        if !fromShortcuts {
            hostField.stringValue = suggestedHost ?? UserDefaults.standard.string(forKey: "lastWorkspaceHost") ?? ""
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
                               rememberHost: Bool = true, starter: WorkspaceStarter? = nil) async throws -> TerminalWindow {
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
                                                     allowRequests: allowRequests, preferences: .load(), starter: starter)
        guard allowsTabTransfer, !Task.isCancelled else {
            opening.discard()
            if starter != nil, allowsTabTransfer {
                throw WorkspaceAttachment.StarterFailure.unmounted("Opening the window was cancelled.")
            }
            throw CancellationError()
        }
        // A replacement may have reused the name. Preserve the old view so
        // the person can still inspect its last snapshot.
        let stale = windows.filter {
            $0.workspace == target && $0.active?.session.workspaceDisconnected == true &&
                $0.active?.session.workspacePane?.attachment.workspaceID == workspaceID && !create && workspaceID != nil
        }
        let controller: TerminalWindow
        do { controller = try showWorkspaceTerminal(opening) }
        catch where starter != nil { throw WorkspaceAttachment.StarterFailure.unmounted(error.localizedDescription) }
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

    @objc func detachPersistentWorkspace(_ sender: Any?) {
        (NSApp.keyWindow?.windowController as? TerminalWindow)?.detachWorkspace()
    }

    @objc func endPersistentWorkspace(_ sender: Any?) {
        (NSApp.keyWindow?.windowController as? TerminalWindow)?.confirmWorkspaceEnd()
    }

    func endWorkspace(in controller: TerminalWindow, session: TerminalSession) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak controller] in
            let result = Result { try session.endWorkspace() }
            DispatchQueue.main.async {
                do {
                    let warning = try result.get()
                    self?.workspacePaneLabels.remove(session, entireWorkspace: true)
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

    private static func workspaceField(_ label: String, identifier: String, width: CGFloat = 320) -> NSTextField {
        let field = NSTextField(string: "")
        field.placeholderString = label
        field.setSpokenName(label)
        field.setAccessibilityIdentifier(identifier)
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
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

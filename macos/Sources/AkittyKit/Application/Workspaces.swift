import AppKit

extension AkittyApplication {
    @MainActor final class WorkspaceCreationForm: NSObject, NSTextFieldDelegate {
        typealias Selection = (target: WorkspaceTarget, directory: String?, starter: WorkspaceStarter?, labelPanes: Bool, allowRequests: Bool)
        private static let layouts: [(title: String, starter: WorkspaceStarter?, labelPanes: Bool)] = [
            ("1 shell", nil, false),
            (WorkspaceStarter.three.title, .three, false),
            (WorkspaceStarter.five.title, .five, false),
            ("3 shells · Labels for Agent, Tests, Logs", .three, true),
            ("5 shells · Labels for Agents 1–3, Tests, Logs", .five, true),
        ]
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
            layout.addItems(withTitles: Self.layouts.map(\.title))
            layout.target = self
            layout.action = #selector(layoutChanged)
            layout.setAccessibilityLabel("Starting layout")
            layout.setAccessibilityIdentifier("workspace-starter")
            layout.toolTip = "On this Mac, 3 shells open in two tabs (2 + 1) and 5 in three tabs (2 + 2 + 1). Labels are temporary names. No commands are sent."
            layout.setAccessibilityHelp(layout.toolTip)
            let layoutRow = NSStackView(views: [NSTextField(labelWithString: "Layout"), layout])
            layoutRow.orientation = .horizontal
            remoteFolder.isHidden = true
            prompt.messageText = "New Workspace"
            prompt.window.identifier = NSUserInterfaceItemIdentifier("workspace-create-dialog")
            prompt.informativeText = """
                Shells start in the same folder and run their usual startup files. Optional labels are temporary names only. AkiTTY sends no commands. Use ⌘D to split or ⌘T for a tab. Closing the window keeps shells running.

                Local review applies to all panes and requires integrated bash or zsh and Local Agent Requests. For SSH, choose Agent → \(AkittyApplication.sshReviewTitle) after connecting.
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
            guard Self.layouts.indices.contains(index) else {
                throw AkittyError.core("Choose a starting layout.")
            }
            let layout = Self.layouts[index]
            if let machine {
                guard WorkspaceTarget.validHost(machine) else {
                    throw AkittyError.core("Enter an SSH host alias or user@host. Put ports and IPv6 addresses in your SSH configuration.")
                }
                guard approval.state == .off else { throw AkittyError.core("Local approval is unavailable for SSH.") }
                guard layout.starter == nil else { throw AkittyError.core("Choose 1 shell for SSH.") }
            }
            // Read the field for the chosen host even when AppKit coalesces
            // change notifications. A Mac path must never become an SSH path.
            let path = (machine == nil ? folder : remoteFolder).stringValue
            if !path.isEmpty { try WorkspaceClient.validateStartingPath(path) }
            return (WorkspaceTarget(host: machine, name: name.stringValue), path.isEmpty ? nil : path,
                    layout.starter, layout.labelPanes, approval.state == .on)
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
            if choice.labelPanes, let starter = choice.starter {
                do { try workspacePaneLabels.checkSpace(for: starter) }
                catch {
                    form.correct(AkittyError.core("\(error.localizedDescription) Choose a layout without labels or clear some temporary labels."), in: form.layout)
                    continue
                }
            }
            do {
                let window = try await openWorkspace(choice.target, create: true, directory: choice.directory,
                                                     allowRequests: choice.allowRequests, starter: choice.starter)
                if choice.labelPanes, let starter = choice.starter {
                    do { try labelStarter(starter, in: window) }
                    catch {
                        // A manual edit may have used the final slots while the helper opened the shells.
                        let alert = NSAlert()
                        alert.messageText = "Workspace \(choice.target.name) opened without automatic labels."
                        alert.informativeText = "\(error.localizedDescription) Your shells are already open. Use Shell → Current Workspace → Label Workspace Pane… to edit individual names."
                        alert.runModal()
                    }
                }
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
        Task { [self] in
            guard allowsTabTransfer, !choosingWorkspace, NSApp.modalWindow == nil else { return }
            do { _ = try await chooseWorkspace(.menu()) }
            catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, allowsTabTransfer else { return }
                // An unrelated modal can open while a slow catalog request is
                // in flight. Do not stack a second modal over that decision.
                RunLoop.main.perform(inModes: [.default]) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.allowsTabTransfer, !self.choosingWorkspace, NSApp.modalWindow == nil else { return }
                        self.presentWorkspaceError(error)
                    }
                }
            }
        }
    }

    enum WorkspacePickerSource {
        case menu(suggestedHost: String? = nil)
        case shortcuts
        case localOverview
        case reattach(WorkspaceTarget, id: String)

        var fromOverview: Bool {
            if case .localOverview = self { return true }
            return false
        }
        var fromShortcuts: Bool {
            if case .shortcuts = self { return true }
            return false
        }
    }

    /// Always ask the person in AkiTTY. A shortcut cannot supply a destination,
    /// choose a workspace by name, or enable a new approval attachment.
    func chooseWorkspace(_ source: WorkspacePickerSource, in parent: NSWindow? = nil) async throws -> TerminalWindow {
        try Task.checkCancellation()
        guard allowsTabTransfer, !choosingWorkspace, NSApp.modalWindow == nil else {
            throw AkittyError.core("Finish the current dialog or workspace connection in AkiTTY before attaching a workspace.")
        }
        choosingWorkspace = true
        defer { choosingWorkspace = false }
        let host: String?
        let prompt = NSAlert()
        switch source {
        case .localOverview:
            host = nil
        case .reattach(let target, let id):
            guard WorkspaceTarget.validID(id) else { throw AkittyError.core("The original workspace identity is unavailable.") }
            prompt.messageText = "Check for the original workspace “\(target.name)”?"
            prompt.window.identifier = NSUserInterfaceItemIdentifier("workspace-reconnect-dialog")
            let location = target.host.map { "Contact SSH host \($0)" } ?? "Check this Mac"
            prompt.informativeText = "\(location) for the same workspace. You can review its status before reattaching. No commands will be resent."
            prompt.addButton(withTitle: "Check Workspace")
            prompt.addButton(withTitle: "Cancel")
            try await confirmWorkspaceDialog(prompt, in: parent)
            host = target.host
        case .menu, .shortcuts:
            let hostField = Self.workspaceField("SSH host (blank for this Mac)", identifier: "workspace-host")
            if case .menu(let suggestedHost) = source {
                hostField.stringValue = suggestedHost ?? workspaceDefaults.string(forKey: "lastWorkspaceHost") ?? ""
            }
            prompt.messageText = "Attach Workspace"
            prompt.window.identifier = NSUserInterfaceItemIdentifier("workspace-host-dialog")
            prompt.informativeText = "Select the machine that is running your workspace."
            Self.workspaceFields([hostField], in: prompt)
            prompt.window.initialFirstResponder = hostField
            prompt.addButton(withTitle: "List Workspaces")
            prompt.addButton(withTitle: "Cancel")
            try await confirmWorkspaceDialog(prompt, in: parent)
            host = hostField.stringValue.isEmpty ? nil : hostField.stringValue
        }
        let catalog = try await workspaceClient.catalog(host: host, existingLocalOnly: source.fromOverview)
        try Task.checkCancellation()
        guard allowsTabTransfer else { throw CancellationError() }
        guard NSApp.modalWindow == nil else {
            throw AkittyError.core("The workspace list arrived while another dialog was open. Finish that dialog and try again.")
        }
        let form = try WorkspaceAttachmentForm(catalog, host: host, source: source, windows: windows)
        try await confirmWorkspaceDialog(form.prompt, in: parent)
        let (entry, allowRequests) = try form.selection()
        if let owner = form.existingWindow {
            // "Show Window" must never turn into a new attachment if the
            // selected window went away while the sheet was open.
            guard allowsTabTransfer, windows.contains(where: { $0 === owner }), !owner.workspaceEditing,
                  WorkspaceAttachmentForm.matches(owner, entry) else {
                throw AkittyError.core("That window changed. List local workspaces again.")
            }
            owner.showWindow(nil)
            owner.window?.makeKeyAndOrderFront(nil)
            return owner
        }
        return try await openWorkspace(WorkspaceTarget(host: host, name: entry.name),
                                       instance: host == nil ? entry.approval_instance : nil, workspaceID: entry.workspace_id,
                                       allowRequests: allowRequests,
                                       rememberHost: !source.fromShortcuts && !form.reattaching && !source.fromOverview)
    }

    @objc func shareDetachedWorkspace(_ sender: Any?) {
        remoteControl.chooseBackground { [weak self] in
            guard let self, self.allowsTabTransfer, !self.choosingWorkspace, NSApp.modalWindow == nil else { return }
            self.choosingWorkspace = true
            defer { self.choosingWorkspace = false }
            do { try await self.chooseBackgroundWorkspace() }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.presentWorkspaceError(error) } }
        }
    }

    private func chooseBackgroundWorkspace() async throws {
        let hostField = Self.workspaceField("SSH host (blank for this Mac)", identifier: "workspace-host")
        let prompt = NSAlert()
        prompt.window.identifier = NSUserInterfaceItemIdentifier("background-host")
        prompt.messageText = "Share Detached Workspace to Remote Control"
        prompt.informativeText = "Your phone can control selected panes while the workspace window stays closed. Leave the SSH host blank for this Mac or enter the host where the detached workspace runs. You have two minutes to finish setup."
        Self.workspaceFields([hostField], in: prompt)
        prompt.window.initialFirstResponder = hostField
        prompt.addButton(withTitle: "List Workspaces")
        prompt.addButton(withTitle: "Cancel")
        try await confirmWorkspaceDialog(prompt, in: nil)
        let host = hostField.stringValue.isEmpty ? nil : hostField.stringValue
        let entries = try await workspaceClient.list(host: host).filter(RemoteWorkspaceLease.eligible)
        try Task.checkCancellation()
        guard allowsTabTransfer, NSApp.modalWindow == nil else { throw CancellationError() }
        guard !entries.isEmpty else {
            throw AkittyError.core("No available detached workspaces. Check that a shell is running, the workspace is detached and the helper supports workspace IDs.")
        }

        let picker = NSPopUpButton(frame: .zero)
        picker.widthAnchor.constraint(equalToConstant: 420).isActive = true
        picker.setAccessibilityIdentifier("detached-workspace")
        picker.addItems(withTitles: entries.map(\.pickerTitle))
        let choice = NSAlert()
        choice.window.identifier = NSUserInterfaceItemIdentifier("background-picker")
        choice.messageText = "Choose a workspace on \(host ?? "this Mac")"
        choice.informativeText = "The workspace will be busy while you choose panes and until sharing stops. Cancel to release it."
        Self.workspaceFields([picker], in: choice)
        choice.addButton(withTitle: "Choose Panes")
        choice.addButton(withTitle: "Cancel")
        try await confirmWorkspaceDialog(choice, in: nil)
        guard entries.indices.contains(picker.indexOfSelectedItem) else { throw CancellationError() }
        let entry = entries[picker.indexOfSelectedItem]
        let lease = try await RemoteWorkspaceLease.acquire(entry, host: host, client: workspaceClient) { layout in
            guard self.allowsTabTransfer, NSApp.modalWindow == nil else { throw CancellationError() }
            let review = NSAlert()
            review.window.identifier = NSUserInterfaceItemIdentifier("background-review")
            review.messageText = "Share panes in \(entry.name) on \(host ?? "this Mac")?"
            review.informativeText = "Select one or more panes. After you approve pairing, the phone can type and see each selected screen and its last 200 lines. The screen and typing are encrypted between the Mac and the phone. Agent requests stay off. Stop sharing to change panes."
            let boxes = layout.tabs.enumerated().flatMap { index, tab in
                tab.panes.map { id in
                    let box = NSButton(checkboxWithTitle: "Tab \(index + 1) · Pane \(id)", target: nil, action: nil)
                    box.setAccessibilityIdentifier("background-pane-\(id)")
                    return box
                }
            }
            Self.workspaceFields(boxes, in: review)
            review.addButton(withTitle: "Start Pairing")
            review.addButton(withTitle: "Cancel")
            try await self.confirmWorkspaceDialog(review, in: nil)
            return Set(zip(layout.ids, boxes).compactMap { $1.state == .on ? $0 : nil })
        }
        guard allowsTabTransfer, NSApp.modalWindow == nil else { lease.release(); throw CancellationError() }
        try remoteControl.startBackground(lease) { [weak self] opening in
            guard let self, self.allowsTabTransfer else { throw CancellationError() }
            try self.showWorkspaceTerminal(opening)
            self.windows.filter {
                $0.workspace == WorkspaceTarget(host: host, name: entry.name) && $0.active?.session.workspaceDisconnected == true &&
                    $0.active?.session.workspacePane?.attachment.workspaceID == entry.workspace_id
            }.forEach { $0.window?.close() }
        }
    }

    private func confirmWorkspaceDialog(_ prompt: NSAlert, in parent: NSWindow?) async throws {
        let window = prompt.window
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: NSApplication.ModalResponse
            if let parent {
                guard parent.attachedSheet == nil else {
                    throw AkittyError.core("Finish the dialog in this window before reattaching.")
                }
                result = await prompt.beginSheetModal(for: parent)
            } else {
                result = prompt.runModal()
            }
            guard result == .alertFirstButtonReturn else { throw CancellationError() }
            try Task.checkCancellation()
        } onCancel: {
            // AppKit runs a nested event loop while a prompt is open. A
            // cancelled shortcut must never dismiss a later, unrelated alert.
            RunLoop.main.perform(inModes: [.modalPanel, .default]) {
                MainActor.assumeIsolated {
                    if let parent = window.sheetParent, parent.attachedSheet === window {
                        parent.endSheet(window, returnCode: .abort)
                    } else if NSApp.modalWindow === window { NSApp.abortModal() }
                }
            }
        }
    }

    @MainActor final class WorkspaceAttachmentForm: NSObject {
        let prompt = NSAlert()
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 460, height: 28))
        let approval = AkittyApplication.workspaceApprovalCheckbox()
        let reattaching: Bool
        private let entries: [WorkspaceListing]
        private let offersReview: Bool
        private var selectedIndex: Int?
        private let localOverview: Bool
        private let openWindows: [Int: TerminalWindow]
        private let detail = NSTextField(wrappingLabelWithString: "")
        var existingWindow: TerminalWindow? { selectedIndex.flatMap { openWindows[$0] } }

        static func matches(_ window: TerminalWindow, _ entry: WorkspaceListing) -> Bool {
            guard let id = entry.workspace_id, window.workspace == WorkspaceTarget(host: nil, name: entry.name),
                  let session = window.active?.session, !session.workspaceDisconnected else { return false }
            return session.workspacePane?.attachment.workspaceID == id
        }

        init(_ catalog: WorkspaceCatalog, host: String?, source: WorkspacePickerSource, windows: [TerminalWindow] = []) throws {
            localOverview = source.fromOverview
            guard !localOverview || host == nil else { throw AkittyError.core("The local workspace list cannot use SSH.") }
            if case .reattach(let target, let id) = source {
                guard target.host == host else { throw AkittyError.core("The workspace host changed.") }
                entries = [try catalog.originalWorkspace(named: target.name, id: id)]
                reattaching = true
            } else {
                let location = host.map { "SSH host \($0)" } ?? "this Mac"
                guard !catalog.entries.isEmpty else {
                    throw AkittyError.core("No workspaces found on \(location). If the daemon stopped, its shells are no longer available.")
                }
                guard catalog.entries.contains(where: { $0.unavailable != true }) else {
                    throw AkittyError.core("All workspaces on \(location) are unavailable. List workspaces again later.")
                }
                entries = catalog.entries
                reattaching = false
            }
            var live: [Int: TerminalWindow] = [:]
            if localOverview {
                for (index, entry) in entries.enumerated() {
                    live[index] = windows.first { Self.matches($0, entry) }
                }
            }
            openWindows = live
            offersReview = host == nil && !source.fromShortcuts && entries.enumerated().contains { index, entry in
                entry.unavailable != true && entry.approval_instance != nil &&
                    (!source.fromOverview || !entry.attached && live[index] == nil)
            }
            super.init()
            prompt.window.identifier = NSUserInterfaceItemIdentifier("workspace-picker-dialog")
            prompt.messageText = host.map { "Workspaces on \($0)" } ?? "Workspaces on This Mac"
            picker.setAccessibilityLabel("Workspace")
            picker.setAccessibilityIdentifier("workspace-picker")
            picker.cell?.lineBreakMode = .byTruncatingMiddle
            picker.menu?.autoenablesItems = false
            if entries.count > 1 {
                picker.addItem(withTitle: "Choose a workspace…")
                picker.lastItem?.tag = -1
                picker.lastItem?.isEnabled = false
            }
            for (index, entry) in entries.enumerated() {
                let reviewable = host == nil && entry.unavailable != true && entry.approval_instance != nil && mayAttach(index)
                let attached = openWindows[index] == nil ? "Attached elsewhere" : "Open in this app"
                let title = localOverview ? entry.pickerTitle(attachedLabel: attached) : entry.pickerTitle
                picker.addItem(withTitle: title + (reviewable ? " · local approvals" : ""))
                picker.lastItem?.toolTip = picker.lastItem?.title
                picker.lastItem?.tag = index
                picker.lastItem?.isEnabled = entry.unavailable != true
            }
            picker.selectItem(at: 0)
            picker.target = self
            picker.action = #selector(selectionChanged)
            if localOverview {
                detail.setAccessibilityIdentifier("workspace-selection-status")
                detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                detail.widthAnchor.constraint(equalToConstant: 460).isActive = true
                detail.lineBreakMode = .byCharWrapping
                // An alert fixes the accessory size before the first selection.
                let bounds = NSRect(x: 0, y: 0, width: 460, height: 500)
                let height = entries.indices.reduce(CGFloat(40)) { height, index in
                    detail.stringValue = explanation(for: index)
                    return max(height, detail.cell?.cellSize(forBounds: bounds).height ?? 0)
                }
                detail.heightAnchor.constraint(equalToConstant: ceil(height)).isActive = true
                picker.widthAnchor.constraint(equalToConstant: 460).isActive = true
                AkittyApplication.workspaceFields(offersReview ? [picker, detail, approval] : [picker, detail], in: prompt)
                if offersReview { prompt.informativeText = "Changing the selection clears the review checkbox." }
            } else if source.fromShortcuts {
                prompt.informativeText = "New attachments have agent requests turned off."
                prompt.accessoryView = picker
            } else if offersReview {
                prompt.informativeText = "Review is optional for workspaces marked “local approvals”. Changing your selection clears the checkbox."
                picker.widthAnchor.constraint(equalToConstant: 460).isActive = true
                AkittyApplication.workspaceFields([picker, approval], in: prompt)
            } else { prompt.accessoryView = picker }
            let current = localOverview ? "" : "Showing an already attached window keeps its current setting."
            prompt.informativeText = [catalog.capacity, prompt.informativeText, current].filter { !$0.isEmpty }.joined(separator: "\n\n")
            prompt.window.initialFirstResponder = picker
            prompt.addButton(withTitle: reattaching ? "Reattach" : "Attach")
            prompt.addButton(withTitle: "Cancel")
            selectionChanged()
        }

        private var currentIndex: Int? {
            guard let item = picker.selectedItem, item.isEnabled, entries.indices.contains(item.tag),
                  entries[item.tag].unavailable != true else { return nil }
            return item.tag
        }

        private func mayAttach(_ index: Int) -> Bool {
            !localOverview || (!entries[index].attached && openWindows[index] == nil)
        }

        private func explanation(for index: Int) -> String {
            let entry = entries[index]
            let text: String
            if openWindows[index] != nil { text = "Showing this window keeps its current review setting." }
            else if entry.attached { text = "Already attached. Detach the other client and list local workspaces again." }
            else if entry.exited { text = "All shells exited. Attach to read their output." }
            else { text = "Attach to view this workspace on this Mac." }
            return entry.pickerTitle + "\n" + text
        }

        @objc private func selectionChanged() {
            // A checkbox chosen for one workspace cannot follow the popup to another.
            selectedIndex = currentIndex
            picker.toolTip = picker.titleOfSelectedItem
            picker.setAccessibilityHelp(picker.toolTip)
            approval.state = .off
            approval.isEnabled = offersReview && selectedIndex.map { mayAttach($0) && entries[$0].approval_instance != nil } == true
            prompt.buttons.first?.isEnabled = selectedIndex != nil
            guard localOverview else { return }
            prompt.buttons.first?.title = existingWindow == nil ? "Attach" : "Show Window"
            if let index = selectedIndex {
                prompt.buttons.first?.isEnabled = mayAttach(index) || existingWindow != nil
                detail.stringValue = explanation(for: index)
            } else {
                detail.stringValue = "Choose a workspace. Unavailable workspaces cannot be attached."
            }
            picker.setAccessibilityHelp(detail.stringValue)
        }

        func selection() throws -> (WorkspaceListing, Bool) {
            guard let index = currentIndex, index == selectedIndex else {
                throw AkittyError.core("Choose an available workspace before attaching.")
            }
            let entry = entries[index]
            guard mayAttach(index) || existingWindow != nil else {
                throw AkittyError.core("This workspace is already attached. List local workspaces again.")
            }
            guard approval.state == .off || (offersReview && mayAttach(index) && approval.state == .on && entry.approval_instance != nil) else {
                throw AkittyError.core("This selection cannot receive local agent requests.")
            }
            return (entry, approval.state == .on)
        }
    }

    private func openWorkspace(_ target: WorkspaceTarget, create: Bool = false, directory: String? = nil,
                               instance: String? = nil, workspaceID: String? = nil, allowRequests: Bool = false,
                               rememberHost: Bool = true, starter: WorkspaceStarter? = nil) async throws -> TerminalWindow {
        try Task.checkCancellation()
        guard allowsTabTransfer else { throw CancellationError() }
        // A name can be reused. Only retire a last-screen copy after showing
        // a working window with the very same identity.
        func didShowWorkspace() {
            if rememberHost { workspaceDefaults.set(target.host, forKey: "lastWorkspaceHost") }
            guard !create, let workspaceID else { return }
            let stale = windows.filter {
                $0.workspace == target && $0.active?.session.workspaceDisconnected == true &&
                    $0.active?.session.workspacePane?.attachment.workspaceID == workspaceID
            }
            stale.forEach { $0.window?.close() }
        }
        if !create, let current = windows.first(where: {
            $0.workspace == target && $0.active?.session.workspaceDisconnected == false
        }) {
            guard current.active?.session.workspacePane?.attachment.workspaceID == workspaceID else {
                throw AkittyError.core("An open window uses the same name for a different workspace. Check that window and detach it before trying again.")
            }
            guard !current.workspaceEditing else { throw AkittyError.core("Wait for the current workspace change to finish.") }
            current.showWindow(nil)
            current.window?.makeKeyAndOrderFront(nil)
            didShowWorkspace()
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
        let controller: TerminalWindow
        do { controller = try showWorkspaceTerminal(opening) }
        catch where starter != nil { throw WorkspaceAttachment.StarterFailure.unmounted(error.localizedDescription) }
        didShowWorkspace()
        return controller
    }

    static let sshReviewTitle = "Review SSH Agent Requests (Preview)…"

    static func sshReviewPrompt(target: String) -> NSAlert {
        let prompt = NSAlert()
        prompt.messageText = "Review SSH permission requests for \(target)? (Preview)"
        prompt.informativeText = """
            Continue only if you trust this SSH host and account. A configured Claude Code or Codex hook can ask you about one Bash command at a time. The remote agent runs it. Agent identity and directory are unverified.

            Review stops when you detach or reclaim control. If no answer arrives, the agent handles its own prompt. This does not grant terminal input or connect the remote host to Local Agent Requests.
            """
        let cancel = prompt.addButton(withTitle: "Cancel")
        prompt.addButton(withTitle: "Review This Pane").keyEquivalent = ""
        // Assigning the default cell overrides the Cancel key when AppKit lays out the alert.
        cancel.keyEquivalent = "\u{1b}"
        prompt.layout()
        prompt.window.initialFirstResponder = cancel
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
                    self?.forgetEndedPane(session, entireWorkspace: true)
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

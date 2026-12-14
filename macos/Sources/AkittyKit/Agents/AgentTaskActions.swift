import AppKit

extension AkittyApplication {
    func terminal(for task: AgentTask, role: AgentTaskPane.Role) -> TerminalView? {
        windows.flatMap(\.panes).map(\.terminal).first {
            !$0.isShutdown && $0.agentTask?.role == role && $0.agentTask?.task == task
        }
    }

    func showTaskReview(_ task: AgentTask) {
        if taskReview == nil { taskReview = AgentTaskReviewController(app: self) }
        taskReview?.show(task)
    }

    @objc func reviewAgentTask(_ sender: Any?) {
        if let task = (NSApp.keyWindow?.windowController as? TerminalWindow)?.active?.agentTask?.task {
            showTaskReview(task)
        } else {
            NSAlert(error: AkittyError.core("Focus an agent task pane, or select a task in Agent Overview.")).runModal()
        }
    }

    @objc func newAgentTask(_ sender: Any?) { startAgentTask(preselect: nil) }

    func startAgentTask(preselect agentID: String?) {
        guard !taskOperationInProgress, allowsTabTransfer else { return }
        guard let terminal = intentWindow()?.active, terminal.session.workspace == nil else {
            NSAlert(error: AkittyError.core("Open an AkiTTY terminal in a local Git repository first.")).runModal()
            return
        }
        let directory = (try? terminal.session.shellState())?.shell?.cwd ?? terminal.startingDirectory
        taskOperationInProgress = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.taskOperationInProgress = false }
            do {
                let repository = try await Task.detached { try AgentTaskGit.repository(at: directory) }.value
                guard self.allowsTabTransfer, let options = Self.taskOptions(repository, preselect: agentID) else { return }
                let storage = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("Akitty/Worktrees", isDirectory: true)
                let task = try await Task.detached {
                    try AgentTaskGit.makeTask(in: repository, branch: options.branch, base: options.base,
                                              existing: options.existing, storage: storage, agentID: options.agentID)
                }.value
                let agent = try self.openAgentTask(task, profile: options.profile)
                if options.connect, let cli = AgentCLI.all.first(where: { $0.id == options.agentID }) {
                    try cli.connect(in: self)
                }
                if let path = options.agentPath { try self.launchAgentCLI(path, in: agent) }
            } catch { NSAlert(error: error).runModal() }
        }
    }

    private struct TaskOptions: Sendable {
        let branch: String
        let base: String
        let existing: String?
        let agentID: String?
        let agentPath: String?
        let profile: UUID?
        let connect: Bool
    }

    private static func taskOptions(_ repository: AgentTaskGit.Repository, preselect: String?) -> TaskOptions? {
        let alert = NSAlert()
        alert.messageText = "New Agent Task"
        alert.informativeText = repository.root + "\n\nNew worktrees use the repository’s configured Git checkout filters."
        alert.addButton(withTitle: "Create Worktree").keyEquivalent = ""
        alert.addButton(withTitle: "Choose Existing…").keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let branch = NSTextField(string: "")
        branch.placeholderString = "New branch name"
        let base = NSTextField(string: "HEAD")
        let agentPicker = NSPopUpButton()
        let agents = AgentCLI.all.compactMap { cli in AgentCLI.locate(cli.executable).map { (cli, $0) } }
        agentPicker.addItems(withTitles: ["Shell only"] + agents.map { $0.0.name })
        if let index = agents.firstIndex(where: { $0.0.id == preselect }) { agentPicker.selectItem(at: index + 1) }
        let profiles = TerminalPreferences.load().profiles
        let profilePicker = NSPopUpButton()
        for name in ["Default Settings"] + profiles.map(\.name) {
            profilePicker.menu?.addItem(NSMenuItem(title: name, action: nil, keyEquivalent: ""))
        }
        profilePicker.selectItem(at: 0)
        let connect = NSButton(checkboxWithTitle: "Enable Requests and set up the selected agent", target: nil, action: nil)
        connect.toolTip = "Local Agent Requests apply across all AkiTTY panes for this app launch."
        connect.isEnabled = AgentCLI.bundledCompanion != nil && !agents.isEmpty
        let fields = [branch, base, agentPicker, profilePicker, connect]
        let labels = ["Branch", "Review base", "Agent", "Profile", "Integration"]
        let rows = zip(labels, fields).map { label, field in [NSTextField(labelWithString: label), field] }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 8
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        for (field, label) in zip(fields, labels) {
            field.setAccessibilityLabel(label)
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 230).isActive = true
        }
        alert.accessoryView = grid
        alert.window.initialFirstResponder = branch
        let choice = alert.runModal()
        var existing: String?
        switch choice {
        case .alertFirstButtonReturn: break
        case .alertSecondButtonReturn:
            let panel = NSOpenPanel()
            panel.prompt = "Open Worktree"
            panel.directoryURL = URL(fileURLWithPath: repository.root)
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            guard panel.runModal() == .OK else { return nil }
            existing = panel.url?.path
            guard existing != nil else { return nil }
        default: return nil
        }
        let picked = agents.indices.contains(agentPicker.indexOfSelectedItem - 1) ? agents[agentPicker.indexOfSelectedItem - 1] : nil
        let profile = profiles.indices.contains(profilePicker.indexOfSelectedItem - 1) ? profiles[profilePicker.indexOfSelectedItem - 1].id : nil
        return TaskOptions(branch: branch.stringValue, base: base.stringValue, existing: existing,
                           agentID: picked?.0.id, agentPath: picked?.1, profile: profile, connect: connect.state == .on)
    }
}

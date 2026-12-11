import AppKit

struct ObservedTaskCommand: Decodable, Equatable {
    let id: UInt64
    let command: String
    let cwd: String?
    let ended_ms: UInt64?
    let exit_code: Int?
    let interrupted: Bool

    var label: String {
        let result: String
        if interrupted { result = "Interrupted" }
        else if let exit_code { result = "Exit \(exit_code)" }
        else { result = ended_ms == nil ? "Running" : "Exit unknown" }
        let name = command.isEmpty ? "Command \(id)" : String(AgentTaskGit.display(command).prefix(100))
        return "\(result) · \(name)"
    }

    static func history(from session: TerminalSession) throws -> [Self] {
        struct History: Decodable { let commands: [ObservedTaskCommand] }
        return try JSONDecoder().decode(History.self, from: session.commandHistory()).commands.reversed()
    }

    func output(from session: TerminalSession) throws -> String {
        struct Output: Decodable { let output_base64: String; let truncated: Bool }
        let output = try JSONDecoder().decode(Output.self, from: session.commandOutput(id))
        guard let bytes = Data(base64Encoded: output.output_base64) else { throw AkittyError.core("The retained output could not be decoded.") }
        let notice = output.truncated ? "\n\n[Output was truncated.]" : ""
        let directory = cwd.map { "\nReported directory  " + AgentTaskGit.display($0) } ?? ""
        return label + directory + "\n\n" + AgentTaskGit.display(String(decoding: bytes, as: UTF8.self)) + notice
    }
}

@MainActor final class AgentTaskReviewController: NSWindowController {
    private weak var app: AkittyApplication?
    private var task: AgentTask?
    private var revision = UUID()
    private let root = NSTextField(labelWithString: "")
    private let git = NSTextView.scrollableTextView()
    private let tests = NSTextView.scrollableTextView()
    private let commands = NSPopUpButton()
    private let note = NSTextField()
    private let feedback = NSButton(title: "Copy Feedback and Show Agent", target: nil, action: nil)
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private weak var testPane: TerminalView?
    private var observations: [ObservedTaskCommand] = []
    private var diffText: NSTextView { git.documentView as! NSTextView }
    private var outputText: NSTextView { tests.documentView as! NSTextView }

    init(app: AkittyApplication) {
        self.app = app
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 620),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Agent Task Review"
        window.minSize = NSSize(width: 610, height: 370)
        window.isReleasedWhenClosed = false
        window.center()

        for (view, label) in [(diffText, "Git changes"), (outputText, "Observed shell output")] {
            view.isEditable = false
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.setAccessibilityLabel(label)
            view.textContainerInset = NSSize(width: 7, height: 7)
        }
        root.lineBreakMode = .byTruncatingMiddle
        root.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refreshButton.target = self; refreshButton.action = #selector(refresh(_:))
        let header = NSStackView(views: [root, refreshButton]); header.orientation = .horizontal; header.spacing = 8
        commands.target = self; commands.action = #selector(showOutput(_:))
        commands.setAccessibilityLabel("Observed test commands")
        let observation = NSTextField(labelWithString: "Shell observations · unverified")
        observation.textColor = .secondaryLabelColor
        let testHeader = NSStackView(views: [commands, observation]); testHeader.orientation = .horizontal; testHeader.spacing = 8
        let tabs = NSTabView(frame: NSRect(x: 0, y: 0, width: 900, height: 560))
        let diffTab = NSTabViewItem(); diffTab.label = "Changes"
        let testsTab = NSTabViewItem(); testsTab.label = "Tests"
        let testContent = NSView(frame: NSRect(x: 0, y: 0, width: 860, height: 530))
        let gitContent = NSView(frame: testContent.frame)
        note.placeholderString = "Review note or select diff text"
        note.setAccessibilityLabel("Review note")
        feedback.target = self; feedback.action = #selector(copyFeedback(_:))
        let feedbackRow = NSStackView(views: [note, feedback]); feedbackRow.orientation = .horizontal; feedbackRow.spacing = 8
        Self.stack(git, below: nil, above: feedbackRow, in: gitContent)
        Self.stack(tests, below: testHeader, above: nil, in: testContent)
        diffTab.view = gitContent; testsTab.view = testContent
        tabs.addTabViewItem(diffTab); tabs.addTabViewItem(testsTab)
        let content = NSView(frame: window.contentView?.bounds ?? .zero)
        Self.stack(tabs, below: header, above: nil, in: content)
        window.contentView = content
    }
    required init?(coder: NSCoder) { nil }

    private static func stack(_ body: NSView, below header: NSView?, above footer: NSView?, in container: NSView) {
        for view in [header, body, footer].compactMap({ $0 }) {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
                view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10)
            ])
        }
        body.topAnchor.constraint(equalTo: header?.bottomAnchor ?? container.topAnchor, constant: 8).isActive = true
        body.bottomAnchor.constraint(equalTo: footer?.topAnchor ?? container.bottomAnchor, constant: -8).isActive = true
        header?.topAnchor.constraint(equalTo: container.topAnchor, constant: 8).isActive = true
        footer?.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8).isActive = true
    }

    func show(_ task: AgentTask) {
        if self.task?.id != task.id { note.stringValue = "" }
        self.task = task
        root.stringValue = "\(task.name)   ·   \(task.worktree)"
        root.toolTip = task.worktree
        showWindow(nil); window?.makeKeyAndOrderFront(nil)
        refresh(nil)
    }

    @objc private func refresh(_ sender: Any?) {
        guard let task else { return }
        let token = UUID()
        revision = token
        refreshButton.isEnabled = false
        feedback.isEnabled = false
        diffText.string = "Reading Git changes…"
        refreshOutput(task)
        Task { [weak self] in
            let result = await Task.detached { Result { try AgentTaskGit.review(task) } }.value
            guard let self, self.revision == token else { return }
            self.refreshButton.isEnabled = true
            switch result {
            case .success(let review):
                self.feedback.isEnabled = self.app?.terminal(for: task, role: .agent) != nil
                let base = task.baseCommit.prefix(12)
                var sections = [review.diff.isEmpty ? "No working tree changes against \(base)." : "Working tree against \(base)\n\n" + review.diff]
                if !review.indexDiff.isEmpty { sections.append("Git index against \(base) (includes staged changes)\n\n" + review.indexDiff) }
                if !review.untracked.isEmpty { sections.append("Untracked files\n" + review.untracked.joined(separator: "\n")) }
                if review.filtersDisabled { sections.append("[External Git filters are disabled in this preview.]") }
                if review.truncated { sections.append("[Preview was truncated.]") }
                self.diffText.string = sections.joined(separator: "\n\n")
            case .failure(let error): self.diffText.string = error.localizedDescription
            }
        }
    }

    private func refreshOutput(_ task: AgentTask) {
        let previous = testPane.map { ($0.session.id, commands.indexOfSelectedItem) }
        let oldID = previous.flatMap { observations.indices.contains($0.1) ? observations[$0.1].id : nil }
        testPane = app?.terminal(for: task, role: .tests)
        commands.removeAllItems()
        observations = []
        guard let testPane else { outputText.string = "The task’s Tests pane is closed."; return }
        do { observations = try ObservedTaskCommand.history(from: testPane.session).filter { command in
            command.cwd.map(task.containsDirectory) ?? false
        } }
        catch { outputText.string = error.localizedDescription; return }
        guard !observations.isEmpty else {
            outputText.string = "Run a test in the Tests pane using shell integration, then refresh."
            return
        }
        // Two commands may have the same display label; populate actual items instead of de-duplicating titles.
        for observation in observations { commands.menu?.addItem(NSMenuItem(title: observation.label, action: nil, keyEquivalent: "")) }
        let index = previous?.0 == testPane.session.id ? observations.firstIndex { $0.id == oldID } : nil
        commands.selectItem(at: index ?? 0)
        showOutput(nil)
    }

    @objc private func showOutput(_ sender: Any?) {
        let index = commands.indexOfSelectedItem
        guard let testPane, observations.indices.contains(index) else { return }
        do { outputText.string = try observations[index].output(from: testPane.session) }
        catch { outputText.string = error.localizedDescription }
    }

    @objc private func copyFeedback(_ sender: Any?) {
        guard let task, let app, let terminal = app.terminal(for: task, role: .agent) else {
            feedback.isEnabled = false
            if let window { NSAlert(error: AkittyError.core("The task’s Agent pane is closed.")).beginSheetModal(for: window) }
            return
        }
        let range = diffText.selectedRange()
        let diff = diffText.string as NSString
        let selection = range.length > 0 && NSMaxRange(range) <= diff.length ? diff.substring(with: range) : ""
        let note = AgentTaskGit.display(note.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selection.isEmpty || !note.isEmpty else {
            if let window { NSAlert(error: AkittyError.core("Select some changes or enter a review note.")).beginSheetModal(for: window) }
            return
        }
        let text = ["Review feedback for \(task.name)", String(note.prefix(2048)), String(selection.prefix(4096))]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
            if let window { NSAlert(error: AkittyError.core("The review feedback could not be copied.")).beginSheetModal(for: window) }
            return
        }
        app.revealTerminal(terminal)
    }
}

import AppKit

@MainActor private final class AgentOverviewTable: NSTableView {
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\r", event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           selectedRow >= 0, let action = doubleAction {
            NSApp.sendAction(action, to: target, from: self)
        } else { super.keyDown(with: event) }
    }
}

/// One pane in the agent overview, built only from snapshot fields. Sources stay apart: `controller` is the core's
/// control lease (host state), `programStatus` is program chrome any PTY program can send, and `shellDirectory` is
/// untrusted shell metadata. Terminal text is never read, so no status is inferred from output.
struct AgentOverviewRow: Equatable {
    let sessionID: UInt64
    let title: String
    private let workspaceLabel: String?
    private let paneLabel: String?
    let controller: String
    let agentControlled: Bool
    let programStatus: String?
    let shellDirectory: String?
    let state: String
    let executionEntry: String
    /// Show the open sheet deadline or, while queued, the oldest wait.
    let approvals: String
    let hasOpenSheet: Bool
    let report: String?
    let reportAge: String?
    let inputHint: AgentInputHint?
    /// The conversation an agent in this pane reported, e.g. "Claude Code · 0f3a…"; unverified.
    let agentSession: String
    let attention: AgentAttention.Kind?
    let unread: Bool
    let approvalWait: TimeInterval?
    let taskLabel: String?

    static func describe(_ session: AgentRequests.AgentSession) -> String {
        let name = AgentRequests.agentNames[session.agent] ?? session.agent
        return "\(name) · \(session.sessionID.prefix(8))\(session.sessionID.count > 8 ? "…" : "")\(session.ended ? " (ended)" : "")"
    }

    enum SSHReview { case connecting, active }

    init(sessionID: UInt64, snapshot: Snapshot?, requestsEnabled: Bool = false, pending: AgentRequests.PendingSummary? = nil, agentSession: String? = nil, trustedExecution: String? = nil, attention: AgentAttention = .init(), taskLabel: String? = nil, workspace: WorkspaceTarget? = nil, workspacePane: UInt32? = nil, paneLabel: String? = nil, disconnected: Bool = false, stale: Bool = false, sshReview: SSHReview? = nil,
         receipt: AgentActivityReceipt? = nil, inputHint: AgentInputHint? = nil, now: ContinuousClock.Instant = .now) {
        let pending = disconnected ? nil : pending
        let attention = disconnected || stale ? AgentAttention() : attention
        self.attention = pending == nil ? attention.kind : .approval
        unread = pending != nil || attention.unread
        approvalWait = pending?.oldestWait
        self.taskLabel = taskLabel
        self.paneLabel = workspace == nil ? nil : paneLabel
        self.sessionID = sessionID
        self.agentSession = disconnected || stale ? "—" : agentSession ?? "—"
        let visible = !disconnected && !stale && snapshot?.exited != true
        report = visible ? receipt?.summary : nil
        reportAge = visible ? receipt?.age(at: now) : nil
        self.inputHint = visible ? inputHint : nil
        hasOpenSheet = pending?.sheetSeconds != nil
        if let pending, let seconds = pending.sheetSeconds {
            approvals = "\(pending.count) waiting · sheet \(seconds)s left"
        } else {
            approvals = pending.map { "\($0.count) waiting · oldest \(Int($0.oldestWait.rounded(.down))) s" } ?? "None"
        }
        workspaceLabel = workspace.map { target in
            target.title + (workspacePane.map { " · Pane \($0)" } ?? "")
        }
        title = workspaceLabel.map { "Workspace · \($0)" } ?? TabTitle.stable(snapshot?.title ?? "")
        agentControlled = !disconnected && !stale && snapshot?.control?.agent == true
        let trustedOwner = workspace == nil ? snapshot?.control?.trustedAgentName : nil
        if disconnected { controller = "—" }
        else if stale { controller = "Unknown" }
        else { controller = trustedOwner.map { "Trusted: \($0)" } ?? (agentControlled ? "Agent: \(snapshot?.control?.owner ?? "unknown")" : "Human") }
        var reported: [String] = []
        switch snapshot?.chrome?.mark {
        case .idle?: reported.append("idle")
        case .busy?: reported.append("busy")
        case .error?: reported.append("error")
        case .frame?, nil: break
        }
        if let presentation = snapshot?.chrome?.presentation { reported.append(presentation) }
        if let status = snapshot?.program_status?.presentation { reported.insert(status, at: 0) }
        programStatus = disconnected || stale || reported.isEmpty ? nil : reported.joined(separator: " · ")
        shellDirectory = disconnected || stale ? nil : snapshot?.shell?.cwd
        if agentControlled { executionEntry = trustedOwner.map { "Auto-approved · \($0)" } ?? "Host input lease" }
        else if workspace?.host != nil {
            if disconnected || snapshot?.exited == true || sshReview == nil { executionEntry = "Observation only" }
            else { executionEntry = sshReview == .active ? "SSH permission review (Preview)" : "Connecting SSH review (Preview)…" }
        }
        else if workspace != nil { executionEntry = requestsEnabled && !disconnected && snapshot?.exited != true ? "Review each request" : "Observation only" }
        else { executionEntry = trustedExecution ?? (requestsEnabled && snapshot?.shell?.ready == true ? "Local command requests" : "Observation only") }
        if disconnected { state = "Disconnected" }
        else if stale { state = WorkspaceDisplayState.stale.label }
        else if snapshot?.error != nil { state = WorkspaceDisplayState.failed.label }
        else if let snapshot, snapshot.exited { state = "Exited (\(snapshot.exit_code.map(String.init) ?? "closed"))" }
        else { state = snapshot == nil ? "Starting" : "Running" }
    }

    func matches(_ search: AgentRowSearch) -> Bool {
        // Workspace notes are a single bracketed component with reserved
        // delimiters. A note like [Pane 1] cannot match the bare Pane 1.
        let target = workspaceLabel == nil ? "Terminal \(sessionID)" : terminalLabel
        let tab = paneLabel.map { "\(workspaceLabel ?? "") [\($0)]" } ?? ""
        return search.matches(target: target, other: terminalLabel, tab, agentSession, report ?? "", inputHint?.rawValue ?? "", state, attention?.rawValue ?? "")
    }
    var terminalLabel: String {
        let label = workspaceLabel == nil ? taskLabel ?? title : title
        return (paneLabel.map { "[\($0)] · " } ?? "") + (label.isEmpty ? "" : label + " · ") + "Terminal \(sessionID)"
    }
}

/// Lists open panes with who controls them and what their programs report.
/// Only the separate Local Workspaces action queries the daemon. Showing
/// Overview never attaches a workspace, approves a request or sends input.
@MainActor final class AgentOverviewController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate, NSSearchFieldDelegate {
    struct Entry {
        weak var window: TerminalWindow?
        weak var terminal: TerminalView?
        weak var sshReview: SSHWorkspaceReview?
        let row: AgentOverviewRow
        /// A failed refresh cannot establish who owns input, but reclaiming
        /// through the live local review channel must remain possible.
        @MainActor var canReclaimInput: Bool {
            row.agentControlled || (terminal?.workspaceDisplayState == .stale &&
                                     terminal?.session.workspaceApproval?.connected == true)
        }
    }
    private let source: () -> [TerminalWindow]
    private let requestsEnabled: () -> Bool
    private let pending: (UInt64) -> AgentRequests.PendingSummary?
    private let agentSession: (UInt64) -> String?
    private let trustedExecution: (UInt64) -> String?
    private let resume: (TerminalView) throws -> Void
    private let canResume: (TerminalView) -> Bool
    private let review: (AgentTask) -> Void
    private let history: () -> Void
    private let localWorkspaces: (@MainActor (NSWindow) async throws -> Void)?
    private var workspaceTask: Task<Void, Never>?
    private var workspaceNotice: String?
    private let onShow: (TerminalWindow, TerminalView) -> Void
    private(set) var entries: [Entry] = []
    let table: NSTableView = AgentOverviewTable()
    let showButton = NSButton(title: "Show Terminal", target: nil, action: nil)
    let reclaimButton = NSButton(title: "Reclaim Control", target: nil, action: nil)
    let resumeButton = NSButton(title: "Resume Conversation", target: nil, action: nil)
    private let reviewButton = NSButton(title: "Review Task", target: nil, action: nil)
    private let filter = NSPopUpButton()
    private weak var pendingWindow: TerminalWindow?
    let search = NSSearchField()
    private let unreadOnly = NSButton(checkboxWithTitle: "Unread Only", target: nil, action: nil)
    private let nextButton = NSButton(title: "Next Needing Attention", target: nil, action: nil)
    let historyButton = NSButton(title: "Request History…", target: nil, action: nil)
    let openPaneCount = NSTextField(labelWithString: "")
    let localWorkspacesButton = NSButton(title: "Local Workspaces…", target: nil, action: nil)
    private enum Filter: String, CaseIterable {
        case all = "All Panes", needsInput = "Needs Input", failed = "Failed", completed = "Completed"
        case pending = "Workspace Pending"
        func includes(_ row: AgentOverviewRow) -> Bool {
            switch self {
            case .all: return true
            case .needsInput: return row.attention == .approval || row.attention == .waiting
            case .failed: return row.attention == .failed
            case .completed: return row.attention == .completed
            case .pending: return row.attention == .approval
            }
        }
    }
    private var lastAttentionPane: UInt64?
    private var timer: Timer?
    var refreshTimerActive: Bool { timer?.isValid == true }
    private static let columns: [(id: String, title: String, width: CGFloat)] = [
        ("terminal", "Terminal", 187), ("attention", "Attention", 160), ("approvals", "Approvals (host)", 174),
        ("report", "Last agent report (unverified)", 263), ("input", "Reply or interrupt", 125),
        ("control", "Control (host)", 118), ("session", "Agent session (reported)", 172), ("state", "Shell state", 100),
        ("program", "Program reports (unverified)", 200), ("directory", "Shell directory (unverified)", 180), ("execution", "Execution entry", 180)
    ]

    init(source: @escaping () -> [TerminalWindow], requestsEnabled: @escaping () -> Bool = { false },
         pending: @escaping (UInt64) -> AgentRequests.PendingSummary? = { _ in nil },
         agentSession: @escaping (UInt64) -> String? = { _ in nil }, trustedExecution: @escaping (UInt64) -> String? = { _ in nil },
         canResume: @escaping (TerminalView) -> Bool = { _ in false },
         resume: @escaping (TerminalView) throws -> Void = { _ in },
         review: @escaping (AgentTask) -> Void = { _ in },
         history: @escaping () -> Void = {},
         localWorkspaces: (@MainActor (NSWindow) async throws -> Void)? = nil,
         onShow: @escaping (TerminalWindow, TerminalView) -> Void) {
        self.source = source; self.requestsEnabled = requestsEnabled; self.pending = pending
        self.agentSession = agentSession
        self.trustedExecution = trustedExecution; self.resume = resume; self.onShow = onShow
        self.canResume = canResume
        self.review = review
        self.history = history
        self.localWorkspaces = localWorkspaces
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1360, height: 340), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Agent Overview"; window.minSize = NSSize(width: 520, height: 200); window.center()
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        for column in Self.columns {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.id))
            item.title = column.title; item.width = column.width
            table.addTableColumn(item)
        }
        table.dataSource = self; table.delegate = self; table.usesAlternatingRowBackgroundColors = true
        table.target = self; table.doubleAction = #selector(showSelected(_:))
        table.setAccessibilityLabel("Terminal panes and their controllers")
        table.setAccessibilityHelp("Select a terminal with the arrow keys. Show Terminal focuses it and its approval request, if one is waiting. Reclaim Control returns input to you without stopping its running process.")
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true
        let note = NSTextField(wrappingLabelWithString: "Report age shows when AkiTTY received activity. Input does not confirm a response. Trusted clients apply only to ordinary panes.")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        showButton.target = self; showButton.action = #selector(showSelected(_:))
        reclaimButton.target = self; reclaimButton.action = #selector(reclaimSelected(_:))
        reclaimButton.setAccessibilityHelp("Revokes the selected agent's input control and unused command approval. Does not stop the running process.")
        resumeButton.target = self; resumeButton.action = #selector(resumeSelected(_:))
        resumeButton.setAccessibilityHelp("Starts the selected pane's restored agent conversation by its ID at the pane's idle shell prompt.")
        reviewButton.target = self; reviewButton.action = #selector(reviewSelected(_:))
        filter.addItems(withTitles: Filter.allCases.filter { $0 != .pending }.map(\.rawValue))
        filter.setAccessibilityLabel("Attention filter")
        filter.target = self; filter.action = #selector(filterChanged(_:))
        search.delegate = self
        search.placeholderString = "Find workspace, pane or agent"
        search.setSpokenName("Find workspace, pane label, terminal, reported agent or state")
        search.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        unreadOnly.target = self; unreadOnly.action = #selector(filterChanged(_:))
        nextButton.target = self; nextButton.action = #selector(showNextNeedingAttention(_:))
        nextButton.setAccessibilityHelp("Cycle through the visible results. Use the global shortcut to visit all panes.")
        historyButton.target = self; historyButton.action = #selector(showHistory(_:))
        historyButton.setAccessibilityHelp("Inspect pending requests, decisions, input receipts and any saved summaries.")
        localWorkspacesButton.target = self
        localWorkspacesButton.action = #selector(listLocalWorkspaces)
        localWorkspacesButton.setAccessibilityIdentifier("overview-local-workspaces")
        openPaneCount.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        openPaneCount.textColor = .secondaryLabelColor
        openPaneCount.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let workspaces = NSStackView(views: [openPaneCount, localWorkspacesButton])
        workspaces.orientation = .horizontal; workspaces.spacing = 8
        workspaces.isHidden = localWorkspaces == nil
        updateWorkspaceButton()
        let filters = NSStackView(views: [filter, unreadOnly, search, nextButton, historyButton]); filters.orientation = .horizontal; filters.spacing = 8
        window.minSize.width = max(window.minSize.width, filters.fittingSize.width + 24)
        let buttons = NSStackView(views: [note, showButton, reclaimButton, resumeButton, reviewButton]); buttons.orientation = .horizontal; buttons.spacing = 8
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let content = NSView()
        let header = NSStackView(views: [filters, workspaces])
        header.orientation = .vertical; header.alignment = .width; header.spacing = 6
        if localWorkspaces != nil { window.minSize.height += workspaces.fittingSize.height + header.spacing }
        for view in [header, scroll, buttons] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8), scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -8),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12), buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10)
        ])
        window.contentView = content
        window.initialFirstResponder = table
        table.nextKeyView = showButton; showButton.nextKeyView = reclaimButton; reclaimButton.nextKeyView = resumeButton; resumeButton.nextKeyView = reviewButton
        reviewButton.nextKeyView = filter; filter.nextKeyView = unreadOnly; unreadOnly.nextKeyView = search; search.nextKeyView = nextButton
        nextButton.nextKeyView = historyButton
        historyButton.nextKeyView = localWorkspaces == nil ? table : localWorkspacesButton
        localWorkspacesButton.nextKeyView = table
        refresh()
    }
    required init?(coder: NSCoder) { nil }

    override func showWindow(_ sender: Any?) {
        if window?.isVisible != true { workspaceNotice = nil }
        super.showWindow(sender)
        refresh()
        window?.makeFirstResponder(table)
        // Cached snapshots are read once a second; each pane's own poll keeps them current.
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    guard self.window?.isVisible == true else { return }
                    self.pollPanes(); self.refresh()
                }
            }
        }
    }
    override func close() { cancelWorkspaceLookup(); timer?.invalidate(); timer = nil; super.close() }
    func windowWillClose(_ notification: Notification) {
        cancelWorkspaceLookup()
        timer?.invalidate(); timer = nil
        if filter.titleOfSelectedItem == Filter.pending.rawValue { filter.selectItem(at: 0); clearPendingWindow() }
    }

    private func cancelWorkspaceLookup() {
        guard let workspaceTask, !workspaceTask.isCancelled else { return }
        workspaceTask.cancel()
        updateWorkspaceButton()
    }

    private func updateWorkspaceButton() {
        let busy = workspaceTask != nil
        let cancelling = workspaceTask?.isCancelled == true
        localWorkspacesButton.isEnabled = !cancelling
        localWorkspacesButton.title = cancelling ? "Cancelling…" : busy ? "Cancel" : "Local Workspaces…"
        localWorkspacesButton.keyEquivalent = busy && !cancelling && search.currentEditor() == nil ? "\u{1b}" : ""
        localWorkspacesButton.keyEquivalentModifierMask = []
        localWorkspacesButton.setAccessibilityHelp(busy ? "Cancel the local workspace lookup or attachment." :
            "Choose an existing workspace on this Mac. For SSH, use Attach Workspace in the Shell menu.")
    }

    @objc private func listLocalWorkspaces() {
        if workspaceTask != nil { cancelWorkspaceLookup(); return }
        guard let localWorkspaces, let window, window.isVisible, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        workspaceNotice = nil
        workspaceTask = Task { [weak self] in
            defer {
                self?.workspaceTask = nil
                self?.updateWorkspaceButton()
            }
            do {
                try Task.checkCancellation()
                try await localWorkspaces(window)
            } catch is CancellationError {
                if !Task.isCancelled, window.isKeyWindow, self?.search.currentEditor() == nil,
                   let button = self?.localWorkspacesButton { window.makeFirstResponder(button) }
            } catch {
                guard !Task.isCancelled, window.isVisible else { return }
                if window.attachedSheet != nil || NSApp.modalWindow != nil {
                    self?.workspaceNotice = "Finish the other dialog, then choose Local Workspaces again."
                } else {
                    let alert = NSAlert(error: error)
                    alert.window.identifier = NSUserInterfaceItemIdentifier("overview-local-workspaces-error")
                    alert.beginSheetModal(for: window, completionHandler: nil)
                }
            }
            self?.refresh()
        }
        updateWorkspaceButton()
    }

    func filterPending(in owner: TerminalWindow) {
        guard let target = owner.workspace else { return }
        pendingWindow = owner
        if filter.item(withTitle: Filter.pending.rawValue) == nil { filter.addItem(withTitle: Filter.pending.rawValue) }
        filter.selectItem(withTitle: Filter.pending.rawValue)
        unreadOnly.state = .off; search.stringValue = ""
        window?.title = "Agent Overview — \(target.title)"
        refresh()
    }
    private func clearPendingWindow() {
        guard filter.item(withTitle: Filter.pending.rawValue) != nil else { return }
        pendingWindow = nil
        filter.removeItem(withTitle: Filter.pending.rawValue)
        window?.title = "Agent Overview"
    }

    /// Asks each pane for a snapshot since its last revision, so hidden windows do not show stale control state.
    private func pollPanes() { source().flatMap(\.panes).forEach { $0.terminal.poll() } }

    private func allEntries() -> [Entry] {
        source().flatMap { window in
            window.panes.map { pane in
                let terminal = pane.terminal, id = terminal.session.id
                let row = AgentOverviewRow(sessionID: id, snapshot: terminal.snapshot, requestsEnabled: requestsEnabled() && terminal.session.acceptsLocalAgentRequests,
                                           pending: pending(id), agentSession: agentSession(id), trustedExecution: trustedExecution(id),
                                           attention: terminal.agentAttention, taskLabel: terminal.agentTask?.label,
                                           workspace: terminal.session.workspace, workspacePane: terminal.session.workspacePane?.id,
                                           paneLabel: window.app?.workspacePaneLabels.label(for: terminal.session), disconnected: terminal.session.workspaceDisconnected,
                                           stale: terminal.workspaceDisplayState == .stale,
                                           sshReview: terminal.sshReview.map { $0.connected ? .active : .connecting },
                                           receipt: terminal.lastAgentReport, inputHint: terminal.agentInputHint)
                return Entry(window: window, terminal: terminal, sshReview: terminal.sshReview, row: row)
            }
        }
    }
    /// Coalesce bursts without polling a PTY or waking a hidden Overview.
    private var refreshScheduled = false
    func scheduleRefresh() {
        guard window?.isVisible == true, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            if self.window?.isVisible == true { self.refresh() }
        }
    }

    func refresh() {
        let selected = selectedEntry?.row.sessionID
        let all = allEntries()
        let scope = Filter(rawValue: filter.titleOfSelectedItem ?? "") ?? .all
        let query = AgentRowSearch(search)
        let next = all.filter { entry in
            (scope != .pending || pendingWindow != nil && entry.window === pendingWindow) && scope.includes(entry.row)
                && (unreadOnly.state != .on || entry.row.unread) && entry.row.matches(query)
        }
        let count = workspaceNotice ?? "Showing \(next.count) of \(all.count) open \(all.count == 1 ? "pane" : "panes"). Detached workspaces are separate."
        if openPaneCount.stringValue != count { openPaneCount.stringValue = count }
        nextButton.isEnabled = next.contains { Self.attentionPriority($0.row) != nil }
        if next.map(\.row.sessionID) != entries.map(\.row.sessionID) {
            entries = next
            table.reloadData()
            table.deselectAll(nil)
            if let selected, let index = entries.firstIndex(where: { $0.row.sessionID == selected }) {
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            } else if selected != nil, window?.isKeyWindow == true, search.currentEditor() == nil,
                      window?.firstResponder !== localWorkspacesButton {
                window?.makeFirstResponder(table)
                NSAccessibility.post(element: table, notification: .focusedUIElementChanged)
            }
        } else {
            entries = next
            // Keep row/cell accessibility objects alive during progress and control updates.
            for row in entries.indices {
                for (column, definition) in Self.columns.enumerated() {
                    if let field = table.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTextField {
                        configure(field, column: definition.id, row: entries[row].row)
                    }
                }
            }
        }
        updateButtons()
    }

    private var selectedEntry: Entry? { table.selectedRow >= 0 && table.selectedRow < entries.count ? entries[table.selectedRow] : nil }
    private func updateButtons() {
        let entry = selectedEntry
        let terminal = entry?.terminal.flatMap { $0.isShutdown ? nil : $0 }
        showButton.isEnabled = terminal != nil && entry?.window != nil
        let ssh = entry?.sshReview != nil && terminal?.sshReview === entry?.sshReview
        reclaimButton.title = ssh ? "Stop SSH Review" : "Reclaim Control"
        reclaimButton.setAccessibilityHelp(ssh ? "Cancel the pending SSH review and stop receiving requests in this pane."
            : "Revokes the selected agent's input control and unused command approval. Does not stop the running process.")
        reclaimButton.isEnabled = terminal != nil && (entry?.canReclaimInput == true || ssh)
        resumeButton.isEnabled = terminal.map(canResume) == true
        reviewButton.isEnabled = terminal?.agentTask != nil
    }
    private static func attentionPriority(_ row: AgentOverviewRow) -> Int? {
        switch row.attention {
        case .approval: return 0
        case .waiting: return 1
        case .failed where row.unread: return 2
        case .completed where row.unread: return 3
        default: return nil
        }
    }
    @objc private func filterChanged(_ sender: Any?) {
        if filter.titleOfSelectedItem != Filter.pending.rawValue { clearPendingWindow() }
        refresh()
    }
    func controlTextDidBeginEditing(_ notification: Notification) { localWorkspacesButton.keyEquivalent = "" }
    func controlTextDidEndEditing(_ notification: Notification) { updateWorkspaceButton() }
    func controlTextDidChange(_ notification: Notification) { refresh() }
    @objc private func showHistory(_ sender: Any?) { history() }

    @objc @discardableResult func showNextNeedingAttention(_ sender: Any?) -> Bool {
        refresh()
        return showNext(in: entries)
    }
    /// The app shortcut must still reach requests outside a previous overview search.
    func showNextAcrossAllPanes() -> Bool { showNext(in: allEntries()) }

    private func showNext(in panes: [Entry]) -> Bool {
        let candidates = panes.compactMap { entry in
            Self.attentionPriority(entry.row).map { (entry, entry.row.hasOpenSheet ? -1 : $0) }
        }.sorted {
            let (left, right) = ($0.0.row, $1.0.row)
            return ($0.1, -(left.approvalWait ?? 0), left.sessionID) < ($1.1, -(right.approvalWait ?? 0), right.sessionID)
        }
        guard !candidates.isEmpty else { return false }
        let next = candidates.firstIndex { $0.0.row.sessionID == lastAttentionPane }.map { $0 + 1 } ?? 0
        let entry = candidates[next % candidates.count].0
        lastAttentionPane = entry.row.sessionID
        if entries.contains(where: { $0.row.sessionID == entry.row.sessionID }) { select(sessionID: entry.row.sessionID) }
        else { table.deselectAll(nil) }
        show(entry)
        return true
    }
    @objc private func reviewSelected(_ sender: Any?) {
        if let task = selectedEntry?.terminal?.agentTask?.task { review(task) }
    }
    func select(sessionID: UInt64) {
        guard let index = entries.firstIndex(where: { $0.row.sessionID == sessionID }) else { return }
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        updateButtons()
    }
    @objc func showSelected(_ sender: Any?) {
        if let entry = selectedEntry { show(entry) }
    }
    private func show(_ entry: Entry) {
        guard let window = entry.window, let terminal = entry.terminal, !terminal.isShutdown else { return }
        terminal.agentAttention.acknowledge()
        onShow(window, terminal)
        refresh()
    }
    /// The same human gesture as Agent → Reclaim Terminal Control. It revokes the lease and any grant; the process keeps running.
    /// Resumes the selected pane's restored conversation; the pane is shown so the human sees what starts.
    @objc func resumeSelected(_ sender: Any?) {
        guard let entry = selectedEntry, let window = entry.window, let terminal = entry.terminal, canResume(terminal) else { return }
        do { try resume(terminal); onShow(window, terminal) }
        catch { if let host = self.window { NSAlert(error: error).beginSheetModal(for: host) } }
        refresh()
    }
    @objc func reclaimSelected(_ sender: Any?) {
        guard let entry = selectedEntry, let terminal = entry.terminal,
              !terminal.isShutdown, entry.canReclaimInput || (entry.sshReview != nil && terminal.sshReview === entry.sshReview) else { return }
        terminal.reclaimAgentControl(sender)
        refresh()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
        let field = NSTextField(labelWithString: "")
        configure(field, column: id, row: entries[row].row)
        return field
    }
    private func configure(_ field: NSTextField, column id: String, row item: AgentOverviewRow) {
        let text: String
        switch id {
        case "terminal": text = item.terminalLabel
        case "attention": text = item.attention.map { "\(item.unread ? "Unread · " : "")\($0.rawValue)" } ?? "—"
        case "report": text = item.report.map { "\($0) · \(item.reportAge ?? "—")" } ?? "—"
        case "input": text = item.inputHint?.rawValue ?? "—"
        case "control": text = item.controller
        case "program": text = item.programStatus ?? "—"
        case "directory": text = item.shellDirectory ?? "—"
        case "execution": text = item.executionEntry
        case "approvals": text = item.approvals
        case "session": text = item.agentSession
        default: text = item.state
        }
        let previous = field.stringValue
        if previous != text { field.stringValue = text; field.toolTip = text }
        let label = Self.columns.first { $0.id == id }?.title ?? id
        field.setSpokenName(label + ": " + text)
        field.lineBreakMode = .byTruncatingTail
        field.font = id == "control" && item.agentControlled ? .boldSystemFont(ofSize: NSFont.systemFontSize) : .systemFont(ofSize: NSFont.systemFontSize)
        if id == "program" || id == "directory" { field.textColor = .secondaryLabelColor }
        // Keep elapsed seconds and progress readable without announcing every tick.
        let changedCount = previous.prefix(while: \.isNumber) != text.prefix(while: \.isNumber)
        let sheetChanged = previous.contains(" · sheet ") != item.hasOpenSheet
        let ageOnly = id == "report" && item.report.map { previous.hasPrefix($0 + " · ") } == true
        if previous != text && !ageOnly && id != "program" && (id != "approvals" || changedCount || sheetChanged) {
            NSAccessibility.post(element: field, notification: .valueChanged)
        }
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }
}

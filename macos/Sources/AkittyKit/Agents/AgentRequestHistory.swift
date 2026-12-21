import AppKit

/// A projection of host state only. Never retain a terminal, command, error text or authorization here.
struct AgentRequestHistoryRow: Equatable {
    struct Key: Equatable {
        let id: String
        let generation: UUID
    }
    enum Phase: String {
        case queued = "Queued", cancelling = "Cancelling", review = "Awaiting approval", finishing = "Finalizing"
        case dispatched = "Input queued", allowed = "Permission allowed", denied = "Denied"
        case expired = "Expired", cancelled = "Cancelled", failed = "Failed"
        case unknown = "Outcome unknown", receipt = "Input queued (receipt)"
        case answerSent = "Answer sent (receipt)", withdrawn = "Cancelled (receipt)"
    }
    let key: Key
    let target, kind, decision: String
    let reportedAgent: String?
    let phase: Phase
    let received: Date
    let enqueued: TimeInterval
    let remaining: Int?
    let canShow, canCheck, canCancel: Bool
    let archived: Bool
    let detail: String
    var pending: Bool { phase == .queued || phase == .cancelling || phase == .review || phase == .finishing }
    var needsCheck: Bool { phase == .unknown }
    var initiallyUnknown: Bool { needsCheck || phase == .receipt || phase == .answerSent || phase == .withdrawn }

    private static func describe(method: String?, answer: String?) -> String {
        let action: String
        switch answer {
        case "allowed": action = " · Allow"
        case "denied": action = " · Deny"
        default: action = ""
        }
        switch method {
        case "human": return "Human" + action
        case "saved_rule": return "Saved rule" + action
        case "trusted": return "Trusted client"
        default: return "—"
        }
    }

    init(_ saved: RequestSummary) {
        key = Key(id: saved.id, generation: saved.generation)
        reportedAgent = nil
        received = Date(timeIntervalSince1970: Double(saved.receivedMS) / 1000)
        archived = true; canShow = false; canCheck = false; canCancel = false; remaining = nil; enqueued = 0
        switch saved.target {
        case .terminal: target = "Saved · Terminal"
        case .workspace: target = "Saved · Local workspace"
        case .ssh: target = "Saved · SSH workspace"
        }
        kind = saved.target == .ssh ? "SSH permission" : saved.permission ? "Permission" : "Command"
        decision = Self.describe(method: saved.method?.rawValue, answer: saved.answer?.rawValue)
        switch saved.outcome {
        case .dispatched: phase = .dispatched
        case .allowed: phase = .allowed
        case .denied: phase = .denied
        case .expired: phase = .expired
        case .cancelled: phase = .cancelled
        case .failed: phase = .failed
        case .unknown: phase = .unknown
        case .receipt: phase = .receipt
        case .answerSent: phase = .answerSent
        case .withdrawn: phase = .withdrawn
        }
        detail = phase == .unknown ? "Saved summary only. The outcome is unknown. Do not retry."
            : "Saved summary only. No approval or receipt is available. Execution is unverified."
    }

    init(_ record: AgentRequests.RequestRecord, now: TimeInterval, canShow: Bool, canCheck: Bool, canCancel: Bool = false) {
        key = record.historyKey
        reportedAgent = record.reportedAgent
        received = record.received
        enqueued = record.enqueued
        archived = false
        target = (record.workspaceName.map { "Workspace · \($0) · " } ?? "") + "Terminal \(record.paneSession)"
        kind = record.sshReference != nil ? "SSH permission" : record.decision ? "Permission" : "Command"
        decision = Self.describe(method: record.approval, answer: record.approvalDecision)
        let timeLeft = record.reviewDeadline.remaining(at: now)
        switch record.state {
        case "queued", "awaiting_approval":
            if record.approval != nil { phase = .finishing }
            else if record.localQueue == .cancelling { phase = .cancelling }
            else if timeLeft <= 0 { phase = .expired }
            else { phase = record.state == "queued" ? .queued : .review }
        case "dispatched": phase = .dispatched
        case "allowed": phase = .allowed
        case "denied": phase = .denied
        case "expired": phase = .expired
        case "cancelled": phase = .cancelled
        case "failed": phase = .failed
        case "outcome_unknown" where record.sshReceipt != nil:
            phase = record.sshReceipt == "cancelled" ? .withdrawn : .answerSent
        default: phase = record.observedWorkspaceReceipt ? .receipt : .unknown
        }
        remaining = phase == .review || phase == .queued ? Int(ceil(timeLeft)) : nil
        self.canShow = phase == .review && canShow
        self.canCheck = phase == .unknown && canCheck
        self.canCancel = phase == .queued && canCancel
        switch phase {
        case .unknown where record.sshReference != nil:
            detail = canCheck ? "Check whether the SSH helper sent the answer. Do not retry."
                : "Reconnect and enable SSH review in the original pane to check the answer. Do not retry."
        case .answerSent: detail = "A later receipt confirms the SSH helper sent the answer to the hook. Execution is unverified."
        case .withdrawn: detail = "The SSH helper cancelled the request. The agent handles its own prompt."
        case .cancelled where record.sshReference != nil:
            detail = "No answer was delivered to the SSH hook. The decision column shows any choice you made before cancellation."
        case .allowed where record.sshReference != nil, .denied where record.sshReference != nil:
            detail = "The SSH helper sent your answer to the hook. Execution is unverified."
        case .unknown where record.workspaceInstance != nil:
            detail = canCheck ? "Check whether the workspace queued input. Do not retry."
                : "Reconnect the original workspace with reviews and Local Agent Requests enabled. Do not retry."
        case .unknown: detail = "Inspect the terminal before taking any further action. Do not retry."
        case .receipt: detail = "Original outcome unknown. A later receipt confirms queued input only. Completion is unverified."
        case .dispatched: detail = "The terminal accepted input. Check the terminal for completion and reclaim input when ready."
        case .failed where record.errorCode == "shell_not_ready": detail = "The target shell was not at an idle, integrated prompt."
        case .cancelled where record.errorCode == "trust_revoked": detail = "The trusted client was revoked."
        case .cancelled where record.decision && record.workspaceScope != nil:
            detail = "No permission answer was sent. Check the agent’s own prompt."
        case .review: detail = "Show Approval brings the existing sheet forward. Only that sheet can answer this request."
        case .queued where self.canCancel && record.decision:
            detail = "Cancelling leaves the permission prompt with the agent. Open the approval sheet to deny it."
        case .queued where self.canCancel:
            detail = "Cancel this request before review or show its terminal in Agent Overview to review it."
        case .queued: detail = "Time left includes waiting in the queue. A request can expire before its sheet opens."
        case .cancelling: detail = "Waiting for the queue to confirm cancellation."
        case .finishing: detail = "A decision was made. The final request status is pending."
        default: detail = record.decision ? "The agent handles execution. A permission request never sends terminal input."
            : "The history covers requests admitted during this app launch."
        }
    }

    static func ordered(_ a: Self, _ b: Self) -> Bool {
        if a.pending != b.pending { return a.pending }
        if a.enqueued == b.enqueued { return a.key.id < b.key.id }
        return a.pending ? a.enqueued < b.enqueued : a.enqueued > b.enqueued
    }
}

/// This window can reveal a live sheet and check a receipt. It cannot authorize or retry a command.
@MainActor final class AgentRequestHistoryController: NSWindowController, NSWindowDelegate, NSTableViewDataSource,
                                                      NSTableViewDelegate, NSSearchFieldDelegate {
    typealias Row = AgentRequestHistoryRow
    enum Filter: String, CaseIterable {
        case all = "All Requests", pending = "Pending", unknown = "Initially Unknown", archived = "Earlier Summaries"
        case dispatched = "Input Queued", allowed = "Permission Allowed", denied = "Denied"
        case cancelled = "Cancelled", expired = "Expired", failed = "Failed", sent = "Answer Sent (receipt)"

        func includes(_ row: Row) -> Bool {
            switch self {
            case .all: return true
            case .pending: return row.pending
            case .unknown: return row.initiallyUnknown
            case .archived: return row.archived
            case .dispatched: return row.phase == .dispatched || row.phase == .receipt
            case .allowed: return row.phase == .allowed
            case .denied: return row.phase == .denied
            case .cancelled: return row.phase == .cancelled || row.phase == .withdrawn
            case .expired: return row.phase == .expired
            case .failed: return row.phase == .failed
            case .sent: return row.phase == .answerSent
            }
        }
    }
    enum TimeRange: String, CaseIterable {
        case all = "Any Time", hour = "Last Hour", day = "Last 24 Hours", week = "Last 7 Days"
        var seconds: TimeInterval? {
            switch self {
            case .all: return nil
            case .hour: return 3600
            case .day: return 24 * 3600
            case .week: return 7 * 24 * 3600
            }
        }
    }
    private static let columns: [(id: String, title: String, width: CGFloat)] = [
        ("phase", "Status", 165), ("remaining", "Time left", 78), ("target", "Original target", 185),
        ("agent", "Reported agent", 120), ("kind", "Request", 105), ("decision", "Decision", 138),
        ("time", "Received", 155), ("id", "Request ID", 180)
    ]
    private let service: AgentRequests
    private let now: () -> Date
    private var timer: Timer?
    private var checking: Row.Key?
    private var unconfirmed: Row.Key?
    private var restoringSelection = false
    private(set) var rows: [Row] = []
    let table = NSTableView()
    let filter = NSPopUpButton()
    let agent = NSPopUpButton()
    let timeRange = NSPopUpButton()
    let search = NSSearchField()
    let showButton = NSButton(title: "Show Approval", target: nil, action: nil)
    let checkButton = NSButton(title: "Check Receipt", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel Request", target: nil, action: nil)
    let saveButton = NSButton(title: "Save Summaries…", target: nil, action: nil)
    let reloadButton = NSButton(title: "Reload", target: nil, action: nil)
    let retention = NSTextField(labelWithString: "")
    private let summary = NSTextField(labelWithString: "")
    private let identifier = NSTextField(labelWithString: "")
    let detail = NSTextField(wrappingLabelWithString: "")
    var refreshTimerActive: Bool { timer?.isValid == true }
    var selected: Row? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }

    init(service: AgentRequests, now: @escaping () -> Date = Date.init) {
        self.service = service
        self.now = now
        service.archive.start()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 440),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Agent Request History"; window.minSize = NSSize(width: 680, height: 340)
        window.isReleasedWhenClosed = false; window.center()
        super.init(window: window)
        window.delegate = self
        filter.addItems(withTitles: Filter.allCases.map(\.rawValue))
        filter.setAccessibilityLabel("Request status filter")
        agent.addItems(withTitles: ["Any Agent"] + AgentRequests.agentNames.values.sorted())
        agent.setAccessibilityLabel("Reported agent filter")
        agent.toolTip = "Only permission requests from this launch have a reported agent. Reports are unverified."
        timeRange.addItems(withTitles: TimeRange.allCases.map(\.rawValue))
        timeRange.setAccessibilityLabel("Time received filter")
        for menu in [filter, agent, timeRange] {
            menu.target = self; menu.action = #selector(filterChanged(_:))
        }
        search.placeholderString = "Find request ID or target"
        search.setSpokenName("Find request ID or original target")
        search.delegate = self
        summary.textColor = .secondaryLabelColor
        let header = NSStackView(views: [filter, agent, timeRange, search])
        header.orientation = .horizontal; header.spacing = 8
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for column in Self.columns {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.id))
            item.title = column.title; item.width = column.width
            table.addTableColumn(item)
        }
        table.dataSource = self; table.delegate = self; table.usesAlternatingRowBackgroundColors = true
        table.setAccessibilityLabel("Command requests and permission decisions")
        table.setAccessibilityHelp("Pending requests appear first. Select a request to see its ID and available actions.")
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        identifier.isSelectable = true; identifier.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        identifier.lineBreakMode = .byTruncatingMiddle
        identifier.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        identifier.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let selection = NSStackView(views: [identifier, summary])
        selection.orientation = .horizontal; selection.spacing = 10
        detail.textColor = .secondaryLabelColor; detail.font = .systemFont(ofSize: 12)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        showButton.target = self; showButton.action = #selector(showSelected(_:))
        showButton.setAccessibilityHelp("Go to this request's existing approval sheet without answering.")
        checkButton.target = self; checkButton.action = #selector(checkSelected(_:))
        checkButton.setAccessibilityHelp("Ask the original workspace whether it queued input or sent a permission answer. No command is sent.")
        cancelButton.target = self; cancelButton.action = #selector(cancelSelected(_:))
        cancelButton.setAccessibilityHelp("Cancel only the selected local workspace request before review.")
        let footer = NSStackView(views: [detail, checkButton, cancelButton, showButton])
        footer.orientation = .horizontal; footer.spacing = 10
        saveButton.target = self; saveButton.action = #selector(changeSaving(_:))
        reloadButton.target = self; reloadButton.action = #selector(reloadSummaries(_:))
        reloadButton.setAccessibilityHelp("Reload the last saved summaries and resume saving if the file is available.")
        retention.lineBreakMode = .byTruncatingTail
        retention.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let storage = NSStackView(views: [retention, reloadButton, saveButton])
        storage.orientation = .horizontal; storage.spacing = 10
        let content = NSView()
        for view in [header, scroll, selection, footer, storage] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            let inset: CGFloat = view === scroll ? 0 : 14
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset).isActive = true
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset).isActive = true
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            selection.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 10),
            footer.topAnchor.constraint(equalTo: selection.bottomAnchor, constant: 5),
            footer.heightAnchor.constraint(greaterThanOrEqualToConstant: 34),
            storage.topAnchor.constraint(equalTo: footer.bottomAnchor, constant: 8),
            storage.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10)
        ])
        window.contentView = content; window.initialFirstResponder = table
        filter.nextKeyView = agent; agent.nextKeyView = timeRange; timeRange.nextKeyView = search
        search.nextKeyView = table; table.nextKeyView = identifier
        identifier.nextKeyView = checkButton; checkButton.nextKeyView = cancelButton
        cancelButton.nextKeyView = showButton
        showButton.nextKeyView = reloadButton; reloadButton.nextKeyView = saveButton; saveButton.nextKeyView = filter
        refresh()
    }
    required init?(coder: NSCoder) { nil }
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        refresh()
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated { if self.window?.isVisible == true { self.refresh() } }
            }
        }
    }
    override func close() { timer?.invalidate(); timer = nil; super.close() }
    func windowWillClose(_ notification: Notification) { timer?.invalidate(); timer = nil }
    @objc private func filterChanged(_ sender: Any?) { refresh() }
    func controlTextDidChange(_ notification: Notification) { refresh() }

    @objc func changeSaving(_ sender: Any?) {
        guard let window, window.attachedSheet == nil else { return }
        let status = service.archive.status
        let enabling = status == .off
        switch status {
        case .on, .off, .failed: break
        default: return
        }
        let alert = NSAlert()
        alert.messageText = enabling ? "Save request summaries on this Mac?" : "Stop saving and delete all saved summaries?"
        alert.informativeText = enabling
            ? "Keep up to \(RequestArchive.limit) completed requests for \(RequestArchive.retentionDays) days from receipt. Saving starts now. The private file includes request IDs, times, target types, decisions and outcomes. Other apps choose some IDs. Commands, directories, hostnames and reusable approvals are excluded."
            : "This removes the summary file. The current launch’s history, event log and saved Bash approvals are separate and will stay in place."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: enabling ? "Save Summaries" : "Stop Saving and Delete")
        alert.beginSheetModal(for: window) { [weak self] response in
            // A write can fail while the delete sheet is open. Both on and failed accept deletion.
            guard let self, response == .alertSecondButtonReturn else { return }
            self.service.archive.setSaving(enabling)
            self.refresh()
        }
    }
    @objc func reloadSummaries(_ sender: Any?) { service.archive.start(retry: true); refresh() }
    private func updateStorage() {
        let status = service.archive.status
        var title = "Save Summaries…"
        var message: String
        var enabled = false
        var warning = false
        switch status {
        case .idle, .loading: message = "Checking for saved summaries…"
        case .enabling, .deleting: message = "Updating saved summaries…"
        case .off: message = "Saving is off. History is available for this launch only."; enabled = true
        case .on:
            message = "Saving on this Mac · \(service.archive.saved.count) of \(RequestArchive.limit) summaries · \(RequestArchive.retentionDays) days"
            title = "Stop Saving and Delete…"; enabled = true
        case .failed(let reason):
            message = "Saving paused. Some summaries may be missing. \(reason)"
            title = "Stop Saving and Delete…"; enabled = true; warning = true
        }
        if retention.stringValue != message {
            retention.stringValue = message; retention.toolTip = message
            retention.textColor = warning ? .systemRed : .secondaryLabelColor
        }
        if saveButton.title != title { saveButton.title = title }
        saveButton.isEnabled = enabled
        reloadButton.isHidden = !warning
    }

    func refresh() {
        updateStorage()
        let key = selected?.key
        let all = service.historyRows()
        let scope = Filter(rawValue: filter.titleOfSelectedItem ?? "") ?? .all
        let query = AgentRowSearch(search)
        let reported = agent.indexOfSelectedItem > 0 ? agent.titleOfSelectedItem : nil
        let range = TimeRange(rawValue: timeRange.titleOfSelectedItem ?? "") ?? .all
        let cutoff = range.seconds.map { now().addingTimeInterval(-$0) } ?? .distantPast
        let next = all.filter { row in
            scope.includes(row) && row.received.timeIntervalSince(cutoff) >= 0
                && (reported == nil || row.reportedAgent == reported)
                && query.matches(target: row.target, other: row.key.id)
        }
        let counts = "\(next.count) shown · \(all.count(where: \.pending)) pending · \(all.count(where: \.needsCheck)) unknown"
        if summary.stringValue != counts { summary.stringValue = counts }
        if rows.map(\.key) != next.map(\.key) {
            restoringSelection = true
            rows = next
            table.reloadData()
            if let key, let index = rows.firstIndex(where: { $0.key == key }) {
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            } else { table.deselectAll(nil) }
            restoringSelection = false
        } else {
            for row in rows.indices where rows[row] != next[row] {
                rows[row] = next[row]
                for (column, item) in table.tableColumns.enumerated() {
                    if let field = table.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTextField {
                        configure(field, column: item, row: rows[row], updating: true)
                    }
                }
            }
        }
        updateSelection()
    }
    private func updateSelection() {
        let row = selected
        showButton.isEnabled = row?.canShow == true
        checkButton.isEnabled = checking == nil && row?.canCheck == true
        cancelButton.isEnabled = row?.canCancel == true
        let id = row.map { "Request ID  \($0.key.id)" } ?? "This launch · Up to \(AgentRequests.finishedHistoryLimit) detailed results"
        if identifier.stringValue != id { identifier.stringValue = id }
        let message: String
        if let row {
            if checking == row.key { message = "Checking the workspace receipt…" }
            else if unconfirmed == row.key && row.canCheck { message = "No receipt confirmed. You can check again. Do not resend the command." }
            else { message = row.detail }
        } else {
            message = rows.isEmpty ? "No matching requests. Only admitted commands and permission requests appear here."
                : "Select a request to inspect it. Queued input does not confirm command completion."
        }
        if detail.stringValue != message { detail.stringValue = message }
    }
    func tableViewSelectionDidChange(_ notification: Notification) { if !restoringSelection { updateSelection() } }
    @objc func showSelected(_ sender: Any?) {
        guard let row = selected, row.canShow else { return }
        if !service.showApproval(for: row.key) { refresh() }
    }
    @objc func checkSelected(_ sender: Any?) {
        guard checking == nil, let row = selected, row.canCheck else { return }
        checking = row.key
        updateSelection()
        Task { [weak self, service] in
            let confirmed = await service.checkWorkspaceReceipt(for: row.key)
            guard let self else { return }
            self.checking = nil
            self.unconfirmed = confirmed ? nil : row.key
            self.refresh()
        }
    }
    @objc func cancelSelected(_ sender: Any?) {
        guard let row = selected, row.canCancel else { return }
        _ = service.cancelQueued(for: row.key)
        refresh()
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let column = tableColumn else { return nil }
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingTail
        configure(field, column: column, row: rows[row])
        return field
    }
    private func configure(_ field: NSTextField, column: NSTableColumn, row: Row, updating: Bool = false) {
        let text: String
        switch column.identifier.rawValue {
        case "phase": text = row.phase.rawValue
        case "remaining": text = row.remaining.map { "\($0) s" } ?? "—"
        case "target": text = row.target
        case "agent": text = row.reportedAgent ?? "—"
        case "kind": text = row.kind
        case "decision": text = row.decision
        case "time": text = row.received.formatted(date: .numeric, time: .standard)
        default: text = row.key.id
        }
        guard field.stringValue != text else { return }
        field.stringValue = text; field.toolTip = text
        field.setSpokenName(column.title + ": " + text)
        if updating && column.identifier.rawValue != "remaining" {
            NSAccessibility.post(element: field, notification: .valueChanged)
        }
    }
}

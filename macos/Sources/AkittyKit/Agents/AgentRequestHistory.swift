import AppKit

/// A projection of host state only. Never retain a terminal, command, error text or authorization here.
struct AgentRequestHistoryRow: Equatable {
    struct Key: Equatable {
        let id: String
        let generation: UUID
    }
    enum Phase: String {
        case queued = "Queued", review = "Awaiting approval", finishing = "Finalizing"
        case dispatched = "Input queued", allowed = "Permission allowed", denied = "Denied"
        case expired = "Expired", cancelled = "Cancelled", failed = "Failed"
        case unknown = "Outcome unknown", receipt = "Input queued (receipt)"
        case answerSent = "Answer sent (receipt)", withdrawn = "Cancelled (receipt)"
    }
    let key: Key
    let target, kind, decision: String
    let phase: Phase
    let received: Date
    let enqueued: TimeInterval
    let remaining: Int?
    let canShow, canCheck: Bool
    let detail: String
    var pending: Bool { phase == .queued || phase == .review || phase == .finishing }
    var needsCheck: Bool { phase == .unknown }
    var initiallyUnknown: Bool { needsCheck || phase == .receipt || phase == .answerSent || phase == .withdrawn }

    init(_ record: AgentRequests.RequestRecord, now: TimeInterval, canShow: Bool, canCheck: Bool) {
        key = record.historyKey
        received = record.received
        enqueued = record.enqueued
        target = (record.workspaceName.map { "Workspace · \($0) · " } ?? "") + "Terminal \(record.paneSession)"
        kind = record.sshReference != nil ? "SSH permission" : record.decision ? "Permission" : "Command"
        let action: String
        switch record.approvalDecision {
        case "allowed": action = " · Allow"
        case "denied": action = " · Deny"
        default: action = ""
        }
        switch record.approval {
        case "human": decision = "Human" + action
        case "saved_rule": decision = "Saved rule" + action
        case "trusted": decision = "Trusted client"
        default: decision = "—"
        }
        switch record.state {
        case "queued", "awaiting_approval":
            if record.approval != nil { phase = .finishing }
            else if now >= record.deadline { phase = .expired }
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
        remaining = phase == .review || phase == .queued ? Int(ceil(record.deadline - now)) : nil
        self.canShow = phase == .review && canShow
        self.canCheck = phase == .unknown && canCheck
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
        case .review: detail = "Show Approval brings the existing sheet forward. Only that sheet can answer this request."
        case .queued: detail = "Time left includes waiting in the queue. A request can expire before its sheet opens."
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
        case all = "All Requests", pending = "Pending", unknown = "Initially Unknown"
    }
    private static let columns: [(id: String, title: String, width: CGFloat)] = [
        ("phase", "Status", 165), ("remaining", "Time left", 78), ("target", "Original target", 185),
        ("kind", "Request", 96), ("decision", "Decision", 138), ("time", "Received", 100), ("id", "Request ID", 180)
    ]
    private let service: AgentRequests
    private var timer: Timer?
    private var checking: Row.Key?
    private var unconfirmed: Row.Key?
    private var restoringSelection = false
    private(set) var rows: [Row] = []
    let table = NSTableView()
    let filter = NSPopUpButton()
    let search = NSSearchField()
    let showButton = NSButton(title: "Show Approval", target: nil, action: nil)
    let checkButton = NSButton(title: "Check Receipt", target: nil, action: nil)
    private let summary = NSTextField(labelWithString: "")
    private let identifier = NSTextField(labelWithString: "")
    let detail = NSTextField(wrappingLabelWithString: "")
    var refreshTimerActive: Bool { timer?.isValid == true }
    var selected: Row? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }

    init(service: AgentRequests) {
        self.service = service
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1010, height: 395),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Agent Request History"; window.minSize = NSSize(width: 680, height: 295)
        window.isReleasedWhenClosed = false; window.center()
        super.init(window: window)
        window.delegate = self
        filter.addItems(withTitles: Filter.allCases.map(\.rawValue))
        filter.setAccessibilityLabel("Request status filter")
        filter.target = self; filter.action = #selector(filterChanged(_:))
        search.placeholderString = "Find request ID or target"
        search.setAccessibilityLabel("Find request ID or original target")
        search.delegate = self
        summary.textColor = .secondaryLabelColor
        let header = NSStackView(views: [filter, search, summary])
        header.orientation = .horizontal; header.spacing = 12
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for column in Self.columns {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.id))
            item.title = column.title; item.width = column.width
            table.addTableColumn(item)
        }
        table.dataSource = self; table.delegate = self; table.usesAlternatingRowBackgroundColors = true
        table.setAccessibilityLabel("Command requests and permission decisions this launch")
        table.setAccessibilityHelp("Pending requests appear first. Select a request to see its ID and available actions.")
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        identifier.isSelectable = true; identifier.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        identifier.lineBreakMode = .byTruncatingMiddle
        identifier.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.textColor = .secondaryLabelColor; detail.font = .systemFont(ofSize: 12)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        showButton.target = self; showButton.action = #selector(showSelected(_:))
        showButton.setAccessibilityHelp("Go to this request's existing approval sheet without answering.")
        checkButton.target = self; checkButton.action = #selector(checkSelected(_:))
        checkButton.setAccessibilityHelp("Ask the original workspace whether it queued input or sent a permission answer. No command is sent.")
        let footer = NSStackView(views: [detail, checkButton, showButton])
        footer.orientation = .horizontal; footer.spacing = 10
        let content = NSView()
        for view in [header, scroll, identifier, footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            let inset: CGFloat = view === scroll ? 0 : 14
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset).isActive = true
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset).isActive = true
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            identifier.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 10),
            footer.topAnchor.constraint(equalTo: identifier.bottomAnchor, constant: 5),
            footer.heightAnchor.constraint(greaterThanOrEqualToConstant: 34),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10)
        ])
        window.contentView = content; window.initialFirstResponder = table
        filter.nextKeyView = search; search.nextKeyView = table; table.nextKeyView = identifier
        identifier.nextKeyView = checkButton; checkButton.nextKeyView = showButton; showButton.nextKeyView = filter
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

    func refresh() {
        let key = selected?.key
        let all = service.historyRows()
        let scope = Filter(rawValue: filter.titleOfSelectedItem ?? "") ?? .all
        let query = String(search.stringValue.unicodeScalars.prefix(128))
        if search.stringValue != query { search.stringValue = query }
        let next = all.filter { row in
            (scope == .all || scope == .pending && row.pending || scope == .unknown && row.initiallyUnknown)
                && (query.isEmpty || row.key.id.localizedCaseInsensitiveContains(query) || row.target.localizedCaseInsensitiveContains(query))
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
        let id = row.map { "Request ID  \($0.key.id)" } ?? "This launch · Up to \(AgentRequests.finishedHistoryLimit) finished requests"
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
        case "kind": text = row.kind
        case "decision": text = row.decision
        case "time": text = row.received.formatted(date: .omitted, time: .standard)
        default: text = row.key.id
        }
        guard field.stringValue != text else { return }
        field.stringValue = text; field.toolTip = text
        field.setAccessibilityLabel(column.title + ": " + text)
        if updating && column.identifier.rawValue != "remaining" {
            NSAccessibility.post(element: field, notification: .valueChanged)
        }
    }
}

import AppKit

@MainActor extension TerminalView {
    /// The tab, even when this pane is inside a column of stacked views.
    var tabSplit: NSSplitView? {
        guard let split = superview?.superview as? NSSplitView else { return nil }
        if let workspace = split as? WorkspaceSplitView { return workspace.tabRoot }
        return split
    }
}

@MainActor extension NSSplitView {
    var terminalPanes: [TerminalPane] {
        arrangedSubviews.reduce(into: []) { result, view in
            if let pane = view as? TerminalPane { result.append(pane) }
            else if let column = view as? WorkspaceSplitView, !column.isVertical {
                result.append(contentsOf: column.arrangedSubviews.compactMap { $0 as? TerminalPane })
            }
        }
    }

    fileprivate var axisLength: CGFloat { isVertical ? bounds.width : bounds.height }
    fileprivate var paneLengths: [CGFloat] { arrangedSubviews.map { isVertical ? $0.frame.width : $0.frame.height } }

    /// Places each divider at the running total of `shares`, normalized so they need not sum to one.
    func setTerminalShares(_ shares: [Double]) {
        let total = shares.reduce(0, +)
        let views = arrangedSubviews
        guard shares.count == views.count, shares.count > 1, total > 0 else { return }
        // Counting the divider pixels as content grows the first pane on
        // each successive reattach.
        let available = axisLength - dividerThickness * CGFloat(shares.count - 1)
        guard available > 0 else { return }
        func place(_ point: CGFloat, at index: Int) {
            guard views.count > 2, self is WorkspaceSplitView else {
                setPosition(point, ofDividerAt: index)
                return
            }
            // When several rows start at zero height, moving the next
            // divider can shrink every row before it. Let only its two
            // neighbours give up space, then restore normal drag behaviour.
            let leading = holdingPriorityForSubview(at: index)
            let trailing = holdingPriorityForSubview(at: index + 1)
            setHoldingPriority(.init(200), forSubviewAt: index)
            setHoldingPriority(.init(200), forSubviewAt: index + 1)
            setPosition(point, ofDividerAt: index)
            setHoldingPriority(leading, forSubviewAt: index)
            setHoldingPriority(trailing, forSubviewAt: index + 1)
        }
        // AppKit clamps each divider against its current neighbors. Make
        // room from both edges before expanding a pane past its neighbors.
        var trailing: [(Int, CGFloat)] = []
        var position = 0.0
        for divider in 0..<(shares.count - 1) {
            position += shares[divider] / total
            let point = available * CGFloat(position) + dividerThickness * CGFloat(divider)
            let current = isVertical ? views[divider].frame.maxX : views[divider].frame.maxY
            if point > current { trailing.append((divider, point)) }
            else { place(point, at: divider) }
        }
        for (divider, point) in trailing.reversed() { place(point, at: divider) }
        if let workspace = self as? WorkspaceSplitView {
            workspace.appliedLengths = workspace.paneLengths
        }
    }
}

/// A hidden tab can temporarily have no measurable size. Keep the last
/// meaningful proportions with the split so tab moves preserve them and
/// closing a tab releases them.
@MainActor final class WorkspaceSplitView: NSSplitView {
    private var shares: (panes: [UInt32], weights: [UInt32])? {
        didSet { appliedLengths = nil }
    }
    // AppKit rounds divider positions to the display grid. Restoring the
    // layout alone must not write those rounding errors back to the daemon.
    fileprivate var appliedLengths: [CGFloat]?
    private var restoreWhenSized = false
    // A vanished report can mean a lost screen or shell. Only a still-live
    // source can turn its working mark into an unseen completion.
    var lastWorkingSessions: Set<UInt64> = []
    var lostWriter: Bool {
        terminalPanes.contains { $0.terminal.workspaceDisconnectReported }
    }

    var tabRoot: WorkspaceSplitView? { isVertical ? self : superview as? WorkspaceSplitView }
    private var ids: [UInt32] { terminalPanes.compactMap { $0.terminal.session.workspacePane?.id } }

    /// A single pane sits directly in its tab. A second row wraps only
    /// that pane, leaving every other column and its responders alone.
    func insert(_ pane: TerminalPane, below anchor: TerminalPane) throws {
        guard let parent = anchor.superview as? WorkspaceSplitView, parent.tabRoot === self,
              let index = parent.arrangedSubviews.firstIndex(of: anchor) else {
            throw AkittyError.core("The workspace column is no longer open. Attach again.")
        }
        if parent === self {
            let column = WorkspaceSplitView(frame: anchor.frame)
            column.isVertical = false; column.dividerStyle = .thin; column.delegate = delegate
            removeArrangedSubview(anchor); anchor.removeFromSuperview()
            insertArrangedSubview(column, at: index)
            column.addArrangedSubview(anchor)
            column.addArrangedSubview(pane)
        } else {
            parent.insertArrangedSubview(pane, at: index + 1)
        }
    }

    /// Collapse the last row in place after a close or move. The terminal
    /// and its callbacks remain bound to this tab throughout.
    func removePane(_ pane: TerminalPane) {
        guard let parent = pane.superview as? WorkspaceSplitView, parent.tabRoot === self else { return }
        parent.removeArrangedSubview(pane); pane.removeFromSuperview()
        guard parent !== self, parent.arrangedSubviews.count == 1,
              let last = parent.arrangedSubviews.first, let index = arrangedSubviews.firstIndex(of: parent) else { return }
        parent.removeArrangedSubview(last); last.removeFromSuperview()
        removeArrangedSubview(parent); parent.removeFromSuperview()
        insertArrangedSubview(last, at: index)
    }

    func matches(_ tab: WorkspaceLayout.Tab) -> Bool {
        guard isVertical, ids == tab.panes, tab.weights.count == arrangedSubviews.count else { return false }
        return zip(arrangedSubviews, tab.columnRanges).allSatisfy { view, range in
            if range.count == 1 { return view is TerminalPane }
            guard let column = view as? WorkspaceSplitView, !column.isVertical else { return false }
            return column.arrangedSubviews.count == range.count && column.arrangedSubviews.allSatisfy { $0 is TerminalPane }
        }
    }

    func apply(_ tab: WorkspaceLayout.Tab) {
        guard matches(tab) else { return }
        shares = (tab.panes, tab.weights)
        if let rows = tab.rowWeights {
            for (view, heights) in zip(arrangedSubviews, rows) {
                guard let column = view as? WorkspaceSplitView else { continue }
                column.shares = (column.ids, heights)
            }
        }
        restoreShares()
    }

    private func hasRoom(_ size: NSSize) -> Bool {
        size.width > 0 && size.height > 0 &&
            (isVertical ? size.width : size.height) > dividerThickness * CGFloat(max(0, arrangedSubviews.count - 1))
    }

    private func prepareToRestoreShares() {
        // A drag may still be waiting for the coalesced save. Capture
        // both axes before AppKit rounds them to the new tab size. Each
        // nested split can also be temporarily sized to zero on its own.
        guard let shares, !restoreWhenSized, shares.panes == ids,
              shares.weights.count == arrangedSubviews.count else { return }
        if window != nil {
            _ = proportions(selected: true)
            for case let column as WorkspaceSplitView in arrangedSubviews {
                // Its own backing callback can arrive after the first
                // round of pixel snapping. Preserve both axes now.
                column.prepareToRestoreShares()
            }
        }
        restoreWhenSized = true
    }

    override func viewDidChangeBackingProperties() {
        // Switching displays can snap both axes to a new pixel grid
        // without resizing the split. Keep the pre-layout proportions.
        prepareToRestoreShares()
        super.viewDidChangeBackingProperties()
        if restoreWhenSized { needsLayout = true }
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != bounds.size, isVertical || !hasRoom(newSize) { prepareToRestoreShares() }
        super.setFrameSize(newSize)
    }

    override func layout() {
        super.layout()
        // Applying dividers inside setFrameSize can reenter the same
        // split while moving its parent. Resolve columns, then rows.
        if restoreWhenSized && window != nil && hasRoom(bounds.size) { restoreShares() }
    }

    func restoreShares() {
        restoreWhenSized = false
        guard let shares, shares.panes == ids, shares.weights.count == arrangedSubviews.count else { return }
        // A background tab can retain its old nonzero bounds without
        // having a window for resolving a newly inserted column's constraints.
        guard window != nil && hasRoom(bounds.size) else { restoreWhenSized = true; return }
        adjustSubviews()
        setTerminalShares(shares.weights.map(Double.init))
        if isVertical {
            for case let column as WorkspaceSplitView in arrangedSubviews { column.restoreShares() }
        }
    }

    private func proportions(selected: Bool) -> [UInt32]? {
        let count = arrangedSubviews.count
        guard (1...WorkspaceLayout.limit).contains(count) else { return nil }
        guard count > 1 else { return [1] }
        let lengths = paneLengths
        let measurable = !restoreWhenSized && hasRoom(bounds.size) &&
            lengths.allSatisfy { $0.isFinite && $0 > 0 }
        // A hidden column can retain old frames until AppKit first
        // applies the saved row heights. Those frames are not an edit.
        if let shares, shares.panes == ids, shares.weights.count == count,
           !selected || !measurable || appliedLengths == nil || appliedLengths == lengths { return shares.weights }
        guard measurable else { return Array(repeating: 1, count: count) }
        let total = lengths.reduce(0, +)
        let weights = lengths.map { UInt32(max(1, min(1_000_000, ($0 / total * 1_000_000).rounded()))) }
        shares = (ids, weights)
        appliedLengths = lengths
        return weights
    }

    func capture(focused: UInt32, selected: Bool) -> WorkspaceLayout.Tab? {
        guard isVertical, let widths = proportions(selected: selected) else { return nil }
        var heights: [[UInt32]] = []
        for view in arrangedSubviews {
            if let column = view as? WorkspaceSplitView, !column.isVertical,
               let rows = column.proportions(selected: selected && !restoreWhenSized), rows.count > 1 {
                heights.append(rows)
            } else if view is TerminalPane { heights.append([1]) }
            else { return nil }
        }
        let panes = ids
        guard panes.contains(focused), heights.reduce(0, { $0 + $1.count }) == panes.count else { return nil }
        return .init(panes: panes, focused: focused, weights: widths, rowWeights: widths.count == panes.count ? nil : heights)
    }
}

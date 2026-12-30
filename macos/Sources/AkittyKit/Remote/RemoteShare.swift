import AppKit

func loadRemoteAsset(_ name: String) -> Data? {
    guard name == "index.html" || name == "remote.js" else { return nil }
    guard let base = Bundle.main.resourceURL?.appendingPathComponent("remote", isDirectory: true) else { return nil }
    return try? Data(contentsOf: base.appendingPathComponent(name))
}

/// Lets a menu row name the share it acts on without keeping an ended share alive.
@MainActor final class WeakRemoteShare {
    weak var share: RemoteShare?

    init(_ share: RemoteShare) {
        self.share = share
    }
}

/// Owns one Remote Control share: starts a session for one or more panes, forwards screen
/// updates and input, shows the panel, and stops sharing on user action, pane shutdown or
/// session end.
@MainActor final class RemoteShare {
    private final class WeakTerminal {
        weak var value: TerminalView?

        init(_ value: TerminalView) {
            self.value = value
        }
    }

    /// This share's stable number in 1...RemoteControlController.maxShares.
    let number: Int
    private let candidates: () -> [TerminalView]
    private(set) var session: RemoteShareSession?
    private var paneTerminals: [String: WeakTerminal] = [:]
    private var nextPaneNumber = 1
    private var background: RemoteWorkspaceLease?
    private var mountWorkspace: ((WorkspaceOpening) throws -> Void)?
    var backgroundTarget: WorkspaceTarget? { background?.target }

    private var panel: RemoteControlPanel?
    private var anchoredWindow: NSWindow?
    private let cloudflared: CloudflaredManager
    /// The cloudflared copy the current session was started with.
    private(set) var launchedPath: String?
    /// The named tunnel host name of the running or failed session, or nil for a temporary share.
    private(set) var namedHostname: String?
    private let makeTunnel: () -> any RemoteTunnel
    private let namedTunnel: () -> RemoteNamedTunnel?
    private let makeNamedTunnel: (RemoteNamedTunnel) -> any RemoteTunnel
    private let otherShareUsesNamedTunnel: (RemoteShare) -> Bool
    /// The tunnel the current session runs, kept so termination can stop every tunnel together.
    private(set) var tunnel: (any RemoteTunnel)?
    private let assets: (String) -> Data?
    private let makeReadiness: () -> any RemoteTunnelReadiness
    private let onChange: () -> Void
    /// Controller: releases the pane from other inactive shares or refuses when an active share owns it.
    private let claimTerminal: (RemoteShare, TerminalView) -> Bool
    /// Controller: the number of another active share that owns the pane, for disabled rows.
    private let otherShareNumber: (RemoteShare, TerminalView) -> Int?
    /// Controller: the panel's phone number, or nil when only one share exists.
    private let panelNumber: (RemoteShare) -> Int?
    private var isRestarting = false
    /// The address the user picked in this share's panel. It lasts through every Retry; nil follows Settings.
    private var usesOwnAddress: Bool?

    init(number: Int = 1,
         candidates: @escaping () -> [TerminalView] = { [] },
         makeTunnel: @escaping () -> any RemoteTunnel = { CloudflaredTunnel() },
         namedTunnel: @escaping () -> RemoteNamedTunnel? = { nil },
         makeNamedTunnel: @escaping (RemoteNamedTunnel) -> any RemoteTunnel = { CloudflaredTunnel(named: $0) },
         otherShareUsesNamedTunnel: @escaping (RemoteShare) -> Bool = { _ in false },
         assets: ((String) -> Data?)? = nil,
         makeReadiness: @escaping () -> any RemoteTunnelReadiness = { RemoteTunnelProbe() },
         cloudflared: CloudflaredManager? = nil,
         onChange: @escaping () -> Void = {},
         claimTerminal: @escaping (RemoteShare, TerminalView) -> Bool = { _, _ in true },
         otherShareNumber: @escaping (RemoteShare, TerminalView) -> Int? = { _, _ in nil },
         panelNumber: @escaping (RemoteShare) -> Int? = { _ in nil }) {
        self.number = number
        self.candidates = candidates
        self.makeTunnel = makeTunnel
        self.namedTunnel = namedTunnel
        self.makeNamedTunnel = makeNamedTunnel
        self.otherShareUsesNamedTunnel = otherShareUsesNamedTunnel
        self.assets = assets ?? loadRemoteAsset
        self.makeReadiness = makeReadiness
        self.cloudflared = cloudflared ?? .shared
        self.onChange = onChange
        self.claimTerminal = claimTerminal
        self.otherShareNumber = otherShareNumber
        self.panelNumber = panelNumber
    }

    /// True from the start of a share until it ends or fails.
    var isActive: Bool { hasActiveShare }
    /// The active share's state, or nil when nothing is shared.
    var state: RemoteShareSession.State? { hasActiveShare ? session?.state : nil }
    var waitProblem: RemoteWaitProblem? { session?.waitProblem }
    var namedHost: String? { namedHostname }
    /// Whether this share outlives a lock: the user asked for it and approved the phone.
    var staysWhileLocked: Bool {
        guard let session, session.keepsConnected else { return false }
        switch session.state {
        case .live, .reconnecting: return true
        default: return false
        }
    }
    func setViewOnly(_ viewOnly: Bool) { session?.viewOnly = viewOnly }
    var paneCount: Int { hasActiveShare ? session?.paneIDs.count ?? 0 : 0 }
    var isPanelVisible: Bool { panel?.isVisible == true }
    /// Whether a session object exists, including a failed one whose panel explains it.
    var hasSession: Bool { session != nil }
    var hasPanel: Bool { panel != nil }
    /// Whether the share failed and its panel is still open.
    var isFailed: Bool {
        guard let session else { return false }
        if case .failed = session.state { return true }
        return false
    }
    /// True once the share has no session and no panel, unless a restart is being set up.
    var isFinished: Bool { !isRestarting && session == nil && panel == nil }
    /// Whether any terminal is still in this share's pane map, even when the session failed.
    var hasPanes: Bool { paneTerminals.values.contains { $0.value != nil } }
    /// Sets the phone number on the open panel, if there is one.
    var panelPhoneNumber: Int? {
        get { panel?.phoneNumber }
        set { panel?.phoneNumber = newValue }
    }

    func contains(_ terminal: TerminalView) -> Bool { hasActiveShare && isShared(terminal) }
    /// Whether this share's pane map holds the terminal, whether active or failed.
    func holds(_ terminal: TerminalView) -> Bool { isShared(terminal) }

    /// Whether an explicit Add would share this pane with the phone.
    func canAdd(_ terminal: TerminalView) -> Bool {
        background == nil && !terminal.isBackgroundPhonePane && hasActiveShare && terminal.canShareWithPhone && !isShared(terminal)
            && otherShareNumber(self, terminal) == nil
            && (session?.paneIDs.count ?? 0) < RemoteShareSession.maxPanes
    }

    /// Adds a pane to the active share, at the user's explicit request, and shows the panel.
    func add(_ terminal: TerminalView, anchor window: NSWindow?) {
        guard canAdd(terminal), addSharedPane(terminal) else { return }
        showPanel(anchor: window)
    }

    /// Brings the panel forward. Never changes which panes are shared.
    func show(anchor window: NSWindow?, takingKeyboard: Bool = true) {
        showPanel(anchor: window, takingKeyboard: takingKeyboard)
    }

    /// Starts a share of this pane.
    func begin(with terminal: TerminalView, anchor window: NSWindow?) {
        restart(with: [terminal], anchor: window)
    }

    func begin(background lease: RemoteWorkspaceLease, mount: @escaping (WorkspaceOpening) throws -> Void) {
        restart(with: lease.panes, anchor: nil, lease: lease, mount: mount)
    }

    func openOnMac() throws {
        guard let lease = background, let mount = mountWorkspace else { return }
        background = nil
        mountWorkspace = nil
        stop()
        try lease.transfer(to: mount)
    }

    func requestOpenOnMac() {
        do { try openOnMac() }
        catch {
            let alert = NSAlert()
            alert.messageText = "Phone access ended. Couldn’t open the workspace."
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "Attach Workspace…")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                NSApp.sendAction(#selector(AkittyApplication.attachPersistentWorkspace(_:)), to: NSApp.delegate, from: nil)
            }
        }
    }

    /// Stops this share. During app termination the session ends normally and the tunnel is
    /// returned so the controller can wait for every share's tunnel together.
    @discardableResult
    func stop(terminating: Bool = false) -> (any RemoteTunnel)? {
        var tunnelToTerminate: (any RemoteTunnel)?
        if let session {
            session.onChange = nil
            session.stop()
            if terminating { tunnelToTerminate = tunnel }
        } else if terminating {
            tunnelToTerminate = tunnel
        }
        finishSession()
        return tunnelToTerminate
    }

    /// Another share is taking the pane: clear its callbacks, forget it and never take it back.
    func release(_ terminal: TerminalView) {
        guard let id = paneID(for: terminal) else { return }
        if let terminal = paneTerminals[id]?.value {
            terminal.onRemoteSnapshot = nil
            terminal.onRemoteShutdown = nil
        }
        paneTerminals.removeValue(forKey: id)
        session?.removePane(id: id)
        refreshPanelPanes()
        notifyChange()
    }

    func downloadChanged(_ state: CloudflaredManager.DownloadState) {
        guard let panel else { return }
        panel.renderDownload(state)
        // A completed download retries an open panel waiting for an installation.
        if state == .idle, self.panel === panel,
           self.session?.state == .failed(RemoteTunnelError.notInstalledMessage),
           self.cloudflared.installation != nil {
            retry()
        }
    }

    private var hasActiveShare: Bool {
        guard let session else { return false }
        switch session.state {
        case .ended, .failed: return false
        default: return true
        }
    }

    private func restart(with terminals: [TerminalView], anchor window: NSWindow?,
                         lease: RemoteWorkspaceLease? = nil, mount: ((WorkspaceOpening) throws -> Void)? = nil) {
        isRestarting = true
        defer {
            isRestarting = false
            // A restart that ends without a session or panel is finished and the controller drops it.
            if session == nil && panel == nil { notifyChange() }
        }
        if let existing = session {
            existing.onChange = nil
            existing.stop()
        }
        finishSession()
        let valid = terminals.filter { $0.canShareWithPhone }
        guard !valid.isEmpty, lease == nil || valid.count == terminals.count else { lease?.release(); return }
        background = lease
        mountWorkspace = mount
        nextPaneNumber = 1
        var panes: [RemoteSharedPane] = []
        var assignments: [(id: String, terminal: TerminalView)] = []
        for terminal in valid.prefix(RemoteShareSession.maxPanes) {
            let id = allocatePaneID()
            panes.append(makeSharedPane(for: terminal, id: id))
            assignments.append((id: id, terminal: terminal))
        }
        let route: RemoteRoute
        let tunnel: any RemoteTunnel
        if let named = namedTunnel(), usesOwnAddress ?? named.isDefault, !otherShareUsesNamedTunnel(self) {
            route = .named(named.hostname, anyPort: named.usesAnyPort)
            tunnel = makeNamedTunnel(named)
            namedHostname = named.hostname
        } else {
            route = .temporary
            tunnel = makeTunnel()
            namedHostname = nil
        }
        self.tunnel = tunnel
        let session = RemoteShareSession(
            tunnel: tunnel,
            assets: assets,
            panes: panes,
            now: Date.init,
            readiness: makeReadiness(),
            route: route
        )
        self.session = session
        session.onWaitProblem = { [weak self] in
            guard let self else { return }
            self.panel?.apply(waitProblem: self.session?.waitProblem)
            self.notifyChange()
        }
        for assignment in assignments {
            paneTerminals[assignment.id] = WeakTerminal(assignment.terminal)
        }
        anchoredWindow = window
        let panel = RemoteControlPanel()
        panel.phoneNumber = panelNumber(self)
        panel.namedHostname = namedHostname
        if let lease {
            panel.backgroundTitle = lease.target.title
            panel.onOpenOnMac = { [weak self] in self?.requestOpenOnMac() }
        }
        panel.onAllow = { [weak self] in self?.session?.allow() }
        panel.onDeny = { [weak self] in self?.session?.deny() }
        panel.onStop = { [weak self] in self?.stop() }
        panel.onRetry = { [weak self] in self?.retry() }
        panel.onUseTemporaryAddress = { [weak self] in self?.retry(usingOwnAddress: false) }
        panel.onSetUpOwnAddress = { [weak self] in self?.openRemoteSettings() }
        panel.onUseOwnAddress = { [weak self] in self?.retry(usingOwnAddress: true) }
        panel.ownAddress = { [weak self] in
            guard let self else { return (nil, false) }
            guard let host = self.namedTunnel()?.hostname else { return (nil, false) }
            return (host, self.otherShareUsesNamedTunnel(self))
        }
        panel.onDownload = { [weak self] in self?.cloudflared.install { _ in } }
        panel.onClose = { [weak self] in self?.panelClosed() }
        panel.onTogglePane = { [weak self] identifier, share in self?.togglePane(identifier, share: share) }
        panel.onRefreshPanes = { [weak self] in self?.refreshPanelPanes() }
        panel.onKeepConnected = { [weak self] keep in
            self?.session?.keepsConnected = keep
            self?.notifyChange()
        }
        self.panel = panel
        for assignment in assignments {
            attachCallbacks(for: assignment.terminal, id: assignment.id)
            if let snapshot = assignment.terminal.snapshot {
                session.updateScreen(snapshot, appearance: assignment.terminal.renderAppearance, pane: assignment.id)
            }
        }
        session.onChange = { [weak self] state in self?.render(state) }
        refreshPanelPanes()
        showPanel(anchor: window)
        panel.render(session.state)
        launchedPath = cloudflared.locate()
        session.start()
        notifyChange()
    }

    private func notifyChange() {
        onChange()
    }

    /// Closing the panel hides an active share, which the menu bar status item keeps visible.
    /// Closing it on the approval question declines the phone, which must not be left waiting unseen.
    /// Once the share has ended or failed there is nothing left to hide, so it is torn down.
    private func panelClosed() {
        if case .awaitingApproval? = session?.state { session?.deny() }
        if !hasActiveShare { stop() }
    }

    private func allocatePaneID() -> String {
        let id = String(nextPaneNumber)
        nextPaneNumber += 1
        return id
    }

    private func makeSharedPane(for terminal: TerminalView, id: String) -> RemoteSharedPane {
        RemoteSharedPane(
            id: id, isSSH: terminal.session.workspace?.host != nil,
            input: { [weak terminal] text, paste in
                terminal?.sendFromPhone(text, paste: paste) ?? .unavailable
            },
            readHistory: { [weak terminal] reply in
                guard let terminal else { reply(nil); return }
                terminal.phoneHistory(reply)
            }
        )
    }

    private func attachCallbacks(for terminal: TerminalView, id: String) {
        terminal.onRemoteSnapshot = { [weak self, weak terminal] snapshot in
            guard let self, let terminal, let session = self.session else { return }
            session.updateScreen(snapshot, appearance: terminal.renderAppearance, pane: id)
        }
        terminal.onRemoteShutdown = { [weak self] in
            self?.paneShutdown(id: id)
        }
    }

    private func retry(usingOwnAddress choice: Bool) {
        usesOwnAddress = choice
        retry()
    }

    private func retry() {
        let terminals = paneTerminals
            .compactMap { id, box -> (id: String, terminal: TerminalView)? in
                guard let terminal = box.value, !terminal.isShutdown else { return nil }
                return (id, terminal)
            }
            .sorted { RemoteControlController.paneIDComesBefore($0.id, $1.id) }
            .map { $0.terminal }
        guard !terminals.isEmpty else { return }
        restart(with: terminals, anchor: anchoredWindow)
    }

    private func openRemoteSettings() {
        (NSApp.delegate as? AkittyApplication)?.showSettings(tab: .remoteControl)
    }

    private func render(_ state: RemoteShareSession.State) {
        panel?.render(state, download: cloudflared.download)
        panel?.apply(waitProblem: session?.waitProblem)
        switch state {
        case .ended(let reason):
            // A hidden panel has nobody to explain the end to; keeping it would leak it.
            if reason == .stopped || !isPanelVisible {
                finishSession()
            } else {
                detachEndedSession()
            }
        case .failed where background != nil:
            // A failed tunnel cannot keep the entire workspace busy for a possible Retry.
            clearPaneCallbacks()
            if !isPanelVisible { showPanel(anchor: nil, takingKeyboard: false) }
            notifyChange()
        case .waitingForScan, .awaitingApproval, .failed:
            // All need the user, who may have closed the panel after scanning or during a long
            // tunnel wait. The QR expires in 5 minutes, so a hidden panel must come back for it.
            // Never take the keyboard here: keys typed into a terminal just as a phone connects
            // must not reach the panel's buttons.
            if !isPanelVisible { showPanel(anchor: anchoredWindow, takingKeyboard: false) }
            // An AkiTTY update can need a newer cloudflared than the copy it downloaded before.
            // The user already chose that download, so renew it instead of asking again.
            if state == .failed(RemoteTunnelError.notInstalledMessage), cloudflared.hasManagedCopy, cloudflared.download == .idle {
                cloudflared.install { _ in }
            }
            notifyChange()
        default:
            notifyChange()
        }
    }

    /// Releases the session while keeping the panel visible to explain why sharing ended.
    /// Its Close button or window close calls `stop()`, which runs `finishSession()`.
    private func detachEndedSession() {
        clearPaneCallbacks()
        session?.onChange = nil
        session = nil
        anchoredWindow = nil
        nextPaneNumber = 1
        namedHostname = nil
        panel?.namedHostname = nil
        notifyChange()
    }

    private func showPanel(anchor window: NSWindow? = nil, takingKeyboard: Bool = true) {
        guard let panel else { return }
        refreshPanelPanes()
        if let window, window.isVisible {
            let frame = window.frame
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
        } else {
            panel.center()
        }
        if let number = panel.phoneNumber {
            let offset = CGFloat(number - 1) * 40
            var origin = panel.frame.origin
            let size = panel.frame.size
            origin.x += offset
            origin.y -= offset
            if let visible = (window?.screen ?? panel.screen ?? NSScreen.main)?.visibleFrame {
                origin.x = min(max(origin.x, visible.minX), max(visible.minX, visible.maxX - size.width))
                origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - size.height))
            }
            panel.setFrameOrigin(origin)
        }
        if takingKeyboard { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
    }

    private func finishSession() {
        clearPaneCallbacks()
        session?.onChange = nil
        session = nil
        anchoredWindow = nil
        nextPaneNumber = 1
        namedHostname = nil
        if let panel {
            panel.onAllow = nil
            panel.onDeny = nil
            panel.onStop = nil
            panel.onRetry = nil
            panel.onUseTemporaryAddress = nil
            panel.onDownload = nil
            panel.onClose = nil
            panel.onTogglePane = nil
            panel.onRefreshPanes = nil
            panel.onKeepConnected = nil
            panel.delegate = nil
            panel.orderOut(nil)
            panel.close()
        }
        panel = nil
        notifyChange()
    }

    private func clearPaneCallbacks() {
        for box in paneTerminals.values {
            box.value?.onRemoteSnapshot = nil
            box.value?.onRemoteShutdown = nil
        }
        paneTerminals.removeAll()
        background?.release()
        background = nil
        mountWorkspace = nil
    }

    private func paneID(for terminal: TerminalView) -> String? {
        for (id, box) in paneTerminals where box.value === terminal { return id }
        return nil
    }

    private func isShared(_ terminal: TerminalView) -> Bool {
        paneTerminals.values.contains { $0.value === terminal }
    }

    private func candidateTerminals() -> [TerminalView] {
        if let background { return background.panes.filter { $0.canShareWithPhone } }
        return candidates().filter { !$0.isBackgroundPhonePane && $0.canShareWithPhone }
    }

    private func refreshPanelPanes() {
        guard let panel else { return }
        paneTerminals = paneTerminals.filter { $0.value.value != nil }
        let sharedCount = paneTerminals.count
        var seen = Set<ObjectIdentifier>()
        var items: [RemotePaneItem] = []
        for terminal in candidateTerminals() {
            let identifier = ObjectIdentifier(terminal)
            guard seen.insert(identifier).inserted else { continue }
            let shared = isShared(terminal)
            let foreignNumber = shared ? nil : otherShareNumber(self, terminal)
            let rawTitle = terminal.snapshot?.title ?? ""
            var baseTitle = rawTitle.isEmpty ? "Terminal" : rawTitle
            if background != nil, let id = terminal.session.workspacePane?.id {
                baseTitle = "Pane \(id) — \(baseTitle)"
            } else if let workspace = terminal.session.workspace {
                let location = workspace.host.map { "SSH · \($0)" } ?? "Local"
                baseTitle = "\(location) · \(workspace.name) · \(terminal.session.workspacePane?.id ?? 1) — \(baseTitle)"
            }
            let title = foreignNumber.map { "\(baseTitle) — Phone \($0)" } ?? baseTitle
            let enabled: Bool
            if background != nil || foreignNumber != nil {
                enabled = false
            } else if shared && sharedCount <= 1 {
                enabled = false
            } else if !shared && sharedCount >= RemoteShareSession.maxPanes {
                enabled = false
            } else {
                enabled = true
            }
            items.append(RemotePaneItem(identifier: identifier, title: title, shared: shared, enabled: enabled))
        }
        panel.renderPanes(items)
    }

    /// Refreshes this share's open panel list after another share changed.
    func refreshOpenPanelPanes() { refreshPanelPanes() }

    private func togglePane(_ identifier: ObjectIdentifier, share: Bool) {
        guard background == nil, let session else { return }
        guard let terminal = candidateTerminals().first(where: { ObjectIdentifier($0) == identifier }) else { return }
        if share {
            if !isShared(terminal), session.paneIDs.count < RemoteShareSession.maxPanes {
                addSharedPane(terminal)
            }
        } else if let id = paneID(for: terminal) {
            removeSharedPane(id: id)
        }
        refreshPanelPanes()
    }

    @discardableResult
    private func addSharedPane(_ terminal: TerminalView) -> Bool {
        guard let session, canAdd(terminal) else { return false }
        let id = allocatePaneID()
        let pane = makeSharedPane(for: terminal, id: id)
        let initial: (snapshot: Snapshot, appearance: RenderAppearance)? = terminal.snapshot.map {
            (snapshot: $0, appearance: terminal.renderAppearance)
        }
        guard session.addPane(pane, initial: initial) else { return false }
        // addPane can synchronously end an expired session; keep the pane only if this share still owns it.
        guard self.session === session, hasActiveShare else { return false }
        // Take the pane from a failed share only now, so a share that just ended cannot cost it its Retry.
        guard claimTerminal(self, terminal) else {
            session.removePane(id: id)
            return false
        }
        paneTerminals[id] = WeakTerminal(terminal)
        attachCallbacks(for: terminal, id: id)
        refreshPanelPanes()
        notifyChange()
        return true
    }

    private func removeSharedPane(id: String) {
        guard let session else { return }
        if let terminal = paneTerminals[id]?.value {
            terminal.onRemoteSnapshot = nil
            terminal.onRemoteShutdown = nil
        }
        paneTerminals.removeValue(forKey: id)
        session.removePane(id: id)
        refreshPanelPanes()
        notifyChange()
    }

    private func paneShutdown(id: String) {
        if background != nil { stop(); return }
        guard let session else { return }
        if let terminal = paneTerminals[id]?.value {
            terminal.onRemoteSnapshot = nil
            terminal.onRemoteShutdown = nil
        }
        paneTerminals.removeValue(forKey: id)
        session.removePane(id: id)
        if paneTerminals.isEmpty {
            stop()
        } else {
            refreshPanelPanes()
            notifyChange()
        }
    }

    static func presentWorkspaceAlert(in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "Choose an ordinary pane or an attached workspace with a live screen."
        alert.addButton(withTitle: "OK")
        if let window, window.isVisible {
            alert.beginSheetModal(for: window) { _ in }
        } else {
            alert.runModal()
        }
    }
}

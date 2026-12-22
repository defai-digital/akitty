import AppKit

private func loadRemoteAsset(_ name: String) -> Data? {
    guard name == "index.html" || name == "remote.js" else { return nil }
    guard let base = Bundle.main.resourceURL?.appendingPathComponent("remote", isDirectory: true) else { return nil }
    return try? Data(contentsOf: base.appendingPathComponent(name))
}

/// Owns the app's single Remote Control share: starts a session for one or more panes, forwards
/// screen updates and input, shows the panel, and stops sharing on user action, pane shutdown,
/// sleep, screen lock, session deactivation or app termination.
@MainActor final class RemoteControlController {
    private final class WeakTerminal {
        weak var value: TerminalView?

        init(_ value: TerminalView) {
            self.value = value
        }
    }

    private let candidates: () -> [TerminalView]
    private var session: RemoteShareSession?
    private var paneTerminals: [String: WeakTerminal] = [:]
    private var nextPaneNumber = 1
    private var panel: RemoteControlPanel?
    private var anchoredWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var installer: CloudflaredInstaller?
    private var isInstalling = false

    init(candidates: @escaping () -> [TerminalView] = { [] }) {
        self.candidates = candidates
    }

    func start(for terminal: TerminalView, anchor window: NSWindow?) {
        guard terminal.session.workspace == nil else {
            presentAlert("Remote Control does not support persistent workspaces yet.", in: window)
            return
        }
        if hasActiveShare {
            if !isShared(terminal), (session?.paneIDs.count ?? 0) < RemoteShareSession.maxPanes {
                addSharedPane(terminal)
            }
            showPanel(anchor: window)
            return
        }
        begin(for: terminal, anchor: window)
    }

    func stop(terminating: Bool = false) {
        if let session {
            session.onChange = nil
            if terminating {
                session.stopForTermination()
            } else {
                session.stop()
            }
        }
        finishSession()
    }

    private var hasActiveShare: Bool {
        guard let session else { return false }
        switch session.state {
        case .ended, .failed: return false
        default: return true
        }
    }

    private func begin(for terminal: TerminalView, anchor window: NSWindow?) {
        restart(with: [terminal], anchor: window)
    }

    private func restart(with terminals: [TerminalView], anchor window: NSWindow?) {
        if let existing = session {
            existing.onChange = nil
            existing.stop()
        }
        finishSession()
        if terminals.contains(where: { $0.session.workspace != nil }) {
            presentAlert("Remote Control does not support persistent workspaces yet.", in: window)
            return
        }
        let valid = terminals.filter { !$0.isShutdown }
        guard !valid.isEmpty else { return }
        nextPaneNumber = 1
        var panes: [RemoteSharedPane] = []
        var assignments: [(id: String, terminal: TerminalView)] = []
        for terminal in valid.prefix(RemoteShareSession.maxPanes) {
            let id = allocatePaneID()
            panes.append(makeSharedPane(for: terminal, id: id))
            assignments.append((id: id, terminal: terminal))
        }
        let session = RemoteShareSession(
            tunnel: CloudflaredTunnel(),
            assets: loadRemoteAsset,
            panes: panes,
            now: Date.init,
            readiness: RemoteTunnelProbe()
        )
        self.session = session
        for assignment in assignments {
            paneTerminals[assignment.id] = WeakTerminal(assignment.terminal)
        }
        anchoredWindow = window
        let panel = RemoteControlPanel()
        panel.onAllow = { [weak self] in self?.session?.allow() }
        panel.onDeny = { [weak self] in self?.session?.deny() }
        panel.onStop = { [weak self] in self?.stop() }
        panel.onRetry = { [weak self] in self?.retry() }
        panel.onDownload = { [weak self] in self?.downloadCloudflared() }
        panel.onClose = { [weak self] in self?.stop() }
        panel.onTogglePane = { [weak self] identifier, share in self?.togglePane(identifier, share: share) }
        panel.onRefreshPanes = { [weak self] in self?.refreshPanelPanes() }
        self.panel = panel
        for assignment in assignments {
            attachCallbacks(for: assignment.terminal, id: assignment.id)
            if let snapshot = assignment.terminal.snapshot {
                session.updateScreen(snapshot, appearance: assignment.terminal.renderAppearance, pane: assignment.id)
            }
        }
        session.onChange = { [weak self] state in self?.render(state) }
        installObservers()
        refreshPanelPanes()
        showPanel(anchor: window)
        panel.render(session.state)
        session.start()
    }

    private func allocatePaneID() -> String {
        let id = String(nextPaneNumber)
        nextPaneNumber += 1
        return id
    }

    private func makeSharedPane(for terminal: TerminalView, id: String) -> RemoteSharedPane {
        RemoteSharedPane(
            id: id,
            input: { [weak terminal] text, paste in
                guard let terminal, !terminal.isShutdown, terminal.snapshot?.exited != true else { return .unavailable }
                if terminal.snapshot?.control?.agent == true { return .agentControls }
                if paste {
                    terminal.send(text, paste: true)
                } else {
                    let translated = RemoteInputMapping.translate(text, appCursor: terminal.snapshot?.app_cursor == true)
                    terminal.send(translated)
                }
                return .sent
            },
            history: { [weak terminal] in
                guard let terminal, !terminal.isShutdown else { return nil }
                return try? terminal.session.recentText()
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

    private func retry() {
        let terminals = paneTerminals
            .compactMap { id, box -> (id: String, terminal: TerminalView)? in
                guard let terminal = box.value, !terminal.isShutdown else { return nil }
                return (id, terminal)
            }
            .sorted { Self.paneIDComesBefore($0.id, $1.id) }
            .map { $0.terminal }
        guard !terminals.isEmpty else { return }
        restart(with: terminals, anchor: anchoredWindow)
    }

    nonisolated static func paneIDComesBefore(_ lhs: String, _ rhs: String) -> Bool {
        let left = Int(lhs) ?? .max
        let right = Int(rhs) ?? .max
        return left == right ? lhs < rhs : left < right
    }

    /// Downloads the pinned cloudflared build only after the user clicks the button. A
    /// running download is not cancelled by Stop; it simply finishes installing and leaves
    /// the ended session alone.
    private func downloadCloudflared() {
        guard !isInstalling, let panel else { return }
        isInstalling = true
        let installer = CloudflaredInstaller()
        self.installer = installer
        panel.renderDownload(.downloading(progress: 0))
        installer.install(progress: { [weak self, weak panel] value in
            guard let self, self.isInstalling, let panel, self.panel === panel else { return }
            panel.renderDownload(.downloading(progress: value))
        }, completion: { [weak self, weak panel] result in
            guard let self else { return }
            self.isInstalling = false
            self.installer = nil
            switch result {
            case .success:
                if let panel, self.panel === panel, case .failed(let message)? = self.session?.state,
                   message == RemoteTunnelError.notInstalledMessage {
                    self.retry()
                }
            case .failure(let error):
                if let panel, self.panel === panel {
                    panel.renderDownload(.failed(error.errorDescription ?? "Could not install cloudflared."))
                }
            }
        })
    }

    private func render(_ state: RemoteShareSession.State) {
        panel?.render(state)
        if case .ended(let reason) = state {
            if reason == .stopped {
                finishSession()
            } else {
                detachEndedSession()
            }
        }
    }

    /// Releases the session while keeping the panel visible to explain why sharing ended.
    /// Its Close button or window close calls `stop()`, which runs `finishSession()`.
    private func detachEndedSession() {
        removeObservers()
        clearPaneCallbacks()
        session?.onChange = nil
        session = nil
        anchoredWindow = nil
        nextPaneNumber = 1
    }

    private func showPanel(anchor window: NSWindow? = nil) {
        guard let panel else { return }
        refreshPanelPanes()
        if let window, window.isVisible {
            let frame = window.frame
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private func finishSession() {
        removeObservers()
        clearPaneCallbacks()
        session?.onChange = nil
        session = nil
        anchoredWindow = nil
        nextPaneNumber = 1
        if let panel {
            panel.onAllow = nil
            panel.onDeny = nil
            panel.onStop = nil
            panel.onRetry = nil
            panel.onDownload = nil
            panel.onClose = nil
            panel.onTogglePane = nil
            panel.onRefreshPanes = nil
            panel.delegate = nil
            panel.orderOut(nil)
            panel.close()
        }
        panel = nil
    }

    private func clearPaneCallbacks() {
        for box in paneTerminals.values {
            box.value?.onRemoteSnapshot = nil
            box.value?.onRemoteShutdown = nil
        }
        paneTerminals.removeAll()
    }

    private func paneID(for terminal: TerminalView) -> String? {
        for (id, box) in paneTerminals where box.value === terminal { return id }
        return nil
    }

    private func isShared(_ terminal: TerminalView) -> Bool {
        paneTerminals.values.contains { $0.value === terminal }
    }

    private func candidateTerminals() -> [TerminalView] {
        candidates().filter { !$0.isShutdown && $0.session.workspace == nil }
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
            let rawTitle = terminal.snapshot?.title ?? ""
            let title = rawTitle.isEmpty ? "Terminal" : rawTitle
            let enabled: Bool
            if shared && sharedCount <= 1 {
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

    private func togglePane(_ identifier: ObjectIdentifier, share: Bool) {
        guard let session else { return }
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
        guard let session, !terminal.isShutdown, terminal.session.workspace == nil else { return false }
        guard session.paneIDs.count < RemoteShareSession.maxPanes, !isShared(terminal) else { return false }
        let id = allocatePaneID()
        let pane = makeSharedPane(for: terminal, id: id)
        guard session.addPane(pane) else { return false }
        paneTerminals[id] = WeakTerminal(terminal)
        attachCallbacks(for: terminal, id: id)
        if let snapshot = terminal.snapshot {
            session.updateScreen(snapshot, appearance: terminal.renderAppearance, pane: id)
        }
        refreshPanelPanes()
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
    }

    private func paneShutdown(id: String) {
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
        }
    }

    private func installObservers() {
        removeObservers()
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.stop() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main, using: handler))
        }
        observers.append(DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                                                                              object: nil, queue: .main, using: handler))
    }

    private func removeObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        for token in observers {
            workspace.removeObserver(token)
            distributed.removeObserver(token)
        }
        observers.removeAll()
    }

    private func presentAlert(_ message: String, in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        if let window, window.isVisible {
            alert.beginSheetModal(for: window) { _ in }
        } else {
            alert.runModal()
        }
    }
}

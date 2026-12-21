import AppKit

private func loadRemoteAsset(_ name: String) -> Data? {
    guard name == "index.html" || name == "remote.js" else { return nil }
    guard let base = Bundle.main.resourceURL?.appendingPathComponent("remote", isDirectory: true) else { return nil }
    return try? Data(contentsOf: base.appendingPathComponent(name))
}

/// Owns the app's single Remote Control share: starts a session for one pane, forwards screen
/// updates and input, shows the panel, and stops sharing on user action, pane shutdown, sleep,
/// screen lock, session deactivation or app termination.
@MainActor final class RemoteControlController {
    private var session: RemoteShareSession?
    private weak var terminal: TerminalView?
    private var panel: RemoteControlPanel?
    private var anchoredWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var installer: CloudflaredInstaller?
    private var isInstalling = false

    func start(for terminal: TerminalView, anchor window: NSWindow?) {
        guard terminal.session.workspace == nil else {
            presentAlert("Remote Control does not support persistent workspaces yet.", in: window)
            return
        }
        if hasActiveShare {
            if self.terminal === terminal {
                showPanel(anchor: window)
                return
            }
            let alert = NSAlert()
            alert.messageText = "Remote Control is already sharing another pane."
            alert.informativeText = "Stop that share and start sharing this pane instead?"
            alert.addButton(withTitle: "Stop and Share")
            alert.addButton(withTitle: "Cancel")
            if let window, window.isVisible {
                alert.beginSheetModal(for: window) { [weak self, weak terminal] response in
                    guard response == .alertFirstButtonReturn, let self, let terminal else { return }
                    self.stop()
                    self.begin(for: terminal, anchor: window)
                }
            } else if alert.runModal() == .alertFirstButtonReturn {
                stop()
                begin(for: terminal, anchor: window)
            }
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
        if let existing = session {
            existing.onChange = nil
            existing.stop()
        }
        finishSession()
        guard terminal.session.workspace == nil, !terminal.isShutdown else {
            if terminal.session.workspace != nil {
                presentAlert("Remote Control does not support persistent workspaces yet.", in: window)
            }
            return
        }
        let session = RemoteShareSession(
            tunnel: CloudflaredTunnel(),
            assets: loadRemoteAsset,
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
            },
            now: Date.init,
            readiness: RemoteTunnelProbe()
        )
        self.session = session
        self.terminal = terminal
        anchoredWindow = window
        let panel = RemoteControlPanel()
        panel.onAllow = { [weak self] in self?.session?.allow() }
        panel.onDeny = { [weak self] in self?.session?.deny() }
        panel.onStop = { [weak self] in self?.stop() }
        panel.onRetry = { [weak self] in self?.retry() }
        panel.onDownload = { [weak self] in self?.downloadCloudflared() }
        panel.onClose = { [weak self] in self?.stop() }
        self.panel = panel
        terminal.onRemoteSnapshot = { [weak session, weak terminal] snapshot in
            guard let terminal else { return }
            session?.updateScreen(snapshot, appearance: terminal.renderAppearance)
        }
        if let snapshot = terminal.snapshot {
            session.updateScreen(snapshot, appearance: terminal.renderAppearance)
        }
        terminal.onRemoteShutdown = { [weak self] in self?.stop() }
        session.onChange = { [weak self] state in self?.render(state) }
        installObservers()
        showPanel(anchor: window)
        panel.render(session.state)
        session.start()
    }

    private func retry() {
        guard let terminal else { return }
        begin(for: terminal, anchor: anchoredWindow)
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
        if let terminal {
            terminal.onRemoteSnapshot = nil
            terminal.onRemoteShutdown = nil
        }
        session?.onChange = nil
        session = nil
        terminal = nil
        anchoredWindow = nil
    }

    private func showPanel(anchor window: NSWindow? = nil) {
        guard let panel else { return }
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
        if let terminal {
            terminal.onRemoteSnapshot = nil
            terminal.onRemoteShutdown = nil
        }
        terminal = nil
        session = nil
        anchoredWindow = nil
        if let panel {
            panel.onAllow = nil
            panel.onDeny = nil
            panel.onStop = nil
            panel.onRetry = nil
            panel.onDownload = nil
            panel.onClose = nil
            panel.delegate = nil
            panel.orderOut(nil)
            panel.close()
        }
        panel = nil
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

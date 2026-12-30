import AppKit
import Combine
import CoreGraphics

extension Notification.Name {
    /// Posted on the main thread after a share's phase or its set of shared panes changes.
    static let remoteControlChanged = Notification.Name("AkittyRemoteControlChanged")
}

/// App-level Remote Control controller: owns up to four shares, routes pane ownership between
/// them and keeps the sleep, lock and deactivation observers installed while any share exists.
@MainActor final class RemoteControlController {
    nonisolated static let maxShares = 4

    /// Shares sorted by number, including failed or ended shares whose panel is still open.
    private(set) var shares: [RemoteShare] = []
    private var observers: [NSObjectProtocol] = []
    private var backgroundSelection: Task<Void, Never>?
    private let candidates: () -> [TerminalView]
    private let makeTunnel: () -> any RemoteTunnel
    private let namedTunnel: () -> RemoteNamedTunnel?
    private let makeNamedTunnel: (RemoteNamedTunnel) -> any RemoteTunnel
    private let assets: (String) -> Data?
    private let makeReadiness: () -> any RemoteTunnelReadiness
    private let beginAwake: () -> NSObjectProtocol
    private let endAwake: (NSObjectProtocol) -> Void
    private var awakeActivity: NSObjectProtocol?
    private let beginKeepAlive: () -> NSObjectProtocol
    private var keepAliveActivity: NSObjectProtocol?
    private let isScreenLocked: () -> Bool
    private var screenLocked = false
    private var lockObserver: ScreenLockObserver?
    private var displayAsleep = false
    private let cloudflared: CloudflaredManager
    private var downloadObserver: AnyCancellable?
    /// Replaceable so tests do not open a modal alert.
    var presentWorkspaceAlert: (NSWindow?) -> Void = { RemoteShare.presentWorkspaceAlert(in: $0) }

    init(candidates: @escaping () -> [TerminalView] = { [] },
         makeTunnel: @escaping () -> any RemoteTunnel = { CloudflaredTunnel() },
         namedTunnel: @escaping () -> RemoteNamedTunnel? = { nil },
         makeNamedTunnel: @escaping (RemoteNamedTunnel) -> any RemoteTunnel = { CloudflaredTunnel(named: $0) },
         assets: ((String) -> Data?)? = nil,
         makeReadiness: @escaping () -> any RemoteTunnelReadiness = { RemoteTunnelProbe() },
         cloudflared: CloudflaredManager? = nil,
         beginAwake: @escaping () -> NSObjectProtocol = {
             ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled],
                                                   reason: "Waiting for a Remote Control address")
         },
         beginKeepAlive: @escaping () -> NSObjectProtocol = {
             ProcessInfo.processInfo.beginActivity(options: [.userInitiated],
                                                   reason: "Keeping a phone connected with Remote Control")
         },
         endAwake: @escaping (NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) },
         isScreenLocked: @escaping () -> Bool = {
             let session = CGSessionCopyCurrentDictionary() as? [String: Any]
             return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
         }) {
        let cloudflared = cloudflared ?? .shared
        self.candidates = candidates
        self.makeTunnel = makeTunnel
        self.namedTunnel = namedTunnel
        self.makeNamedTunnel = makeNamedTunnel
        self.assets = assets ?? loadRemoteAsset
        self.makeReadiness = makeReadiness
        self.beginAwake = beginAwake
        self.endAwake = endAwake
        self.beginKeepAlive = beginKeepAlive
        self.isScreenLocked = isScreenLocked
        self.cloudflared = cloudflared
        cloudflared.pathsInUse = { [weak self] in
            guard let self else { return [] }
            return Set(self.activeShares.compactMap(\.launchedPath))
        }
        downloadObserver = cloudflared.$download.sink { [weak self] state in
            guard let self else { return }
            // Retrying a share can change the share list; iterate over a copy.
            let shares = self.shares
            for share in shares { share.downloadChanged(state) }
        }
    }

    deinit {
        let workspace = NSWorkspace.shared.notificationCenter
        for token in observers { workspace.removeObserver(token) }
        if let activity = awakeActivity { endAwake(activity) }
        if let activity = keepAliveActivity { endAwake(activity) }
    }

    var activeShares: [RemoteShare] { shares.filter(\.isActive) }

    /// True from the start of a share until it ends or fails.
    var isActive: Bool { shares.contains(where: \.isActive) }
    /// The first active share's state, or nil when nothing is shared.
    var activeState: RemoteShareSession.State? { activeShares.first?.state }
    var sharedPaneCount: Int { activeShares.reduce(0) { $0 + $1.paneCount } }
    var isPanelVisible: Bool { shares.contains(where: \.isPanelVisible) }

    /// The active share that owns the pane, if any.
    func share(for terminal: TerminalView) -> RemoteShare? {
        activeShares.first { $0.contains(terminal) }
    }

    func isSharing(_ terminal: TerminalView) -> Bool { share(for: terminal) != nil }

    /// Whether an explicit Add would share this pane with the phone; works with exactly one active share.
    func canAdd(_ terminal: TerminalView) -> Bool {
        let active = activeShares
        guard active.count == 1, let share = active.first else { return false }
        return share.canAdd(terminal)
    }

    /// Adds a pane to the active share, at the user's explicit request, and shows the panel.
    func add(_ terminal: TerminalView, anchor window: NSWindow?) {
        let active = activeShares
        guard active.count == 1, let share = active.first else { return }
        share.add(terminal, anchor: window)
    }

    /// Whether an explicit Add would share this pane with that share.
    func canAdd(_ terminal: TerminalView, to share: RemoteShare) -> Bool {
        shares.contains(where: { $0 === share }) && share.canAdd(terminal)
    }

    /// Adds a pane to the given share, at the user's explicit request, and shows its panel.
    func add(_ terminal: TerminalView, to share: RemoteShare, anchor window: NSWindow?) {
        guard shares.contains(where: { $0 === share }) else { return }
        share.add(terminal, anchor: window)
    }

    /// Whether another share can be started for this pane.
    func canStartAnother(_ terminal: TerminalView) -> Bool {
        let active = activeShares
        return !active.isEmpty
            && active.count < Self.maxShares
            && !terminal.isBackgroundPhonePane && terminal.canShareWithPhone
            && !active.contains { $0.contains(terminal) }
    }

    /// Starts a share for this pane alongside the active shares.
    func startAnother(for terminal: TerminalView, anchor window: NSWindow?) {
        guard canStartAnother(terminal) else { return }
        beginShare(for: terminal, anchor: window)
    }

    private func beginShare(for terminal: TerminalView, anchor window: NSWindow?) {
        // Reclaiming a failed share's last pane frees its slot before we consider evicting another panel.
        guard claimTerminal(terminal, for: nil), let number = allocateNumber() else { return }
        let share = makeShare(number: number)
        shares.append(share)
        shares.sort { $0.number < $1.number }
        share.begin(with: terminal, anchor: window)
    }

    /// Cover the picker and the interval before the first share exists with
    /// the same lock, sleep and termination cancellation as an active phone.
    func chooseBackground(timeoutInterval: TimeInterval = 120, _ operation: @escaping @MainActor () async -> Void) {
        guard backgroundSelection == nil, activeShares.count < Self.maxShares else { return }
        if observers.isEmpty { installObservers() }
        backgroundSelection = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.backgroundSelection = nil
                if self.shares.isEmpty { self.removeObservers() }
            }
            // The review alert runs a nested modal loop. Its deadline also applies
            // while the workspace writer is reserved and the owner is deciding.
            let timeout = Timer(fire: Date(timeIntervalSinceNow: timeoutInterval), interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.backgroundSelection?.cancel() }
            }
            RunLoop.main.add(timeout, forMode: .modalPanel)
            RunLoop.main.add(timeout, forMode: .default)
            defer { timeout.invalidate() }
            if !Task.isCancelled { await operation() }
        }
    }

    func startBackground(_ lease: RemoteWorkspaceLease, mount: @escaping (WorkspaceOpening) throws -> Void) throws {
        try lease.claim()
        guard !Task.isCancelled, lease.ready, let number = allocateNumber() else {
            lease.release()
            throw AkittyError.core("Check the workspace connection and the four-phone sharing limit.")
        }
        let share = makeShare(number: number)
        shares.append(share)
        shares.sort { $0.number < $1.number }
        share.begin(background: lease, mount: mount)
    }

    /// Starts a share of this pane. During a share it only shows a panel: giving a phone
    /// another pane takes an explicit `add` or `startAnother`.
    func start(for terminal: TerminalView, anchor window: NSWindow?) {
        if activeShares.isEmpty {
            // Refuse first: a pane that cannot be shared must not cost the user an open Retry panel.
            guard !terminal.isShutdown, !terminal.isBackgroundPhonePane else { return }
            guard terminal.canShareWithPhone else {
                presentWorkspaceAlert(window)
                return
            }
            for share in shares where !share.isFailed { share.stop() }
            beginShare(for: terminal, anchor: window)
            return
        }
        if let owner = share(for: terminal) {
            owner.show(anchor: window)
        } else {
            show(anchor: window)
        }
    }

    /// Stops one share, leaving the others running. No-op when it is not in `shares`.
    func stop(_ share: RemoteShare) {
        guard shares.contains(where: { $0 === share }) else { return }
        share.stop()
    }

    /// Stops what is being shared now. A failed share keeps its panel, so its Retry stays available.
    func stopActive() {
        backgroundSelection?.cancel()
        for share in activeShares { share.stop() }
    }

    /// Stops every share, including failed ones. During app termination all tunnels wait together.
    func stop(terminating: Bool = false) {
        backgroundSelection?.cancel()
        let all = shares
        if terminating {
            let tunnels = all.compactMap { $0.stop(terminating: true) }
            guard !tunnels.isEmpty else { return }
            let box = TunnelBox(tunnels: tunnels)
            DispatchQueue.concurrentPerform(iterations: box.tunnels.count) { index in
                box.tunnels[index].stopForTermination()
            }
        } else {
            for share in all { share.stop() }
        }
    }

    /// Shows every active share's panel; the first takes the keyboard. With no active share,
    /// shows any panel that exists.
    func show(anchor window: NSWindow?) {
        let active = activeShares
        let targets = active.isEmpty ? shares.filter(\.hasPanel) : active
        var first = true
        for share in targets {
            share.show(anchor: window, takingKeyboard: first)
            first = false
        }
    }

    nonisolated static func paneIDComesBefore(_ lhs: String, _ rhs: String) -> Bool {
        let left = Int(lhs) ?? .max
        let right = Int(rhs) ?? .max
        return left == right ? lhs < rhs : left < right
    }

    private func makeShare(number: Int) -> RemoteShare {
        RemoteShare(
            number: number,
            candidates: candidates,
            makeTunnel: makeTunnel,
            namedTunnel: namedTunnel,
            makeNamedTunnel: makeNamedTunnel,
            otherShareUsesNamedTunnel: { [weak self] share in
                guard let self else { return false }
                return self.shares.contains { $0 !== share && $0.isActive && $0.namedHostname != nil }
            },
            assets: assets,
            makeReadiness: makeReadiness,
            cloudflared: cloudflared,
            onChange: { [weak self] in self?.shareDidChange() },
            claimTerminal: { [weak self] share, terminal in
                self?.claimTerminal(terminal, for: share) ?? false
            },
            otherShareNumber: { [weak self] share, terminal in
                self?.otherShareNumber(for: terminal, excluding: share)
            },
            panelNumber: { [weak self] share in
                self?.panelNumber(for: share)
            }
        )
    }

    /// At capacity, reuse an ended panel before discarding a failed share's Retry option.
    private func allocateNumber() -> Int? {
        var used = Set(shares.map(\.number))
        if let free = (1...Self.maxShares).first(where: { !used.contains($0) }) { return free }
        let inactive = shares.filter { !$0.isActive }
        guard let victim = inactive.first(where: { !$0.isFailed }) ?? inactive.first else { return nil }
        stop(victim)
        used = Set(shares.map(\.number))
        return (1...Self.maxShares).first(where: { !used.contains($0) })
    }

    /// Makes `terminal` available to `share`: refuses when another active share owns it and
    /// releases it from every inactive share. An inactive failed share left without panes is discarded.
    private func claimTerminal(_ terminal: TerminalView, for share: RemoteShare?) -> Bool {
        if shares.contains(where: { $0 !== share && $0.isActive && $0.contains(terminal) }) { return false }
        let others = shares.filter { $0 !== share && !$0.isActive }
        for other in others where other.holds(terminal) {
            other.release(terminal)
        }
        for other in others where other.isFailed && !other.hasPanes && shares.contains(where: { $0 === other }) {
            stop(other)
        }
        return true
    }

    private func otherShareNumber(for terminal: TerminalView, excluding share: RemoteShare) -> Int? {
        shares.first { $0 !== share && $0.isActive && $0.contains(terminal) }?.number
    }

    private func panelNumber(for share: RemoteShare) -> Int? {
        shares.count > 1 ? share.number : nil
    }

    private func shareDidChange() {
        if shares.contains(where: \.isFinished) {
            shares.removeAll(where: \.isFinished)
        }
        shares.sort { $0.number < $1.number }
        let several = shares.count > 1
        for share in shares { share.panelPhoneNumber = several ? share.number : nil }
        for share in shares { share.refreshOpenPanelPanes() }
        updateAwakeActivity()
        if shares.isEmpty && backgroundSelection == nil {
            removeObservers()
        } else if observers.isEmpty {
            installObservers()
        }
        // A share that starts while nobody is at the Mac is view only from its first frame.
        updateViewOnly()
        notifyChange()
    }

    /// Holds one display-sleep assertion only while at least one share waits for its tunnel address.
    private func updateAwakeActivity() {
        let waiting = shares.contains { share in
            if case .publishingAddress? = share.state { return true }
            return false
        }
        if waiting {
            if awakeActivity == nil { awakeActivity = beginAwake() }
        } else if let activity = awakeActivity {
            awakeActivity = nil
            endAwake(activity)
        }
        // An idle Mac would otherwise sleep or slow the app down and drop the phone.
        if shares.contains(where: \.staysWhileLocked) {
            if keepAliveActivity == nil { keepAliveActivity = beginKeepAlive() }
        } else if let activity = keepAliveActivity {
            keepAliveActivity = nil
            endAwake(activity)
        }
    }

    /// Nobody is at the Mac: end the shares that were not asked to stay and stop input to the rest.
    private func macWentAway() {
        backgroundSelection?.cancel()
        for share in shares where !share.staysWhileLocked { share.stop() }
        updateViewOnly()
    }

    private func updateViewOnly() {
        for share in shares { share.setViewOnly(screenLocked || displayAsleep) }
    }

    private func notifyChange() {
        NotificationCenter.default.post(name: .remoteControlChanged, object: self)
    }

    private func installObservers() {
        removeObservers()
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main, using: handler))
        }
        screenLocked = isScreenLocked()
        displayAsleep = false
        func observe(_ center: NotificationCenter, _ name: Notification.Name,
                     _ body: @escaping @MainActor (RemoteControlController) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { body(self) } }
            })
        }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.displayAsleep = true; $0.macWentAway() }
        observe(workspace, NSWorkspace.screensDidWakeNotification) {
            $0.displayAsleep = false
            // The lock can start with the display off; never trust a wake alone to allow typing.
            $0.screenLocked = $0.screenLocked || $0.isScreenLocked()
            $0.updateViewOnly()
        }
        lockObserver = ScreenLockObserver { [weak self] in self?.screenLockChanged($0) }
    }

    /// Internal so tests need not post the real system notification, which other apps act on.
    func screenLockChanged(_ locked: Bool) {
        screenLocked = locked
        if locked { macWentAway() } else { updateViewOnly() }
    }

    private func removeObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        for token in observers { workspace.removeObserver(token) }
        observers.removeAll()
        lockObserver = nil
    }
}

/// Reports screen lock and unlock at once. The block-based API may hold distributed notifications
/// back while the app is in the background, and input from a phone must stop as soon as the Mac locks.
@MainActor private final class ScreenLockObserver: NSObject {
    private let onChange: (Bool) -> Void

    init(onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        super.init()
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(locked), name: Notification.Name("com.apple.screenIsLocked"),
                           object: nil, suspensionBehavior: .deliverImmediately)
        center.addObserver(self, selector: #selector(unlocked), name: Notification.Name("com.apple.screenIsUnlocked"),
                           object: nil, suspensionBehavior: .deliverImmediately)
    }

    deinit { DistributedNotificationCenter.default().removeObserver(self) }

    @objc private func locked() { onChange(true) }
    @objc private func unlocked() { onChange(false) }
}

/// Carries tunnels across `DispatchQueue.concurrentPerform`'s @Sendable closure.
private struct TunnelBox: @unchecked Sendable {
    let tunnels: [any RemoteTunnel]
}

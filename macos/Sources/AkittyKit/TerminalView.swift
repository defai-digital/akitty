import AppKit
import CoreText
import Darwin
import MetalKit
import QuartzCore
import os

/// A hidden pane refreshes at most this often; also the coalescing window for a deferred wake.
private let hiddenPollInterval: Double = 0.25

/// Opt-in observations for the native pipeline probe; no terminal contents are recorded.
enum NativeUploadResource: String { case bitmap, atlasMask, colourTile, textRows, imageTexture }
/// A frame terminates on the path that produced it: the CPU bitmap path reports `rasterCompleted`,
/// while atlas and layered frames have no CPU terminal and end at `gpuCompleted`. The probe picks
/// one per renderer mode, so it never mixes the two semantics in a comparison. A snapshot with nothing
/// to draw reports `handedOff` alone on either path: the frame on screen already shows that revision.
enum NativeFrameEvent {
    case snapshotStarted, snapshotFinished(UInt64?), rasterStarted(UInt64), rasterReady(UInt64), rasterCompleted(UInt64)
    case uploaded(bytes: Int, full: Bool, resource: NativeUploadResource), handedOff(UInt64)
    case drawStarted(revision: UInt64, frame: UInt64, time: Double), commandCommitted(revision: UInt64, frame: UInt64, time: Double)
    case gpuCompleted(revision: UInt64, frame: UInt64, time: Double), presented(revision: UInt64, frame: UInt64, time: Double)
}

/// Which retained renderer state a frame may trust. The CPU bitmap is only current while the CPU path drew the
/// previous frame, and the atlas composer only while the atlas did; anything else repaints in full. A frame that
/// falls through from the atlas to the CPU must therefore demand a full repaint even when the core reported
/// partial damage, or it would leave rows the atlas drew on screen.
struct RenderReuse: Equatable {
    /// Damage the CPU bitmap path may apply; nil repaints every row.
    let cpuDamage: Set<Int>?
    /// Damage the atlas composer may apply; nil re-encodes every row.
    let textDamage: Set<Int>?
    /// Rows the CPU bitmap path may move, or zero when it has to repaint.
    let cpuScroll: Int

    static func plan(damage: Set<Int>?, scroll: Int, layered: Bool, tryText: Bool,
                     previousLayered: Bool, previousText: Bool) -> RenderReuse {
        // The other path's retained bitmap went stale while this one drew.
        let cpuCurrent = !previousText && layered == previousLayered
        // Image layers retain the full repaint fallback until their scrolls are qualified.
        let cpuDamage = cpuCurrent ? (layered && scroll > 0 ? nil : damage) : nil
        let cpuScroll = cpuCurrent && !layered ? scroll : 0
        // The composer can translate retained rows on an exact pixel scroll and rebuild only damaged rows.
        let textDamage = tryText && previousText ? damage : nil
        return RenderReuse(cpuDamage: cpuDamage, textDamage: textDamage, cpuScroll: cpuScroll)
    }
}

@MainActor public final class TerminalView: NSView, @preconcurrency NSTextInputClient {
    // Repeatedly adding and removing the last wake observer can leave a
    // power notifier behind in AppKit. Register once, on the first workspace.
    private static let wakingPanes = NSHashTable<TerminalView>.weakObjects()
    private static let wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { _ in
        MainActor.assumeIsolated {
            for view in TerminalView.wakingPanes.allObjects { view.workspaceDidWake() }
        }
    }

    // The background owner can revoke queued work before handing the writer to a window.
    private final class Borrow: @unchecked Sendable {
        private let lock = NSLock()
        private var revoked = false
        var active: Bool { lock.withLock { !revoked } }
        func revoke() { lock.withLock { revoked = true } }
    }
    private var phoneBorrow: Borrow?
    var isBackgroundPhonePane: Bool { phoneBorrow != nil }
    private var sessionStorage: TerminalSession?
    public var session: TerminalSession { sessionStorage! }
    public var onExit: (() -> Void)?
    var onWillShutdown: (() -> Void)?
    /// Remote Control receives the merged snapshot after each applied update while sharing.
    var onRemoteSnapshot: ((Snapshot) -> Void)?
    /// Remote Control stops an active share when this pane shuts down.
    var onRemoteShutdown: (() -> Void)?
    private var exitHandled = false
    public private(set) var snapshot: Snapshot?
    public private(set) var health = RendererHealth()
    public var onStatus: ((String) -> Void)?
    /// The same messages as `onStatus`, with the source that decides how the pane shows them.
    var onPaneStatus: ((PaneStatus) -> Void)?
    /// Re-evaluate time-sensitive pane chrome even when the next snapshot is unchanged.
    var onPaneReveal: (() -> Void)?
    /// Keyboard focus entered or left this pane. Called after the responder change settles.
    var onFocusChange: (() -> Void)?
    public var onTitle: ((String) -> Void)?
    /// The program rang the bell (`BEL`); called once per snapshot that carries it.
    public var onBell: (() -> Void)?
    /// Chrome or program-status changes can alter the tab's activity badge.
    var onChrome: ((ChromeDocument?) -> Void)?
    /// The tab mark can change on local input. Keep the last unverified report separate.
    private(set) var lastAgentReport: AgentActivityReceipt?
    private(set) var agentInputHint: AgentInputHint?
    private(set) var agentActivity: AgentActivityReport?
    private var agentActivityRevision: UInt64 = 0
    var agentAttention = AgentAttention()
    var agentTask: AgentTaskPane?
    /// The agent activity changed; the tab may need a different mark.
    var onAgentActivity: (() -> Void)?
    func setAgentActivity(_ value: AgentActivityReport?, receipt: AgentActivityReceipt? = nil) {
        guard !workspaceDisconnectReported || (value == nil && receipt == nil) else { return }
        lastAgentReport = receipt
        agentInputHint = nil
        agentActivityRevision &+= 1
        updateAgentActivity(value)
    }
    private func updateAgentActivity(_ value: AgentActivityReport?) {
        guard value != agentActivity else { return }
        agentActivity = value; onAgentActivity?()
    }
    private var presenter: MetalPresenter?
    /// Internal observation sink, normally nil. The probe owns bounded samples and persistence.
    var onNativeFrameEvent: ((NativeFrameEvent) -> Void)? {
        didSet {
            guard onNativeFrameEvent != nil else {
                presenter?.onDrawStarted = nil; presenter?.onCommitted = nil; presenter?.onPresented = nil
                presenter?.onCompleted = nil; presenter?.onUpload = nil; return
            }
            presenter?.onDrawStarted = { [weak self] revision, frame, time in self?.onNativeFrameEvent?(.drawStarted(revision: revision, frame: frame, time: time)) }
            presenter?.onCommitted = { [weak self] revision, frame, time in self?.onNativeFrameEvent?(.commandCommitted(revision: revision, frame: frame, time: time)) }
            presenter?.onCompleted = { [weak self] revision, frame, time in self?.onNativeFrameEvent?(.gpuCompleted(revision: revision, frame: frame, time: time)) }
            presenter?.onPresented = { [weak self] revision, frame, time in self?.onNativeFrameEvent?(.presented(revision: revision, frame: frame, time: time)) }
            presenter?.onUpload = { [weak self] bytes, full, resource in self?.onNativeFrameEvent?(.uploaded(bytes: bytes, full: full, resource: resource)) }
        }
    }
    private var bitmap: CGContext?
    private let snapshotQueue = DispatchQueue(label: "com.defai.akitty.snapshot", qos: .userInteractive)
    private let rasterQueue = DispatchQueue(label: "com.defai.akitty.raster", qos: .userInteractive)
    /// Serial PTY writes: keystrokes and pastes keep their order without waiting on the main thread for the lock.
    private let inputQueue = DispatchQueue(label: "com.defai.akitty.input", qos: .userInteractive)
    /// Keeps the bitmap between frames; only touched on `rasterQueue`.
    private let rasterizer = GridRasterizer()
    /// The GPU text path's atlas and retained instance rows; also only touched on `rasterQueue`.
    private let textComposer = TextComposer()
    /// Whether the last frame went through the layered Metal path.
    private var lastLayered = false
    /// Whether retained frame state belongs to the glyph atlas, which leaves the CPU bitmap stale.
    private(set) var lastTextFramed = false
    /// Grid rows changed since the last raster started; nil means unknown (repaint everything).
    private(set) var gridDamage = GridDamage()
    private var pendingDamage: Set<Int>? {
        get { gridDamage.rows }
        set { gridDamage = GridDamage(rows: newValue) }
    }
    private var pollInFlight = false
    private var rasterInFlight = false
    private var rasterPending = false
    /// A poll arrived while the raster was drawing; it runs as soon as the frame is handed to the GPU.
    private var pollDeferred = false
    /// A wake arrived while a poll was in flight: that poll may predate the change, so run one more after it.
    private var pollAgain = false
    private var lastLocalInteraction: Double = -.infinity
    private lazy var automaticRefresh = FrameRefresh(interval: { [weak self] in
        guard let self else { return hiddenPollInterval }
        let visible = self.paneVisible
        return Self.refreshInterval(visible: visible,
            focused: self.window?.isKeyWindow == true && self.window?.firstResponder === self,
            recentInput: ProcessInfo.processInfo.systemUptime - self.lastLocalInteraction < 0.1,
            directTerminalUpdates: !visible && self.hasDirectWorkspaceUpdates)
    }, sharedInterval: TerminalView.unfocusedInterval, perform: { [weak self] in self?.poll() })
    /// Trackpad points accumulated towards the next scroll line.
    private var scrollRemainder: CGFloat = 0
    /// Last string published through `onStatus`, so repeated frames do not rewrite the status line.
    /// The last status sent, compared as a whole: the same text from a different source must still go out, or a
    /// program could leave its words wearing the host's style (or hide the host's) by matching its text.
    private var lastStatus: PaneStatus?
    private let imageStore = ImageStore()
    // The snapshot queue loads new pixels. Software requests bitmaps
    // lazily, while Metal reads the converted pixels without making CGImages.
    var imageBitmaps: [UInt32: CGImage] { imageStore.images }
    var imageEntries: [UInt32: ImageStore.Entry] { imageStore.entries }
    private var lastCellPixels: (Int, Int) = (0, 0)
    private static let workspaceRequestLimit = 64
    private var workspaceResizeScheduled = false
    private var workspaceResizePending = false
    private var workspaceResizeDeferred = false
    private var workspaceRequests = 0
    private(set) var workspaceDisconnectReported = false
    private var workspaceSnapshotStale = false
    private var workspaceScreenDeadline: WorkspaceScreenDeadline?
    private(set) var workspaceCounters = WorkspaceCounters()
    var onWorkspaceStateChange: (() -> Void)?
    var hasWorkspaceScreen: Bool { snapshot?.lines.isEmpty == false }
    var workspaceDisplayState: WorkspaceDisplayState? {
        guard session.workspace != nil else { return nil }
        if workspaceDisconnectReported { return .disconnected }
        if workspaceSnapshotStale { return .stale }
        guard let snapshot else { return .connecting }
        if snapshot.error != nil { return .failed }
        if snapshot.exited { return .exited }
        return usesWorkspaceUpdates ? .notifications : .polling
    }
    private var selectionRequest = 0
    private var selectionInFlight = false
    private var selectionMarksHidden = false
    private var pendingSelection: (start: (Int, Int), end: (Int, Int))?
    /// Idle backstop for a missed wakeup; the core drives refreshes in between.
    static let safetyPollInterval: TimeInterval = 1
    private var timer: Timer?
    private var workspaceUpdates: WorkspaceUpdates?
    var sshReview: SSHWorkspaceReview?
    private var usesWorkspaceUpdates = false
    var hasWorkspaceUpdateSource: Bool { usesWorkspaceUpdates }
    var hasDirectWorkspaceUpdates: Bool { usesWorkspaceUpdates && workspaceUpdates?.isDirectTerminalWatcher == true }
    /// Core wakeup pipe: readable whenever the PTY worker advanced the model, so an idle pane sleeps.
    private var wakeSource: TerminalWakeSource?
    private var accessibilityValueTimer: Timer?
    /// Polls at the display rate while frames move; paused, not invalidated, while the view is idle.
    private var refreshLink: CADisplayLink?
    private var renderingWasVisible = false
    /// Bumped every time `releaseRetainedFrames` drops the presenter's textures. A text frame carries atlas
    /// UVs and instance rows into those textures, so a frame composed before a release must never be handed
    /// over afterwards. Observable so a test can prove the release really happened.
    private(set) var releaseGeneration = 0
    /// Uptime seconds of the last changed snapshot or local input. Headless sessions use this to poll for a
    /// following frame; live PTYs already wake through their notification pipe.
    private var lastChange: Double = 0
    private var composition = Composition()
    private var tracking: NSTrackingArea?
    private final class MousePressReport: @unchecked Sendable {
        // Only the input queue reads and writes this after construction.
        var accepted = false
    }
    private enum TrackedMousePress {
        case suppressed
        case report(MousePressReport)
    }
    private var mousePressReports: [Int: TrackedMousePress] = [:]
    private var selectionStart: (Int, Int)?
    private var hasSelection = false
    /// The host does not know `select` with `clear`, so it is not asked again.
    private var selectClearRefused = false
    /// One clear is outstanding; snapshots that still carry marks meanwhile do not queue another.
    private var selectClearInFlight = false
    private var selectionNotificationPending = false
    private var selectedText = ""
    private var pendingClipboard: [String] = []
    private var clipboardPromptOpen = false
    private weak var transferSheet: NSWindow?
    private let suppliedPasteboard: NSPasteboard?
    private var transferPasteboard: NSPasteboard { suppliedPasteboard ?? .general }
    // A workspace needs its first screen before it can accept input.
    // A successful drop or an active IME composition must honor the same rule.
    private var acceptsInteraction: Bool {
        !stopped && !workspaceDisconnectReported && (sessionStorage?.workspace == nil || snapshot != nil)
    }
    // Drops and clipboard answers can arrive before the next disconnect
    // notification. Check the writer once more before accepting them.
    private var acceptsTransfer: Bool { acceptsInteraction && sessionStorage?.workspaceDisconnected == false }
    private var lastBell = Date.distantPast
    private var lastReportedFocus: Bool?
    var focusReportSink: ((Bool) -> Void)?
    var currentFocusState: (() -> Bool)?
    private var lastErrorBeep: TimeInterval = -.infinity
    /// Sound sink shared by terminal bells and error alerts; each plays only when its switch in Settings → Sound is on.
    var playAlertSound: () -> Void = { NSSound.beep() }
    private var lastGrid: (Int, Int) = (0, 0)
    /// Key codes whose press went out as a Kitty escape, so only those get a release.
    private var kittyDown: [UInt16: KittyKeyInput] = [:]
    /// Physical modifier keys currently down; a flags change alone cannot say which one moved.
    private var heldModifierKeys: Set<UInt16> = []
    private var reportedModifierKeys: Set<UInt16> = []
    private var stopped = false
    var isShutdown: Bool { stopped }

    /// Only the current attachment may supply a workspace pane to a phone.
    var phoneShareDisabledReason: String? {
        if stopped { return "This terminal pane has closed." }
        guard session.workspace != nil else { return nil }
        guard session.hasMatchingWorkspaceWriter,
              workspaceDisplayState == .notifications || workspaceDisplayState == .polling
        else { return "Remote Control needs an attached workspace with a live screen and matching writer." }
        return nil
    }

    var canShareWithPhone: Bool { phoneShareDisabledReason == nil }

    func sendFromPhone(_ text: String, paste: Bool) -> RemoteInputResult {
        guard canShareWithPhone, snapshot?.exited != true else { return .unavailable }
        guard sshReview?.current == nil else { return .pendingReview }
        guard snapshot?.control?.agent != true else { return .agentControls }
        guard session.workspace == nil || workspaceRequests < Self.workspaceRequestLimit else { return .unavailable }
        send(paste ? text : RemoteInputMapping.translate(text, appCursor: snapshot?.app_cursor == true), paste: paste)
        return .sent
    }

    func phoneHistory(_ reply: @escaping RemoteSharedPane.HistoryReply) {
        guard canShareWithPhone else { reply(nil); return }
        let session = self.session
        guard session.workspace != nil else { reply(try? session.recentText()); return }
        enqueueWorkspace({ try session.recentText() }) { [weak self] result in
            guard self?.canShareWithPhone == true else { reply(nil); return }
            reply(try? result.get())
        }
    }

    private func retirePhoneShare() {
        let notify = onRemoteShutdown
        onRemoteShutdown = nil
        onRemoteSnapshot = nil
        notify?()
    }
    private let shutdownGroup = DispatchGroup()
    private var fontSize: CGFloat = 14
    private var preferences = TerminalPreferences()
    private let preferenceDefaults: UserDefaults
    /// The profile this pane was opened with. Settings changes re-apply it; a deleted profile falls back to defaults.
    let profileID: UUID?
    /// The resolved starting folder stays with this session even if its profile or Settings later change.
    let startingDirectory: String
    /// The shell the core launched for this pane, resolved as the core does: the configured path, `$SHELL`, `/bin/zsh`.
    let shellPath: String
    /// True when this pane started with shell integration, so the shell reports when its prompt is ready.
    let shellIntegrated: Bool
    /// Counts writes of typed or pasted input, not terminal reports. A launch line waiting for the prompt checks it so it never joins typed text.
    private(set) var inputCount = 0
    /// The colours and cursor the rasterizer draws with, from the effective theme.
    var renderAppearance: RenderAppearance { theme.appearance(cursorStyle: preferences.cursorStyle) }
    /// The effective theme, with Match System resolved against the current system appearance.
    var theme: TerminalTheme { TerminalTheme.resolved(preferences.theme, systemDark: TerminalTheme.systemPrefersDark) }
    private var cachedFont: (name: String, size: CGFloat, font: NSFont, cell: CGSize)?
    private var fontLayout: (name: String, size: CGFloat, font: NSFont, cell: CGSize) {
        if let cachedFont, cachedFont.name == preferences.fontName, cachedFont.size == fontSize { return cachedFont }
        let size = fontSize.isFinite ? min(36, max(9, fontSize)) : 14
        let font = (preferences.fontName == "System Monospaced" ? nil : NSFont(name: preferences.fontName, size: size))
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        // NSString.size(withAttributes:) raised an uncaught CoreText dictionary exception during
        // redraw on macOS 27. A fixed grid needs a glyph advance, not attributed-string layout.
        let face = font as CTFont
        var character: UniChar = 0x4d, glyph: CGGlyph = 0
        let found = CTFontGetGlyphsForCharacters(face, &character, &glyph, 1)
        var advance = CGSize.zero
        if found { CTFontGetAdvancesForGlyphs(face, .horizontal, &glyph, &advance, 1) }
        let width = advance.width.isFinite && advance.width > 0 ? advance.width : size * 0.6
        let height = CTFontGetAscent(face) + CTFontGetDescent(face) + CTFontGetLeading(face) + 4
        let cell = CGSize(width: ceil(min(256, max(1, width))),
                          height: ceil(min(512, max(1, height.isFinite && height > 0 ? height : size + 4))))
        let result = (name: preferences.fontName, size: fontSize, font: font, cell: cell)
        cachedFont = result
        return result
    }
    private var font: NSFont { fontLayout.font }
    public var cellSize: CGSize { fontLayout.cell }
    public override var acceptsFirstResponder: Bool { true }
    public override var isFlipped: Bool { true }
    /// `directory` overrides the Settings starting directory for this terminal only (a folder opened from Finder, Dock or `open -a`).
    /// `profile` names a saved profile whose settings replace the defaults for this pane; nil uses Settings.
    convenience init(headless: Bool = false, forceSoftware: Bool = false, forceShaderFailure: Bool = false, directory: String? = nil, profile: UUID? = nil, restoredText: String? = nil, workspaceSession: TerminalSession? = nil) throws {
        var initial = TerminalPreferences.load().effective(profile: profile)
        if let directory { initial.directory = directory }
        try self.init(headless: headless, forceSoftware: forceSoftware, forceShaderFailure: forceShaderFailure, initial: initial, profile: profile, restoredText: restoredText, workspaceSession: workspaceSession)
    }
    public convenience init(headless: Bool = false, forceSoftware: Bool = false, forceShaderFailure: Bool = false, directory: String? = nil) throws {
        try self.init(headless: headless, forceSoftware: forceSoftware, forceShaderFailure: forceShaderFailure, directory: directory, profile: nil)
    }
    /// The bundled integration directory when the shell the core will launch is bash or zsh and its wrapper is bundled.
    /// Integration is on by default, so any other shell (or a build without the resources) starts as an ordinary login
    /// shell instead of failing; the core resolves an empty shell the same way, from $SHELL then /bin/zsh.
    nonisolated static func integrationDirectory(shell: String, resources: URL?, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let path = shell.isEmpty ? environment["SHELL"] ?? "/bin/zsh" : shell
        let wrapper: String
        switch (path as NSString).lastPathComponent { case "bash": wrapper = "bashrc"; case "zsh": wrapper = ".zshenv"; default: return nil }
        guard let directory = resources?.appendingPathComponent("shell-integration"),
              FileManager.default.fileExists(atPath: directory.appendingPathComponent(wrapper).path) else { return nil }
        return directory.path
    }
    init(headless: Bool, forceSoftware: Bool, forceShaderFailure: Bool, initial: TerminalPreferences, defaults: UserDefaults = .standard, profile: UUID? = nil, restoredText: String? = nil, workspaceSession: TerminalSession? = nil, pasteboard: NSPasteboard? = nil) throws {
        preferenceDefaults = defaults; profileID = profile
        suppliedPasteboard = pasteboard
        startingDirectory = initial.directory.isEmpty ? ProcessInfo.processInfo.environment["HOME"] ?? "/" : initial.directory
        shellPath = DefaultTerminal.resolvedShell(initial.shell)
        let integrationDirectory = workspaceSession == nil && initial.shellIntegration && !headless
            ? Self.integrationDirectory(shell: initial.shell, resources: Bundle.main.resourceURL) : nil
        shellIntegrated = integrationDirectory != nil
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        // NSView must be initialized before a throwing operation can unwind it.
        sessionStorage = try workspaceSession ?? TerminalSession(headless: headless, shell: initial.shell, directory: initial.directory, scrollback: restoredText == nil ? initial.scrollback : max(500, initial.scrollback), shellIntegrationDirectory: integrationDirectory, folderHistory: initial.folderHistory, restoredText: restoredText)
        preferences = initial; fontSize = initial.fontSize
        try syncCoreSettings()
        NotificationCenter.default.addObserver(self, selector: #selector(preferencesChanged), name: .terminalPreferencesChanged, object: nil)
        registerForDraggedTypes(workspaceSession == nil ? [.fileURL, .string] : [.string])
        wantsLayer = true
        do {
            let renderer = try MetalPresenter(forceFailure: forceSoftware || ProcessInfo.processInfo.environment["AKITTY_FORCE_METAL_UNAVAILABLE"] == "1", forceShaderFailure: forceShaderFailure)
            renderer.onFailure = { [weak self] message in self?.renderFailed(message) }
            presenter = renderer
            renderer.clearColor = MetalPresenter.clearColor(for: renderAppearance.backgroundColor)
            renderer.view.autoresizingMask = [.width, .height]
            renderer.view.frame = bounds
            addSubview(renderer.view)
        } catch { renderFailed(error.localizedDescription) }
        // The core wakes the pane when its model changes; a slow safety tick only recovers a lost
        // wakeup and resumes the display link, so an idle pane no longer polls at display cadence.
        scheduleRefreshTimer()
        startWakeSource()
        if let updates = session.makeWorkspaceUpdates() {
            workspaceUpdates = updates
            updates.start { [weak self] active in self?.receiveWorkspaceUpdates(active) }
        }
        if let lifetime = session.workspaceWriterLifetime {
            workspaceScreenDeadline = WorkspaceScreenDeadline { [weak self] in self?.workspacePollDelayed() }
            NotificationCenter.default.addObserver(self, selector: #selector(writerDidEnd), name: WorkspaceConnection.writerEnded, object: lifetime)
            _ = Self.wakeObserver
            Self.wakingPanes.add(self)
        }
        // Un-occluding or un-hiding must not wait for the safety tick.
        NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: NSApplication.didHideNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: NSApplication.didUnhideNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: NSWindow.didMiniaturizeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: NSWindow.didDeminiaturizeNotification, object: nil)
        // Switching apps or windows changes focus without changing the first responder.
        NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged), name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged), name: NSWindow.didResignKeyNotification, object: nil)
        setAccessibilityIdentifier("akitty-terminal")
    }
    /// No window, renderer, resize, settings writes, agent bindings or update subscriptions.
    /// The lease owns the full layout and lends us just the reviewed pane until stop or takeover.
    init(borrowing session: TerminalSession, screen: Snapshot, preferences: TerminalPreferences) {
        preferenceDefaults = .standard
        profileID = nil
        suppliedPasteboard = nil
        startingDirectory = ""
        shellPath = ""
        shellIntegrated = false
        super.init(frame: .zero)
        sessionStorage = session
        self.preferences = preferences
        phoneBorrow = Borrow()
        snapshot = screen
        workspaceScreenDeadline = WorkspaceScreenDeadline { [weak self] in self?.workspacePollDelayed() }
        if let lifetime = session.workspaceWriterLifetime {
            NotificationCenter.default.addObserver(self, selector: #selector(writerDidEnd),
                                                   name: WorkspaceConnection.writerEnded, object: lifetime)
        }
        scheduleRefreshTimer()
    }

    required init?(coder: NSCoder) { nil }
    deinit {
        timer?.invalidate(); refreshLink?.invalidate()
        workspaceUpdates?.cancel()
        NotificationCenter.default.removeObserver(self)
    }
    @objc private func preferencesChanged() {
        // A stopped terminal has no session behind it; a late notification must not surface an error.
        guard !stopped else { return }
        let next = TerminalPreferences.load(from: preferenceDefaults).effective(profile: profileID)
        // Pane zoom is local. Only an explicit change to the saved font size replaces it.
        if next.fontSize != preferences.fontSize { fontSize = next.fontSize }
        preferences = next
        do { try syncCoreSettings() } catch { show(error) }
        // Fonts changed, so cell metrics and CJK glyphs may differ; repaint every row.
        pendingDamage = nil
        resizeTerminal(); redraw()
    }
    public func shutdown(completion: @escaping @Sendable () -> Void = {}) {
        if !stopped {
            sshReview?.stop()
            onWillShutdown?(); onWillShutdown = nil
            retirePhoneShare()
            stopped = true
            if session.workspace != nil { Self.wakingPanes.remove(self) }
            automaticRefresh.invalidate()
            workspaceScreenDeadline = nil
            timer?.invalidate(); timer = nil
            workspaceUpdates?.cancel(); workspaceUpdates = nil
            usesWorkspaceUpdates = false
            accessibilityValueTimer?.invalidate(); accessibilityValueTimer = nil
            stopRefreshLink()
            // The cancel handler closes the duplicate; the core closes its own pipe with the session.
            wakeSource = nil
            cancelTransfers()
            phoneBorrow?.revoke()
            let cleanup = phoneBorrow == nil ? session.prepareClose() : nil, group = shutdownGroup
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                do { try cleanup?() } catch { Logger(subsystem: "com.defai.akitty", category: "pty").error("PTY close failed: \(error.localizedDescription, privacy: .public)") }
            }
        }
        // A second caller (for example Quit during window close) waits for the same cleanup.
        shutdownGroup.notify(queue: .global(qos: .userInitiated), execute: completion)
    }
    public override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(point) ? self : nil }
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The display link belongs to the view's display, so it is dropped with the window.
        if window == nil {
            stopRefreshLink()
            releaseRetainedFrames()
            renderingWasVisible = false
            return
        }
        updatePolling()
        resizeTerminal(); poll(); showClipboardRequest()
        // A pane whose snapshot did not change (the poll answers "unchanged") still gets its bitmap back here.
        redraw()
    }
    private func releaseRetainedFrames() {
        // In-flight commands retain their Metal resources; queued raster work checks visibility before publishing again.
        releaseGeneration += 1
        pendingDamage = nil; bitmap = nil; presenter?.releaseTextures()
        lastTextFramed = false; lastLayered = false
        let rasterizer = self.rasterizer, composer = textComposer
        rasterQueue.async { rasterizer.releaseFrames(); composer.releaseFrames() }
    }
    public override func layout() { super.layout(); presenter?.view.frame = bounds; resizeTerminal(); redraw() }
    // A deselected NSTabView tab leaves the window (see viewDidMoveToWindow); these cover views hidden in place.
    public override func viewDidHide() { super.viewDidHide(); updatePolling() }
    public override func viewDidUnhide() { super.viewDidUnhide(); updatePolling(); poll(); onPaneReveal?(); redraw() }
    /// App un-hide or window occlusion change: resume the display link and refresh at once.
    @objc private func windowKeyChanged(_ note: Notification) {
        guard !stopped, let window, note.object as? NSWindow === window, window.firstResponder === self else { return }
        if note.name == NSWindow.didResignKeyNotification {
            // Key-ups for held keys go to whatever took focus; release them now so none stay stuck.
            releaseHeldKittyKeys()
            reportFocus(false)
        } else {
            reportFocus(window.isKeyWindow)
            lastLocalInteraction = ProcessInfo.processInfo.systemUptime; requestAutomaticRefresh()
        }
    }
    @objc private func visibilityChanged(_ note: Notification) {
        guard !stopped else { return }
        if let changed = note.object as? NSWindow, changed !== window { return }
        updatePolling()
        if paneVisible { poll(); onPaneReveal?(); redraw() }
    }
    // A new backing scale changes the cell's device-pixel size even when the grid does not change.
    public override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); resizeTerminal(); redraw() }
    private var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }
    private func resizeTerminal(afterLayout: Bool = false) {
        guard bounds.width > 20, bounds.height > 20, !stopped else { return }
        if session.workspace != nil {
            // AppKit mounts a tab at full width before adding its siblings.
            // Sending that intermediate geometry would reflow the saved
            // screen and make interactive programs redraw their prompts.
            guard window != nil, !workspaceDisconnectReported else { return }
            if !afterLayout {
                guard !workspaceResizeScheduled else { return }
                workspaceResizeScheduled = true
                DispatchQueue.main.async { [weak self] in
                    self?.workspaceResizeScheduled = false
                    self?.resizeTerminal(afterLayout: true)
                }
                return
            }
        }
        let cols = min(512, max(2, Int((bounds.width - 16) / cellSize.width)))
        let rows = min(256, max(1, min(32768 / cols, Int((bounds.height - 16) / cellSize.height))))
        // Programs sizing graphics ask for cell pixels (CSI 16 t); report device pixels.
        let scale = backingScale
        let pixels = (min(256, max(1, Int((cellSize.width * scale).rounded()))), min(512, max(1, Int((cellSize.height * scale).rounded()))))
        if session.workspace != nil {
            resizeWorkspace(grid: (cols, rows), pixels: pixels)
            return
        }
        if pixels != lastCellPixels, (try? session.call("cell_size", ["width": pixels.0, "height": pixels.1])) != nil { lastCellPixels = pixels }
        guard lastGrid != (cols, rows) else { return }
        lastLocalInteraction = ProcessInfo.processInfo.systemUptime
        wakeSource?.resume()
        do { _ = try session.call("resize", ["cols": cols, "rows": rows]); lastGrid = (cols, rows) }
        catch { show(error) }
    }
    private func resizeWorkspace(grid: (Int, Int), pixels: (Int, Int)) {
        guard !workspaceResizePending, !session.workspaceDisconnected, grid != lastGrid || pixels != lastCellPixels else { return }
        // Layout may not run again after a drag ends. Coalesce unsent geometry
        // until a slot opens without retaining or retrying any user input.
        guard workspaceRequests < Self.workspaceRequestLimit else { workspaceResizeDeferred = true; return }
        let changePixels = pixels != lastCellPixels, changeGrid = grid != lastGrid, session = self.session
        workspaceResizePending = true
        enqueueWorkspace({
            if changePixels { _ = try session.call("cell_size", ["width": pixels.0, "height": pixels.1]) }
            if changeGrid { _ = try session.call("resize", ["cols": grid.0, "rows": grid.1]) }
        }) { [weak self] result in
            guard let self else { return }
            self.workspaceResizePending = false
            guard !self.stopped else { return }
            switch result {
            case .success:
                self.lastCellPixels = pixels
                self.lastGrid = grid
                self.resizeTerminal()
                self.poll()
            case .failure(let error): self.show(error)
            }
        }
    }

    /// Live PTYs poll on core wakes. The display link remains necessary for animation ticks and headless sessions.
    nonisolated static func wantsFastPolling(animating: Bool, hasWakeSource: Bool, changedAt: Double, now: Double) -> Bool {
        if animating { return true }
        return !hasWakeSource && now - changedAt < 1
    }
    private func updatePolling() {
        let visible = paneVisible
        if renderingWasVisible && !visible { releaseRetainedFrames() }
        renderingWasVisible = visible
        setFastPolling(Self.wantsFastPolling(animating: snapshot?.animating == true, hasWakeSource: wakeSource != nil || usesWorkspaceUpdates,
                                            changedAt: lastChange, now: ProcessInfo.processInfo.systemUptime))
    }
    /// The link is only created for a pane that is actually on screen; the safety timer keeps polling otherwise.
    private func setFastPolling(_ fast: Bool) {
        guard fast, !stopped, !workspaceDisconnectReported, paneVisible else { refreshLink?.isPaused = true; return }
        if refreshLink == nil {
            // The link retains its target, so it targets a weak proxy rather than the view itself.
            let link = displayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            refreshLink = link
        }
        refreshLink?.isPaused = false
    }
    /// Whether the display link is active; automatic snapshots may still be coalesced.
    var pollsAtDisplayRate: Bool { refreshLink?.isPaused == false }
    var hasCoreWakeSource: Bool { wakeSource != nil }
    var coreWakePaused: Bool { wakeSource?.paused == true }
    private func stopRefreshLink() { refreshLink?.invalidate(); refreshLink = nil }
    /// A pane nobody can see (background tab, hidden or occluded window) still needs exit, bell and title
    /// updates; it just does not need a snapshot per display refresh.
    /// The last window this pane was seen on screen in; distinguishes ordered-out windows from never-shown ones.
    private weak var shownWindow: NSWindow?
    private var paneVisible: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, NSApp?.isHidden != true, !window.isMiniaturized else { return false }
        // A window that was never ordered front reports no occlusion state; only a shown window the display
        // system says is covered counts as hidden, so an unshown host keeps its display link. Once a window
        // has been on screen, ordering it out (a hidden quick terminal) hides its panes too.
        if window.isVisible { shownWindow = window; return window.occlusionState.contains(.visible) }
        return shownWindow !== window
    }
    /// Cadence of a visible pane the user is not typing in.
    nonisolated static let unfocusedInterval: TimeInterval = 1.0 / 30
    /// Hidden terminal-only local watchers can leave bursts coalesced in the
    /// daemon. Revealing a pane polls immediately, bypassing this interval.
    nonisolated static func refreshInterval(visible: Bool, focused: Bool, recentInput: Bool,
                                            directTerminalUpdates: Bool = false) -> TimeInterval {
        if !visible { return directTerminalUpdates && !recentInput ? 0.5 : hiddenPollInterval }
        return focused || recentInput ? 0 : unfocusedInterval
    }
    func requestAutomaticRefresh() {
        guard !stopped, !workspaceDisconnectReported else { return }
        automaticRefresh.request()
    }
    private func scheduleRefreshTimer() {
        timer?.invalidate()
        // The slow tick also keeps the primary data socket alive while the
        // separate update socket is waiting on an idle PTY.
        let interval = session.workspace == nil ? Self.safetyPollInterval
            : (usesWorkspaceUpdates ? 15 : hiddenPollInterval)
        let next = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.timerTick() }
        }
        // A safety net, not a clock: let the system fire the ticks of idle panes together.
        next.tolerance = interval * 0.1
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }
    private func receiveWorkspaceUpdates(_ active: Bool) {
        guard !stopped, !workspaceDisconnectReported else { return }
        if active { workspaceCounters.notifications &+= 1 }
        if usesWorkspaceUpdates != active {
            if !active { workspaceCounters.fallbackTransitions &+= 1 }
            usesWorkspaceUpdates = active
            scheduleRefreshTimer()
            updatePolling()
            onWorkspaceStateChange?()
        }
        requestAutomaticRefresh()
    }
    private func timerTick() {
        guard !stopped, !workspaceDisconnectReported else { return }
        if session.workspace != nil { workspaceCounters.timerTicks &+= 1 }
        if paneVisible {
            // Occlusion notifications can be coalesced. Redraw the retained
            // snapshot even if the safety poll reports an unchanged revision.
            let needsRedraw = !renderingWasVisible
            if needsRedraw || refreshLink?.isPaused == true { updatePolling() }
            if needsRedraw { redraw() }
        }
        requestAutomaticRefresh()
    }
    private func workspaceDidWake() {
        guard !stopped, !workspaceDisconnectReported else { return }
        // Poll first so a writer lost during sleep retires its watcher
        // before we consider restarting a parked subscription.
        poll()
        guard !stopped, !workspaceDisconnectReported else { return }
        workspaceUpdates?.resumeAfterWake()
        if paneVisible { redraw() }
    }
    @objc private func writerDidEnd(_ note: Notification) {
        // The notification is a hint. Only the transport can end a session.
        if !stopped && session.workspaceDisconnected { reportWorkspaceDisconnect() }
    }
    private func workspacePollDelayed() {
        guard pollInFlight, !stopped, !workspaceDisconnectReported, !workspaceSnapshotStale,
              let snapshot, !snapshot.exited, snapshot.error == nil else { return }
        if session.workspaceDisconnected { reportWorkspaceDisconnect(); return }
        workspaceSnapshotStale = true
        retirePhoneShare()
        publishStatus(WorkspaceDisplayState.delayedInput, kind: .problem)
        onWorkspaceStateChange?()
    }
    private func reportWorkspaceDisconnect() {
        guard !stopped, !workspaceDisconnectReported else { return }
        workspaceDisconnectReported = true
        retirePhoneShare()
        Self.wakingPanes.remove(self)
        workspaceSnapshotStale = false
        workspaceScreenDeadline = nil
        sshReview?.stop()
        onWillShutdown?(); onWillShutdown = nil
        workspaceUpdates?.cancel(); workspaceUpdates = nil
        usesWorkspaceUpdates = false
        timer?.invalidate(); timer = nil
        automaticRefresh.invalidate()
        stopRefreshLink()
        cancelTransfers()
        // Preserve a completed selection for Copy, but retire outstanding
        // coordinates and any input still being composed for the lost writer.
        selectionRequest &+= 1
        selectionStart = nil; pendingSelection = nil; selectionNotificationPending = false
        mousePressReports.removeAll()
        kittyDown.removeAll(); heldModifierKeys.removeAll(); reportedModifierKeys.removeAll()
        if hasMarkedText() { unmarkText() }
        agentAttention = AgentAttention()
        setAgentActivity(nil)
        let detail = hasWorkspaceScreen ? "The last screen is read-only." : WorkspaceDisplayState.noScreen
        publishStatus("Workspace disconnected. \(detail) Choose Shell → Attach Workspace… to reconnect.",
                      kind: .problem, display: WorkspaceDisplayState.disconnected.label(hasScreen: hasWorkspaceScreen), force: true)
        onWorkspaceStateChange?()
    }
    /// Reads the core's "model changed" pipe on the main queue through a duplicate descriptor that the
    /// source's cancel handler closes; the core still owns and closes its own ends with the session.
    private func startWakeSource() {
        // libdispatch requires a monitored descriptor to stay open until the cancel handler runs, but the
        // core closes its pipe on a background queue at shutdown. Watch a private duplicate instead.
        guard let fd = session.duplicateNotifyFD() else { return } // the safety tick still refreshes the pane
        wakeSource = TerminalWakeSource(fd: fd) { [weak self] in self?.wakeFromCore() }
    }
    /// Automatic refreshes retain one trailing poll; explicit user operations
    /// still call poll() directly and keep their existing responsiveness.
    private func wakeFromCore() {
        guard !stopped, let source = wakeSource, !source.paused else { return }
        if !source.drain() { wakeSource = nil }
        if paneVisible { updatePolling() }
        requestAutomaticRefresh()
        // The scheduled poll covers all later model changes. Let the bounded
        // nonblocking pipe collect hints until then instead of waking AppKit for each.
        // A focused pane polls at once, so under heavy output the poll or raster already in
        // flight owes one more poll: until that runs and resumes the source, a wake per
        // worker pass would only set the same flag again.
        if automaticRefresh.hasPendingRefresh || (pollInFlight && pollAgain) || (rasterInFlight && pollDeferred) {
            wakeSource?.pause()
        }
    }
    fileprivate func displayTick(_ link: CADisplayLink) {
        guard !stopped, paneVisible else { link.isPaused = true; return }
        requestAutomaticRefresh()
    }
    public func runAgentCommand(actor: String, command: String) async throws -> (lease: UInt64, dispatch: AgentDispatch) {
        guard session.workspace == nil, let window else { throw AkittyError.core("Command approval requires a local terminal in a window.") }
        let host = AgentCommandHost(session: session)
        return try await host.execute(actor: actor, command: command) { await AgentCommandHost.confirm($0, in: window) }
    }
    @objc public func reclaimAgentControl(_ sender: Any?) {
        if let sshReview {
            sshReview.stop()
            if sender is NSButton { window?.makeFirstResponder(self) }
            return
        }
        if let approval = session.workspaceApproval {
            if sender is NSButton { window?.makeFirstResponder(self) }
            approval.reclaim { [weak self] error in
                guard let self, !self.stopped else { return }
                if let error { self.show(error) }
                self.poll()
            }
            return
        }
        guard session.workspace == nil else { return }
        do {
            try session.reclaimControl()
            if sender is NSButton { window?.makeFirstResponder(self) }
            poll()
        } catch { show(error) }
    }
    public func poll() {
        guard !stopped, !workspaceDisconnectReported else { return }
        // Include changes made during the pause in this snapshot. A change
        // after the drain leaves a fresh wake, even if this poll is deferred.
        if let source = wakeSource, source.paused {
            if source.drain() { source.resume() } else { wakeSource = nil }
        }
        if session.workspaceDisconnected { reportWorkspaceDisconnect(); return }
        // Without the old 30 Hz timer nothing else would pick up a change that landed after this poll's build.
        if pollInFlight { pollAgain = true; return }
        // Under heavy output every vsync would build a snapshot a newer raster immediately drops. Defer it
        // until the raster is handed off, then poll once: the newest frame is never lost.
        if rasterInFlight { pollDeferred = true; return }
        pollInFlight = true
        if let workspaceScreenDeadline, let snapshot, !workspaceSnapshotStale, !snapshot.exited, snapshot.error == nil {
            workspaceScreenDeadline.begin()
        }
        workspaceUpdates?.willSnapshot()
        onNativeFrameEvent?(.snapshotStarted)
        // After a local deselection the core may still consider the same rows
        // highlighted. A diff cannot restore those marks on an identical drag.
        let restoreMarks = selectionMarksHidden && hasSelection
        let notifySelection = selectionNotificationPending ? selectionRequest : nil
        let session = self.session, base = restoreMarks ? nil : snapshot, since = base?.revision, store = imageStore
        let borrow = phoneBorrow
        snapshotQueue.async { [weak self] in
            guard borrow?.active != false else { return }
            let result = Result { try session.snapshot(since: since, base: base) }
            // Pixels are fetched here, off the main thread, before the frame is drawn.
            if borrow == nil, case let .success(.some(next)) = result { store.sync(next.images ?? [], session: session) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.workspaceScreenDeadline?.finish()
                self.pollInFlight = false
                guard !self.stopped else { return }
                self.applySnapshot(result)
                // Only notify accessibility after the poll that follows the
                // selection reply, when the visible range and copied text agree.
                if case .success = result, notifySelection == self.selectionRequest {
                    self.selectionNotificationPending = false
                    NSAccessibility.post(element: self, notification: .selectedTextChanged)
                }
                self.onNativeFrameEvent?(.snapshotFinished((try? result.get())?.revision))
                self.updatePolling()
                if self.pollAgain { self.pollAgain = false; self.poll() }
            }
        }
    }
    /// Applies a preference set the same way a settings change does, including the program-chrome switch.
    func applyPreferences(_ next: TerminalPreferences) {
        guard !stopped else { return }
        preferences = next; fontSize = next.fontSize
        do { try syncCoreSettings() } catch { show(error) }
        resizeTerminal(); redraw()
    }
    /// Session settings the core owns: the program-chrome switch and the colour theme.
    private func syncCoreSettings() throws {
        if session.workspace != nil {
            let session = self.session, chrome = preferences.programChrome, theme = self.theme
            enqueueWorkspace({
                _ = try session.call("program_chrome", ["enabled": chrome])
                _ = try session.call("theme", theme.request)
            }) { [weak self] result in
                do { try result.get(); self?.poll() } catch { self?.show(error) }
            }
        } else {
            _ = try session.call("program_chrome", ["enabled": preferences.programChrome])
            _ = try session.call("theme", theme.request)
        }
        presenter?.clearColor = MetalPresenter.clearColor(for: renderAppearance.backgroundColor)
    }
    func applySnapshot(_ result: Result<Snapshot?, Error>) {
        guard !workspaceDisconnectReported else { return }
        let before = workspaceDisplayState
        defer {
            if before != nil, !workspaceDisconnectReported, before != workspaceDisplayState { onWorkspaceStateChange?() }
        }
        do {
            let next = try result.get()
            if before != nil {
                workspaceCounters.snapshotReplies &+= 1
                workspaceSnapshotStale = false
            }
            if let next {
                if phoneBorrow != nil {
                    snapshot = next
                    if canShareWithPhone { onRemoteSnapshot?(next) }
                    else { retirePhoneShare() }
                    return
                }
                let previous = snapshot
                if previous?.mouse_mode == true, !next.mouse_mode {
                    mousePressReports = mousePressReports.mapValues { _ in .suppressed }
                }
                if next.focus_reporting {
                    if previous?.focus_reporting != true {
                        lastReportedFocus = currentFocusState?() ?? (window?.isKeyWindow == true && window?.firstResponder === self)
                    }
                } else { lastReportedFocus = nil }
                snapshot = next
                // Resize discards core anchors. A screen switch changes the buffer
                // entirely. Neither can keep a drag or its outstanding copy reply.
                let changedGrid = previous.map { $0.cols != next.cols || $0.rows != next.rows || $0.alternate != next.alternate } ?? false
                let lostSelection = changedGrid && hasSelection
                if changedGrid { resetSelection() }
                // Unrelated partial updates can still reuse locally cleared rows.
                if next.partial != true { selectionMarksHidden = false }
                if !hasSelection, snapshot?.clearSelectionMarks() == true {
                    selectionMarksHidden = true
                    // The core still holds a selection this view dropped, such as one left on the other screen.
                    if !selectionInFlight { dropCoreSelection() }
                }
                // Callbacks can synchronously request another redraw; they must never see new cells with old damage.
                gridDamage.merge(next)
                if lostSelection { NSAccessibility.post(element: self, notification: .selectedTextChanged) }
                if previous == nil, session.workspace != nil, next.focus_reporting, !next.exited {
                    reportFocus(currentFocusState?() ?? (window?.isKeyWindow == true && window?.firstResponder === self), force: true)
                }
                // More frames usually follow a changed one: output keeps streaming, an animation advances.
                lastChange = ProcessInfo.processInfo.systemUptime
                // A bare `exit` inherits the last command's status. Any reported shell exit
                // closes its pane; engine/PTY failures remain visible for restart.
                if next.exited, next.error == nil, next.exit_code != nil, !exitHandled {
                    exitHandled = true
                    DispatchQueue.main.async { [weak self] in self?.onExit?() }
                }
                // A turn cannot outlive its shell. Shell readiness is no exit signal here: agents such as Kimi Code
                // draw their own OSC 133 prompt zones while they run.
                if next.exited {
                    sshReview?.stop()
                    agentAttention.report("idle", visible: false)
                    if agentActivity != nil || lastAgentReport != nil { setAgentActivity(nil) }
                }
                publishSnapshotStatus(next)
                // A busy frame arrives at up to 60 Hz and usually repeats the same title and activity; only
                // changes reach the tab strip, which rebuilds chips and the window title on every call.
                if previous?.title != next.title { onTitle?(next.title) }
                if previous?.chrome != next.chrome || previous?.program_status != next.program_status { onChrome?(next.chrome) }
                // Clipboard replacement is latest-request-wins while another
                // prompt is open, keeping the approval queue bounded.
                if let text = next.clipboard.last { pendingClipboard = [text] }
                if next.bell == true { ringBell(); onBell?() }
                let imageOnly = Self.isImageOnlyUpdate(previous: previous, next: next)
                let sameGrid = previous?.cols == next.cols && previous?.rows == next.rows
                redraw(imageOnly: imageOnly, noImages: imageOnly && sameGrid && (previous?.images ?? []).isEmpty && (next.images ?? []).isEmpty)
                updateAccessibility(previous: previous, next: next)
                if let onRemoteSnapshot, let snapshot {
                    if canShareWithPhone { onRemoteSnapshot(snapshot) }
                    else { retirePhoneShare() }
                }
            } else if before == .stale, let snapshot {
                // An unchanged revision also confirms the last screen is current.
                publishSnapshotStatus(snapshot)
            }
            showClipboardRequest()
        } catch {
            if before != nil {
                workspaceCounters.snapshotFailures &+= 1
                if session.workspaceDisconnected { reportWorkspaceDisconnect(); return }
                guard let snapshot else {
                    publishStatus(error.localizedDescription, kind: .problem, display: "Waiting for first screen")
                    return
                }
                // A missed refresh cannot undo a confirmed exit or failure.
                guard !snapshot.exited, snapshot.error == nil else { return }
                workspaceSnapshotStale = true
                retirePhoneShare()
                publishStatus(error.localizedDescription, kind: .problem, display: WorkspaceDisplayState.stale.label)
                if before != .stale { playErrorSound() }
                return
            }
            show(error)
        }
    }
    private func publishSnapshotStatus(_ next: Snapshot) {
        if let error = next.error { publishStatus(error, kind: .problem, display: "Terminal error") }
        else if next.exited { publishStatus("Shell exited (\(next.exit_code.map(String.init) ?? "closed"))", kind: .problem) }
        else if let failure = health.failure { publishStatus("Software rendering: \(failure)", kind: .problem, display: "Software rendering") }
        else if next.control?.agent == true { publishStatus("Agent controls input", kind: .agent) }
        else if let presentation = next.program_status?.presentation ?? next.chrome?.presentation { publishStatus(presentation, kind: .program) }
        else { publishStatus("\(next.cols) cols × \(next.rows) rows", kind: .geometry) }
    }
    private func renderFailed(_ message: String) {
        let replacingPresenter = presenter != nil
        health.fail(message)
        presenter?.view.removeFromSuperview(); presenter = nil
        // The raster queue may still be drawing into this bitmap while draw(_:) runs on main; drop the
        // shared reference so no image is made of a context another queue is mutating.
        bitmap = nil
        pendingDamage = nil
        publishStatus("Software rendering: \(message)", kind: .problem, display: "Software rendering", force: true)
        Logger(subsystem: "com.defai.akitty", category: "renderer").error("Metal disabled: \(message, privacy: .public)")
        needsDisplay = true
        // Ask for one full, non-reused software frame. A failure already on the software path must not
        // re-enter here, or a size the rasterizer rejects would redraw forever.
        if replacingPresenter { redraw() }
    }
    /// Publishing is skipped when the text repeats: the status line is part of the per-frame hot path.
    /// `display` is the shorter text the pane's status capsule shows when it differs from the full message.
    private func publishStatus(_ text: String, kind: PaneStatus.Kind, display: String? = nil, force: Bool = false) {
        // Nothing was delivered before the host installed its callback, so a later identical message must still go out.
        let status: PaneStatus
        if workspaceSnapshotStale, !workspaceDisconnectReported, kind == .problem || kind == .agent {
            let reclaim = session.workspaceApproval?.connected == true
            status = PaneStatus(text: "Stale screen. Current input control is unknown. \(text)",
                                kind: reclaim ? .agent : .problem, display: WorkspaceDisplayState.stale.label)
        } else if !workspaceDisconnectReported, let control = snapshot?.control, control.agent, kind == .agent || kind == .problem {
            let label = control.trustedAgentName.map { "Trusted agent · \($0)" } ?? "Agent controls input"
            let message = (control.trustedAgentName.map { "Auto-approved for \($0). Trusted agent controls input." } ?? "Agent controls input (\(control.owner)).")
                + " Reclaim returns input while the process keeps running."
            // A terminal problem and its details stay visible alongside the input control action.
            status = kind == .problem
                ? PaneStatus(text: "\(message) \(text)", kind: .agent, display: "\(label) · \(display ?? text)")
                : PaneStatus(text: message, kind: .agent, display: label)
        } else {
            status = PaneStatus(text: text, kind: kind, display: display)
        }
        guard onStatus != nil || onPaneStatus != nil, force || status != lastStatus else { return }
        lastStatus = status
        onStatus?(status.text)
        onPaneStatus?(status)
    }
    /// A partial snapshot with no dirty rows and an identical cursor carries only image changes (a generation
    /// bump, placements moved, added or removed): the text layers are still valid, so no CPU raster is needed.
    /// A scrolled partial always moved text rows, even with an empty `dirty` set.
    nonisolated static func isImageOnlyUpdate(previous: Snapshot?, next: Snapshot) -> Bool {
        guard let previous, next.partial == true, next.shift == nil, let dirty = next.dirty, dirty.isEmpty,
              previous.cursor.row == next.cursor.row, previous.cursor.col == next.cursor.col,
              previous.cursor.visible == next.cursor.visible else { return false }
        return true
    }
    private func canPublishRaster(appearance: RenderAppearance, generation: Int, scale: CGFloat) -> Bool {
        // Theme, backing scale or texture ownership can change while the raster queue draws.
        // Rebuild from full damage so the replacement has pixels and atlas entries for the new surface.
        guard appearance == renderAppearance, generation == releaseGeneration, scale == backingScale else {
            pendingDamage = nil
            redraw()
            flushDeferredPoll()
            return false
        }
        return true
    }
    private func redraw(imageOnly: Bool = false, noImages: Bool = false) {
        guard let snapshot, bounds.width > 0, bounds.height > 0, !stopped else { return }
        // Hidden panes still apply snapshot side effects, but retain no pixels and do no raster work.
        // Visibility restoration redraws the latest snapshot in full.
        guard paneVisible else { pendingDamage = nil; return }
        // A title, bell, mode or status revision with no rows, cursor or images to draw: the frame on screen
        // is already this one. Of a snapshot the renderers read only cells, the cursor and images; a change
        // of size, scale, theme, visibility or composition calls redraw() itself or leaves damage pending.
        // A raster in flight may still be refused and ask for a full repaint, so it keeps the ordinary path.
        if imageOnly, noImages, pendingDamage == [], gridDamage.scroll == 0, !lastLayered, !rasterInFlight {
            onNativeFrameEvent?(.handedOff(snapshot.revision))
            return
        }
        // An image-only frame goes straight to the GPU: new placements and textures, redraw, no text work.
        if imageOnly, let presenter, presenter.layered, !(snapshot.images ?? []).isEmpty, pendingDamage == [], !rasterInFlight {
            do {
                presenter.startFrame(revision: snapshot.revision)
                try presenter.updateImages(placements: snapshot.images ?? [], pixels: imageEntries,
                                           grid: GridGeometry(cols: snapshot.cols, rows: snapshot.rows, cell: cellSize, scale: backingScale))
                onNativeFrameEvent?(.handedOff(snapshot.revision))
            } catch { renderFailed(error.localizedDescription) }
            return
        }
        if rasterInFlight { rasterPending = true; return }
        rasterInFlight = true; rasterPending = false
        let size = bounds.size, scale = backingScale
        let fontName = font.fontName, fontSize = font.pointSize, cells = cellSize, cjkFontName = preferences.cjkFont, marked = composition.text
        // With Metal, frames that show images split the text into two layers and let the GPU composite each image from
        // its own texture, so an animation frame re-uploads one texture instead of repainting the window. Frames without
        // images (and the software fallback) keep the single bitmap.
        let layered = presenter != nil && !(snapshot.images ?? []).isEmpty
        // The composer checks content and geometry on the raster queue; the main thread only rules out
        // paths it cannot take. A refusal still falls through to the CPU plan computed here.
        let tryText = presenter != nil && !layered && marked.isEmpty
        let plan = RenderReuse.plan(damage: pendingDamage, scroll: gridDamage.scroll, layered: layered,
                                    tryText: tryText, previousLayered: lastLayered,
                                    previousText: lastTextFramed)
        lastLayered = layered
        let damage = plan.cpuDamage, textDamage = plan.textDamage, scroll = plan.cpuScroll, textScroll = gridDamage.scroll
        let rasterizer = self.rasterizer, composer = textComposer, images = layered ? [:] : imageBitmaps, appearance = renderAppearance
        // Reuse the bitmap only when the GPU path copies it out before the next frame starts drawing into it.
        let reuse = presenter != nil
        let grid = GridGeometry(cols: snapshot.cols, rows: snapshot.rows, cell: cells, scale: scale)
        let generation = releaseGeneration
        pendingDamage = []
        // Observers may apply another snapshot synchronously; the old frame now owns its captured state and damage.
        onNativeFrameEvent?(.rasterStarted(snapshot.revision))
        rasterQueue.async { [weak self] in
            if tryText, let frame = composer.compose(snapshot: snapshot, damage: textDamage, size: size, scale: scale,
                                                      fontName: fontName, fontSize: fontSize, cell: cells,
                                                      cjkFontName: cjkFontName, appearance: appearance, deferPublication: true,
                                                      scroll: textScroll) {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.rasterInFlight = false
                    self.onNativeFrameEvent?(.rasterReady(snapshot.revision))
                    guard !self.stopped, self.canPublishRaster(appearance: appearance, generation: generation, scale: scale) else { return }
                    if size == self.bounds.size, self.paneVisible, let presenter = self.presenter {
                        do {
                            presenter.startFrame(revision: snapshot.revision)
                            try presenter.updateText(frame, grid: grid)
                            self.rasterQueue.async { composer.acknowledgePublication() }
                            self.lastTextFramed = true
                            self.onNativeFrameEvent?(.handedOff(snapshot.revision))
                        } catch { self.pendingDamage = nil; self.renderFailed(error.localizedDescription) }
                    } else { self.pendingDamage = nil }
                    if self.rasterPending { self.redraw() }
                    self.flushDeferredPoll()
                }
                return
            }
            if layered {
                let result = Result { try rasterizer.renderLayers(snapshot: snapshot, damage: damage, size: size, scale: scale, fontName: fontName, fontSize: fontSize, cellSize: cells, composition: marked, cjkFontName: cjkFontName, appearance: appearance) }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.rasterInFlight = false; self.lastTextFramed = false
                    self.onNativeFrameEvent?(.rasterReady(snapshot.revision))
                    guard !self.stopped, self.canPublishRaster(appearance: appearance, generation: generation, scale: scale) else { return }
                    do {
                        let frame = try result.get()
                        // A frame that finished after the pane left its window would re-retain the pixels just released.
                        if size == self.bounds.size, self.paneVisible, let presenter = self.presenter {
                            presenter.startFrame(revision: snapshot.revision)
                            try presenter.updateLayers(background: frame.background, foreground: frame.foreground, damage: frame.damage, grid: grid,
                                                       placements: self.snapshot?.images ?? snapshot.images ?? [], pixels: self.imageEntries)
                            self.lastTextFramed = false
                            self.onNativeFrameEvent?(.handedOff(snapshot.revision))
                        } else { self.pendingDamage = nil }
                    } catch { self.pendingDamage = nil; self.renderFailed(error.localizedDescription) }
                    if self.rasterPending { self.redraw() }
                    self.flushDeferredPoll()
                }
                return
            }
            let result = Result { try rasterizer.render(snapshot: snapshot, damage: damage, scroll: scroll, size: size, scale: scale, fontName: fontName, fontSize: fontSize, cellSize: cells, composition: marked, cjkFontName: cjkFontName, images: images, reuse: reuse, appearance: appearance) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.rasterInFlight = false; self.lastTextFramed = false
                self.onNativeFrameEvent?(.rasterReady(snapshot.revision))
                guard !self.stopped, self.canPublishRaster(appearance: appearance, generation: generation, scale: scale) else { return }
                do {
                    let frame = try result.get()
                    if size == self.bounds.size, self.paneVisible {
                        self.bitmap = frame.context
                        self.lastTextFramed = false
                        if let presenter = self.presenter {
                            do {
                                presenter.startFrame(revision: snapshot.revision)
                                try presenter.update(bitmap: frame.context, damage: frame.damage)
                                self.onNativeFrameEvent?(.handedOff(snapshot.revision))
                            } catch { self.renderFailed(error.localizedDescription) }
                        }
                        self.needsDisplay = true
                        self.onNativeFrameEvent?(.rasterCompleted(snapshot.revision))
                    } else { self.pendingDamage = nil }
                } catch { self.pendingDamage = nil; self.renderFailed(error.localizedDescription) }
                if self.rasterPending { self.redraw() }
                self.flushDeferredPoll()
            }
        }
    }
    /// Runs the poll that arrived mid-raster, after the frame was handed off: no frame is dropped.
    private func flushDeferredPoll() {
        guard pollDeferred else { return }
        pollDeferred = false; poll()
    }
    public override func draw(_ dirtyRect: NSRect) {
        guard presenter == nil else { return }
        NSColor(cgColor: renderAppearance.backgroundColor)?.setFill(); bounds.fill()
        if let image = bitmap?.makeImage(), let context = NSGraphicsContext.current?.cgContext {
            context.saveGState(); context.translateBy(x: 0, y: bounds.height); context.scaleBy(x: 1, y: -1)
            context.draw(image, in: bounds); context.restoreGState()
        }
    }
    /// One beep per second at most, so a program that rings in a loop cannot make noise continuously.
    private func ringBell() {
        guard preferences.audibleBell, Date().timeIntervalSince(lastBell) >= 1 else { return }
        lastBell = Date(); playAlertSound()
    }
    /// The error sound, off by default and rate-limited like the bell.
    private func playErrorSound() {
        let now = ProcessInfo.processInfo.systemUptime
        guard preferences.errorSound, now - lastErrorBeep >= 1 else { return }
        lastErrorBeep = now; playAlertSound()
    }
    /// Reports a failure. The beep is rate-limited like the bell: a snapshot that keeps failing (an oversized
    /// screen, too many image fragments) fails on every display-rate poll and must not beep continuously.
    func show(_ error: Error) {
        if !stopped && session.workspaceDisconnected { reportWorkspaceDisconnect(); return }
        publishStatus(error.localizedDescription, kind: .failure, force: true)
        playErrorSound()
    }
    /// Typing answers an agent's waiting prompt, and Escape or Ctrl-C interrupts its turn. Agents report neither
    /// through hooks, so the tab would otherwise keep saying "waiting" or "working" until the next turn ends.
    private func noteAgentInput(interrupt: Bool) {
        guard var activity = agentActivity else { return }
        switch activity.state {
        case .waiting:
            agentInputHint = interrupt ? .interrupt : .input
            agentAttention.report("working", visible: true)
            if interrupt { updateAgentActivity(nil) } else { activity.state = .working; updateAgentActivity(activity) }
        case .working:
            if interrupt { agentInputHint = .interrupt; updateAgentActivity(nil) }
        case .error: break
        }
    }
    /// `report` marks bytes the terminal reports on its own (focus changes, key and modifier releases), not typed input.
    public func send(_ text: String, paste: Bool = false, report: Bool = false) {
        guard acceptsInteraction else { return }
        if !report { inputCount &+= 1 }
        // One serial queue keeps keystrokes and pastes in order without blocking main on the model lock.
        lastLocalInteraction = ProcessInfo.processInfo.systemUptime
        wakeSource?.resume()
        let session = self.session
        // Plain and kitty-keyboard encodings of Escape and Ctrl-C.
        let interrupt = !report && !paste && agentActivity != nil && ["\u{1b}", "\u{3}", "\u{1b}[27u", "\u{1b}[99;5u"].contains(text)
        if !report, !text.isEmpty, agentActivity?.state == .waiting || (interrupt && agentActivity?.state == .working) {
            let revision = agentActivityRevision
            write({ try session.input(text, paste: paste) }, accepted: { [weak self] in
                guard let self, !self.stopped, self.agentActivityRevision == revision else { return }
                self.noteAgentInput(interrupt: interrupt)
            })
        } else {
            write({ try session.input(text, paste: paste) })
        }
        // A live PTY wake brings the echo; headless sessions retain recent-change display polling.
        lastChange = ProcessInfo.processInfo.systemUptime
        updatePolling()
    }
    /// Runs one PTY write off the main thread; a failure comes back on main unless the view already stopped.
    private func write(_ body: @escaping @Sendable () throws -> Void, accepted: (@MainActor @Sendable () -> Void)? = nil) {
        if session.workspace != nil {
            enqueueWorkspace(body) { [weak self] result in
                do { try result.get(); accepted?(); self?.poll() }
                catch { self?.reportWriteFailure(error) }
            }
            return
        }
        inputQueue.async { [weak self] in
            do {
                try body()
                if let accepted { DispatchQueue.main.async { accepted() } }
            }
            catch { DispatchQueue.main.async { self?.reportWriteFailure(error) } }
        }
    }
    private func enqueueWorkspace<Value: Sendable>(
        _ action: @escaping @Sendable () throws -> Value,
        completion: @escaping @MainActor @Sendable (Result<Value, Error>) -> Void
    ) {
        let disconnected = workspaceDisconnectReported || session.workspaceDisconnected
        guard !disconnected, workspaceRequests < Self.workspaceRequestLimit else {
            if !disconnected { workspaceCounters.queueRejections &+= 1 }
            completion(.failure(AkittyError.core(disconnected
                ? "Workspace disconnected. Choose Shell → Attach Workspace… to reconnect."
                : "Workspace input queue is full.")))
            return
        }
        workspaceRequests += 1
        let borrow = phoneBorrow
        inputQueue.async { [weak self] in
            let result = Result {
                guard borrow?.active != false else {
                    throw AkittyError.core("Workspace disconnected. Choose Shell → Attach Workspace… to reconnect.")
                }
                return try action()
            }
            DispatchQueue.main.async {
                if let self {
                    self.workspaceRequests -= 1
                    if !self.stopped, self.workspaceResizeDeferred {
                        self.workspaceResizeDeferred = false
                        self.resizeTerminal()
                    }
                }
                completion(result)
            }
        }
    }

    func terminalRequest(_ op: String, _ values: [String: Any], completion: @escaping @MainActor @Sendable (Result<Data, Error>) -> Void) {
        let session = self.session
        if session.workspace != nil {
            enqueueWorkspace({ try session.call(op, values) }, completion: completion)
        } else {
            completion(Result { try session.call(op, values) })
        }
    }

    private func reportWriteFailure(_ error: Error) {
        guard !stopped else { return }
        show(error)
    }
    /// Kitty keyboard protocol: bytes for this event when the running program asked for them.
    private func kittyKey(_ event: NSEvent, type: KittyEventType) -> KittyKeyResult {
        let flags = Int(snapshot?.kitty_flags ?? 0)
        guard flags != 0, !hasMarkedText(),
              let input = KittyKeyInput(event: event, optionAsAlt: preferences.optionAsAlt, type: type) else { return .legacy }
        // With "all keys as escape codes", plain text from an input method (Japanese, Chinese…) still has to compose.
        let plain = input.modifiers.subtracting([.shift, .capsLock, .numLock]).isEmpty
        if flags & KittyKeyEncoder.reportAllKeys != 0, plain, input.key != nil,
           inputContext?.selectedKeyboardInputSource?.hasPrefix("com.apple.keylayout.") == false { return .legacy }
        return KittyKeyEncoder.encode(input, flags: flags)
    }
    public override func keyUp(with event: NSEvent) {
        guard var input = kittyDown.removeValue(forKey: event.keyCode) else { super.keyUp(with: event); return }
        // A reported press still needs its release if the input method started composing in between.
        input.event = .release
        input.modifiers = KittyKeyInput.modifiers(of: event.modifierFlags, optionAsAlt: preferences.optionAsAlt)
        if case let .bytes(bytes) = KittyKeyEncoder.encode(input, flags: Int(snapshot?.kitty_flags ?? 0)) {
            send(String(decoding: bytes, as: UTF8.self), report: true)
        } else { super.keyUp(with: event) }
    }
    public override func flagsChanged(with event: NSEvent) {
        guard acceptsInteraction else { return }
        let flags = Int(snapshot?.kitty_flags ?? 0)
        guard let modifier = KittyKeyEncoder.modifier(forKeyCode: event.keyCode) else { super.flagsChanged(with: event); return }
        // Per physical key: with both Shifts down, releasing one leaves the aggregate flag set. A key we
        // never saw go down (pressed before the view had focus) falls back to the aggregate state.
        let mods = KittyKeyInput.modifiers(of: event.modifierFlags, optionAsAlt: preferences.optionAsAlt)
        let pressed: Bool
        if heldModifierKeys.remove(event.keyCode) != nil { pressed = false }
        else { pressed = event.modifierFlags.contains(Self.nativeFlag(for: modifier)); if pressed { heldModifierKeys.insert(event.keyCode) } }
        let shouldReport = pressed ? !hasMarkedText() : reportedModifierKeys.remove(event.keyCode) != nil
        guard flags & KittyKeyEncoder.reportAllKeys != 0, shouldReport else { super.flagsChanged(with: event); return }
        if case let .bytes(bytes) = KittyKeyEncoder.encodeModifier(keyCode: event.keyCode, modifiers: mods, pressed: pressed, flags: flags) {
            if pressed { reportedModifierKeys.insert(event.keyCode) }
            send(String(decoding: bytes, as: UTF8.self), report: true)
        }
    }
    private static func nativeFlag(for modifier: KittyModifiers) -> NSEvent.ModifierFlags {
        if modifier == .shift { return .shift }
        if modifier == .ctrl { return .control }
        if modifier == .alt { return .option }
        return .command
    }
    /// Keys still held when focus leaves would never see their key-up here, so release them now.
    private func releaseHeldKittyKeys() {
        let flags = Int(snapshot?.kitty_flags ?? 0)
        if flags & KittyKeyEncoder.reportEvents != 0 {
            for var input in kittyDown.values {
                input.event = .release
                if case let .bytes(bytes) = KittyKeyEncoder.encode(input, flags: flags) { send(String(decoding: bytes, as: UTF8.self), report: true) }
            }
            if flags & KittyKeyEncoder.reportAllKeys != 0 {
                for code in reportedModifierKeys {
                    if case let .bytes(bytes) = KittyKeyEncoder.encodeModifier(keyCode: code, modifiers: [], pressed: false, flags: flags) { send(String(decoding: bytes, as: UTF8.self), report: true) }
                }
            }
        }
        kittyDown.removeAll(); heldModifierKeys.removeAll(); reportedModifierKeys.removeAll()
    }
    /// Host editing shortcuts take priority over the foreground program's keyboard protocol.
    private func performEditingShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command] else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "v": paste(nil); return true
        case "c": copy(nil); return true
        default: return false
        }
    }
    /// ⌘Z and ⇧⌘Z belong to the pane while it has the keyboard, including for programs using the
    /// Kitty keyboard protocol. The Edit menu's Undo and Redo must not swallow them first.
    private func performTerminalUndoShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.attachedSheet == nil else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers == [.command] || modifiers == [.command, .shift],
              event.charactersIgnoringModifiers?.lowercased() == "z" else { return false }
        keyDown(with: event)
        return true
    }
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, performEditingShortcut(event) { return true }
        if window?.firstResponder === self, performTerminalUndoShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
    public override func keyDown(with event: NSEvent) {
        if performEditingShortcut(event) { return }
        guard acceptsInteraction else { return }
        switch kittyKey(event, type: event.isARepeat ? .repeat : .press) {
        case let .bytes(bytes):
            if let input = KittyKeyInput(event: event, optionAsAlt: preferences.optionAsAlt, type: .press) { kittyDown[event.keyCode] = input }
            send(String(decoding: bytes, as: UTF8.self)); return
        case .none: return
        case .legacy: break
        }
        // A ⌘ chord no menu item took has nothing left to do: AppKit's only response is the system beep,
        // which is an error sound and stays quiet unless the user turned error sounds on.
        if event.modifierFlags.contains(.command) { playErrorSound(); return }
        if event.keyCode == 51, !hasMarkedText() {
            send(legacyBackspace(event.modifierFlags)); return
        }
        if event.modifierFlags.contains(.control), !hasMarkedText(), let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first,
           let text = Self.legacyControlKey(scalar, optionAsAlt: preferences.optionAsAlt, optionPressed: event.modifierFlags.contains(.option)) {
            send(text); return
        }
        let app = snapshot?.app_cursor == true
        let arrows: [UInt16: String] = [123: "D", 124: "C", 125: "B", 126: "A"]
        if let code = arrows[event.keyCode], !hasMarkedText() {
            let modifiers = event.modifierFlags
            let mask = (modifiers.contains(.shift) ? 1 : 0) + (modifiers.contains(.option) ? 2 : 0) + (modifiers.contains(.control) ? 4 : 0)
            send(mask > 0 ? "\u{1b}[1;\(mask + 1)\(code)" : "\u{1b}\(app ? "O" : "[")\(code)"); return
        }
        if !hasMarkedText(), let text = Self.legacyEditingKey(keyCode: event.keyCode, modifiers: event.modifierFlags, appCursor: app) {
            send(text); return
        }
        let special: [UInt16: String] = [36: "\r", 76: "\r", 48: "\t", 53: "\u{1b}"]
        if !hasMarkedText(), let text = special[event.keyCode] {
            let sequence = event.keyCode == 48 && event.modifierFlags.contains(.shift) ? "\u{1b}[Z" : text
            send(preferences.optionAsAlt && event.modifierFlags.contains(.option) ? "\u{1b}" + sequence : sequence); return
        }
        if preferences.optionAsAlt, event.modifierFlags.contains(.option), !hasMarkedText(), let text = event.charactersIgnoringModifiers, !text.isEmpty {
            send("\u{1b}" + text); return
        }
        interpretKeyEvents([event])
    }
    private func legacyBackspace(_ modifiers: NSEvent.ModifierFlags = []) -> String {
        let backspace = (snapshot?.backarrow_key == true) != modifiers.contains(.control)
        let prefix = preferences.optionAsAlt && modifiers.contains(.option) ? "\u{1b}" : ""
        return prefix + (backspace ? "\u{8}" : "\u{7f}")
    }
    nonisolated static func legacyControlKey(_ scalar: Unicode.Scalar, optionAsAlt: Bool, optionPressed: Bool) -> String? {
        let value = scalar.value, sequence: String
        // Ctrl+Backspace (DEL) is ^H, as in xterm and kitty; 0x7F & 0x1F would be ^_ (undo in readline).
        if value == 127 { sequence = "\u{8}" }
        else if value >= 64 && value <= 126 { sequence = String(UnicodeScalar(value & 0x1f)!) }
        else if scalar == " " { sequence = "\0" }
        else { return nil }
        return optionAsAlt && optionPressed ? "\u{1b}" + sequence : sequence
    }
    /// xterm encoding for editing and function keys: Shift, Option and Control add a modifier
    /// parameter (`CSI 1;5H`, `CSI 5;2~`), and Home/End follow application cursor mode.
    nonisolated static func legacyEditingKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, appCursor: Bool) -> String? {
        let tilde: [UInt16: Int] = [114: 2, 117: 3, 116: 5, 121: 6, 96: 15, 97: 17, 98: 18, 100: 19, 101: 20, 109: 21, 103: 23, 111: 24,
                                    105: 25, 107: 26, 113: 28, 106: 29, 64: 31, 79: 32, 80: 33, 90: 34]
        let letter: [UInt16: Character] = [115: "H", 119: "F", 122: "P", 120: "Q", 99: "R", 118: "S"]
        let mask = (modifiers.contains(.shift) ? 1 : 0) + (modifiers.contains(.option) ? 2 : 0) + (modifiers.contains(.control) ? 4 : 0)
        if let number = tilde[keyCode] { return mask > 0 ? "\u{1b}[\(number);\(mask + 1)~" : "\u{1b}[\(number)~" }
        guard let final = letter[keyCode] else { return nil }
        if mask > 0 { return "\u{1b}[1;\(mask + 1)\(final)" }
        // F1-F4 are always SS3; Home and End use it only in application cursor mode.
        return keyCode == 115 || keyCode == 119 ? "\u{1b}\(appCursor ? "O" : "[")\(final)" : "\u{1b}O\(final)"
    }
    public override func doCommand(by selector: Selector) {
        if hasMarkedText() {
            if selector == #selector(cancelOperation(_:)) { composition.cancel(); redraw() }
            return
        }
        switch selector {
        case #selector(insertNewline(_:)): send("\r")
        case #selector(deleteBackward(_:)): send(legacyBackspace())
        case #selector(insertTab(_:)): send("\t")
        case #selector(cancelOperation(_:)): composition.cancel(); send("\u{1b}")
        default: break
        }
    }
    public func insertText(_ string: Any, replacementRange: NSRange) {
        guard acceptsInteraction else { return }
        let text = (string as? NSAttributedString)?.string ?? (string as? String ?? "")
        // Only a composition being replaced changes what is on screen; the echo arrives as a snapshot.
        // An extra frame here would sit ahead of that snapshot's poll for every typed character.
        let hadComposition = !composition.text.isEmpty
        send(composition.commit(text))
        if hadComposition { redraw() }
    }
    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard acceptsInteraction else { return }
        composition.mark((string as? NSAttributedString)?.string ?? (string as? String ?? "")); redraw()
    }
    public func unmarkText() { composition.cancel(); redraw() }
    public func hasMarkedText() -> Bool { !composition.text.isEmpty }
    public func markedRange() -> NSRange { hasMarkedText() ? NSRange(location: 0, length: composition.text.utf16.count) : NSRange(location: NSNotFound, length: 0) }
    public func selectedRange() -> NSRange {
        // The core expands both halves of a wide glyph and moves the anchored
        // rows on scroll. The original mouse coordinates do neither.
        guard hasSelection, let snapshot, let first = snapshot.cells.first(where: \.selected),
              let last = snapshot.cells.last(where: \.selected) else { return NSRange(location: NSNotFound, length: 0) }
        let start = snapshot.textOffset(row: first.row, col: first.col)
        let finish = snapshot.textOffset(row: last.row, col: last.col + 1)
        return NSRange(location: start, length: max(0, finish - start))
    }
    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        let text = (snapshot?.text ?? "") as NSString
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
              range.location <= text.length else { return nil }
        let safe = NSRange(location: range.location, length: min(range.length, text.length - range.location))
        actualRange?.pointee = safe; return NSAttributedString(string: text.substring(with: safe))
    }
    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.font, .foregroundColor, .underlineStyle] }
    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range
        let rect = NSRect(x: 8 + CGFloat(snapshot?.cursor.col ?? 0)*cellSize.width, y: 8 + CGFloat(snapshot?.cursor.row ?? 0)*cellSize.height, width: cellSize.width, height: cellSize.height)
        return window?.convertToScreen(convert(rect, to: nil)) ?? rect
    }
    public func characterIndex(for point: NSPoint) -> Int {
        guard let window else { return 0 }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        guard let snapshot else { return 0 }
        let (row, col) = position(local)
        // A hit on the spacer belongs to the same character as the wide lead.
        let trailingHalf = col > 0 && snapshot.cells(in: row).contains { $0.col == col - 1 && $0.wide }
        return snapshot.textOffset(row: row, col: trailingHalf ? col - 1 : col)
    }
    private func position(_ point: NSPoint) -> (Int, Int) {
        Self.cell(at: point, cellSize: cellSize, rows: snapshot?.rows ?? 1, cols: snapshot?.cols ?? 1)
    }
    /// The grid cell under a view point, clamped to the grid. Input methods hand `characterIndex(for:)` arbitrary
    /// screen points, so the clamp happens before the integer conversion, which would trap on a huge or non-finite value.
    nonisolated static func cell(at point: NSPoint, cellSize: CGSize, rows: Int, cols: Int) -> (Int, Int) {
        func index(_ offset: CGFloat, _ extent: CGFloat, _ count: Int) -> Int {
            let last = max(0, count - 1), value = offset / extent
            return value.isFinite ? Int(min(max(0, value), CGFloat(last))) : 0
        }
        return (index(point.y - 8, cellSize.height, rows), index(point.x - 8, cellSize.width, cols))
    }
    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard acceptsInteraction else { return }
        if event.modifierFlags.contains(.command), let snapshot {
            let cell = position(convert(event.locationInWindow, from: nil))
            if let url = snapshot.hyperlink(row: cell.0, col: cell.1) {
                mousePressReports.removeValue(forKey: 0)
                NSWorkspace.shared.open(url); return
            }
        }
        if beginMouseReporting(event, button: 0) { return }
        clearSelection()
        selectionStart = position(convert(event.locationInWindow, from: nil))
        if event.clickCount >= 2, let snapshot, let cell = selectionStart {
            let range = snapshot.selectionColumns(row: cell.0, col: cell.1, wholeLine: event.clickCount >= 3)
            selectCells(from: (cell.0, range.lowerBound), to: (cell.0, range.upperBound - 1))
        }
    }
    public override func mouseDragged(with event: NSEvent) {
        guard !stopped, !continueMouseReporting(event, button: 0) else { return }
        if selectionStart == nil {
            guard snapshot?.mouse_mode != true || event.modifierFlags.contains(.option) else { return }
            selectionStart = position(convert(event.locationInWindow, from: nil))
        }
        if let start = selectionStart { selectCells(from: start, to: position(convert(event.locationInWindow, from: nil))) }
    }
    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        tracking = area; addTrackingArea(area)
    }
    public override func mouseUp(with event: NSEvent) { endMouseReporting(event, button: 0) }
    public override func rightMouseDown(with event: NSEvent) {
        guard !beginMouseReporting(event, button: 2), let menu = menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        guard acceptsTransfer, snapshot?.mouse_mode != true || event.modifierFlags.contains(.option) else { return nil }
        let menu = NSMenu()
        if !selectedText.isEmpty {
            menu.addItem(withTitle: "Copy Selection", action: #selector(copy(_:)), keyEquivalent: "").target = self
        }
        // The fixed Siri phrases resolve ordinary terminals only.
        guard session.workspace == nil else { return menu.items.isEmpty ? nil : menu }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let phrases = NSMenu(title: "Copy Siri Phrase")
        for entry in ShortcutGuideEntry.paneQueries {
            let item = phrases.addItem(withTitle: entry.example, action: #selector(copySiriPhrase(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.id
            if entry.id == ShortcutGuideEntry.terminalStatus.id {
                item.subtitle = "Choose a pane if Siri asks."
                item.setAccessibilityHelp("Siri may ask which pane to check. Right-clicking doesn’t pick a pane for Siri.")
            }
        }
        menu.addItem(withTitle: phrases.title, action: nil, keyEquivalent: "").submenu = phrases
        return menu
    }

    @objc private func copySiriPhrase(_ item: NSMenuItem) {
        guard acceptsTransfer, session.workspace == nil, let id = item.representedObject as? String,
              let entry = ShortcutGuideEntry.paneQueries.first(where: { $0.id == id }) else { return }
        if !entry.copyPhrase(to: transferPasteboard) { show(AkittyError.core("Couldn’t copy the Siri phrase.")) }
    }

    public override func rightMouseDragged(with event: NSEvent) { _ = continueMouseReporting(event, button: 2) }
    public override func rightMouseUp(with event: NSEvent) { endMouseReporting(event, button: 2) }
    public override func otherMouseDown(with event: NSEvent) { _ = beginMouseReporting(event, button: 1) }
    public override func otherMouseDragged(with event: NSEvent) { _ = continueMouseReporting(event, button: 1) }
    public override func otherMouseUp(with event: NSEvent) { endMouseReporting(event, button: 1) }
    public override func mouseMoved(with event: NSEvent) {
        if snapshot?.mouse_motion == true, !event.modifierFlags.contains(.option) { _ = reportMouse(event, button: 35) }
    }
    private func beginMouseReporting(_ event: NSEvent, button: Int) -> Bool {
        mousePressReports.removeValue(forKey: button)
        guard acceptsInteraction else { return true }
        guard snapshot?.mouse_mode == true, !event.modifierFlags.contains(.option) else { return false }
        let report = MousePressReport()
        mousePressReports[button] = reportMouse(event, button: button, press: report, startsPress: true) ? .report(report) : .suppressed
        return true
    }
    private func continueMouseReporting(_ event: NSEvent, button: Int) -> Bool {
        guard let tracked = mousePressReports[button] else { return false }
        if case .report(let press) = tracked, snapshot?.mouse_drag == true {
            _ = reportMouse(event, button: button + 32, press: press)
        }
        return true
    }
    private func endMouseReporting(_ event: NSEvent, button: Int) {
        if case .report(let press)? = mousePressReports.removeValue(forKey: button) {
            _ = reportMouse(event, button: button, release: true, press: press)
        }
    }
    private func reportMouse(_ event: NSEvent, button: Int, release: Bool = false, press: MousePressReport? = nil, startsPress: Bool = false) -> Bool {
        guard let snapshot, snapshot.mouse_mode, acceptsInteraction else { return false }
        let cell = position(convert(event.locationInWindow, from: nil))
        let modifiers = (event.modifierFlags.contains(.shift) ? 4 : 0) + (event.modifierFlags.contains(.control) ? 16 : 0)
        guard let bytes = MouseEncoding.encode(button: button, row: cell.0, col: cell.1, release: release, sgr: snapshot.mouse_sgr, modifiers: modifiers) else { return false }
        // Same serial queue as the keyboard, so press, motion and release reach the program in order.
        let session = self.session
        write({
            // A queued press can fail under a control lease or backpressure.
            if let press, !startsPress, !press.accepted { return }
            _ = try session.call("input_bytes", ["bytes": bytes])
            if startsPress { press?.accepted = true }
        })
        return true
    }
    public override func becomeFirstResponder() -> Bool {
        lastLocalInteraction = ProcessInfo.processInfo.systemUptime; requestAutomaticRefresh()
        reportFocus(window?.isKeyWindow == true)
        notifyFocusChange()
        return true
    }
    public override func resignFirstResponder() -> Bool {
        releaseHeldKittyKeys()
        reportFocus(false)
        notifyFocusChange()
        return true
    }
    func reportFocus(_ focused: Bool, force: Bool = false) {
        guard snapshot?.focus_reporting == true, acceptsInteraction else { lastReportedFocus = nil; return }
        if lastReportedFocus == nil {
            lastReportedFocus = currentFocusState?() ?? (window?.isKeyWindow == true && window?.firstResponder === self)
        }
        guard force || focused != lastReportedFocus else { return }
        lastReportedFocus = focused
        if let focusReportSink { focusReportSink(focused) }
        else { send(focused ? "\u{1b}[I" : "\u{1b}[O", report: true) }
    }
    /// The window's first responder changes only after these overrides return, so observers run on the next turn.
    private func notifyFocusChange() {
        guard onFocusChange != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.onFocusChange?() }
    }
    private func resetSelection() {
        selectionRequest &+= 1
        pendingSelection = nil
        selectionNotificationPending = false
        selectionStart = nil; hasSelection = false; selectedText = ""
    }
    /// Tells the core to forget its selection. While it keeps one, every snapshot resolves the anchors
    /// against scrollback, and scrolling output reads every visible row again instead of the new ones.
    /// A workspace host from before `clear` refuses the request; the cached marks are hidden either way.
    private func dropCoreSelection() {
        guard !stopped, acceptsInteraction, !selectClearRefused, !selectClearInFlight else { return }
        selectClearInFlight = true
        terminalRequest("select", ["clear": true]) { [weak self] result in
            guard let self else { return }
            self.selectClearInFlight = false
            // Only a host that rejects the field is given up on. A full queue or a dropped
            // connection is retried by the next snapshot that still carries marks.
            if case .failure(let error) = result, error.localizedDescription.contains("unknown field") {
                self.selectClearRefused = true
            }
        }
    }
    /// A plain click hides the cached marks at once; the core drops its selection when the request lands.
    private func clearSelection() {
        let hadSelection = hasSelection
        resetSelection()
        if hadSelection || selectionInFlight { dropCoreSelection() }
        if snapshot?.clearSelectionMarks() == true {
            selectionMarksHidden = true
            pendingDamage = nil
            redraw()
        }
        if hadSelection { NSAccessibility.post(element: self, notification: .selectedTextChanged) }
    }
    /// Applies a visible-cell selection and publishes its text. Internal so tests can
    /// exercise selection without synthesising drag events.
    func selectCells(from start: (Int, Int), to end: (Int, Int)) {
        guard acceptsInteraction else { return }
        selectionStart = start
        // Drag events can outpace an SSH round trip. Keep just the latest
        // coordinates so intermediate selections cannot fill the input queue.
        if selectionInFlight {
            pendingSelection = (start, end)
            return
        }
        selectionInFlight = true
        selectionRequest &+= 1
        let request = selectionRequest
        terminalRequest("select", ["start_row": start.0, "start_col": start.1, "end_row": end.0, "end_col": end.1]) { [weak self] result in
            guard let self else { return }
            self.selectionInFlight = false
            if self.session.workspaceDisconnected { self.reportWorkspaceDisconnect(); return }
            if let pending = self.pendingSelection {
                self.pendingSelection = nil
                self.selectCells(from: pending.start, to: pending.end)
                return
            }
            guard self.selectionRequest == request else { return }
            do {
                self.selectedText = (try JSONSerialization.jsonObject(with: result.get()) as? [String: Any])?["text"] as? String ?? ""
                self.hasSelection = true
                self.selectionNotificationPending = true
                self.poll()
            } catch { self.clearSelection(); self.show(error) }
        }
    }
    public override func scrollWheel(with event: NSEvent) {
        guard acceptsInteraction else { return }
        let delta = event.scrollingDeltaY
        // A trackpad may report a non-finite delta; Int() would trap on it.
        guard delta.isFinite, delta != 0 else { return }
        // A line wheel already counts lines; a precision trackpad reports points, so whole lines accumulate and
        // the fraction carries to the next event instead of turning a 3-point nudge into three lines.
        let lines = event.hasPreciseScrollingDeltas
            ? Self.scrollLines(delta: delta, cellHeight: cellSize.height, remainder: &scrollRemainder)
            : (delta > 0 ? max(1, Int(min(delta, 1000))) : min(-1, Int(max(delta, -1000))))
        // Programs receive one wheel report or arrow per scrolled line, not one per event:
        // a trackpad swipe sends dozens of sub-line events.
        let steps = min(abs(lines), 10)
        if snapshot?.mouse_mode == true && !event.modifierFlags.contains(.option) {
            for _ in 0..<steps { _ = reportMouse(event, button: lines > 0 ? 64 : 65) }
            return
        }
        if snapshot?.alternate == true && !event.modifierFlags.contains(.option) {
            guard snapshot?.alternate_scroll != false else { return }
            let arrow = "\u{1b}\(snapshot?.app_cursor == true ? "O" : "[")\(lines > 0 ? "A" : "B")"
            if steps > 0 { send(String(repeating: arrow, count: steps)) }
            return
        }
        guard lines != 0 else { return }
        terminalRequest("scroll", ["lines": lines]) { [weak self] result in
            do { _ = try result.get(); self?.poll() } catch { self?.show(error) }
        }
    }
    /// Points to whole lines of one cell height; the remainder stays for the next event.
    nonisolated static func scrollLines(delta: CGFloat, cellHeight: CGFloat, remainder: inout CGFloat) -> Int {
        guard delta.isFinite, cellHeight.isFinite, cellHeight > 0 else { return 0 }
        remainder += delta
        let whole = (remainder / cellHeight).rounded(.towardZero)
        guard whole.isFinite else { remainder = 0; return 0 }
        let lines = Int(min(1000, max(-1000, whole)))
        remainder = (remainder - CGFloat(lines) * cellHeight).truncatingRemainder(dividingBy: cellHeight)
        return lines
    }
    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard acceptsTransfer, snapshot?.control?.agent != true, sender.draggingSourceOperationMask.contains(.copy),
              (try? dropText(from: sender.draggingPasteboard)) != nil else { return [] }
        return .copy
    }
    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        acceptDrop(from: sender.draggingPasteboard)
    }
    @discardableResult func acceptDrop(from pasteboard: NSPasteboard) -> Bool {
        guard acceptsTransfer else { return false }
        do {
            if try session.workspace == nil ? session.shellState().control?.agent == true : snapshot?.control?.agent == true {
                throw AkittyError.core("Reclaim terminal control before dropping files or text.")
            }
            guard let text = try dropText(from: pasteboard) else { return false }
            window?.makeFirstResponder(self); paste(text); return true
        } catch { show(error); return false }
    }
    private func dropText(from pasteboard: NSPasteboard) throws -> String? {
        if session.workspace != nil {
            guard let text = pasteboard.string(forType: .string), ClipboardPolicy.acceptsText(text) else { return nil }
            return text
        }
        return try DropPolicy.text(from: pasteboard, shell: DefaultTerminal.launchShell(shellPath))
    }
    @objc public func copy(_ sender: Any?) {
        guard !selectedText.isEmpty else { return }
        transferPasteboard.clearContents(); transferPasteboard.setString(selectedText, forType: .string)
    }
    @objc public func paste(_ sender: Any?) {
        guard acceptsTransfer else { return }
        guard let text = transferPasteboard.string(forType: .string), ClipboardPolicy.acceptsText(text) else { publishStatus("Paste requires plain text up to 64 KiB", kind: .notice, force: true); return }
        paste(text)
    }
    /// Sends validated clipboard text. Confirmation defaults on and can be disabled by a saved user choice.
    func paste(_ text: String) {
        guard acceptsTransfer, ClipboardPolicy.acceptsText(text) else { return }
        if let sheet = window?.attachedSheet {
            publishStatus("Finish the current dialog before pasting.", kind: .notice, force: true)
            sheet.makeKeyAndOrderFront(nil)
            return
        }
        if preferences.confirmPaste && ClipboardPolicy.needsPasteConfirmation(text) {
            guard let window else { publishStatus("Paste requires confirmation, but the terminal is not in a window", kind: .notice, force: true); return }
            let alert = NSAlert(); alert.messageText = "Paste text containing control characters?"
            alert.informativeText = "This text may execute commands in the terminal."
            alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Paste")
            alert.showsSuppressionButton = true
            let suppression = alert.suppressionButton
            suppression?.title = "Don't ask again"
            transferSheet = alert.window
            alert.beginSheetModal(for: window) { [weak self, weak window] result in
                guard result == .alertSecondButtonReturn, let self, let window, self.acceptsTransfer, self.window === window else { return }
                if suppression?.state == .on {
                    var saved = TerminalPreferences.load(from: self.preferenceDefaults)
                    saved.confirmPaste = false
                    do { try saved.save(to: self.preferenceDefaults) }
                    catch { self.show(error) }
                }
                self.send(text, paste: true)
            }
        } else { send(text, paste: true) }
    }
    private func cancelTransfers() {
        pendingClipboard.removeAll()
        // The window can host another pane's dialog. Only dismiss our own.
        if let sheet = transferSheet, let parent = sheet.sheetParent, parent.attachedSheet === sheet {
            parent.endSheet(sheet, returnCode: .cancel)
        }
        transferSheet = nil
    }
    private func showClipboardRequest() {
        guard !clipboardPromptOpen, !pendingClipboard.isEmpty, acceptsTransfer else { return }
        if !preferences.confirmClipboardWrite {
            guard let text = pendingClipboard.popLast() else { return }
            pendingClipboard.removeAll()
            if ClipboardPolicy.acceptsText(text) { writeClipboard(text) }
            return
        }
        guard let window, window.attachedSheet == nil else { return }
        let text = pendingClipboard.removeFirst()
        guard ClipboardPolicy.acceptsText(text) else { showClipboardRequest(); return }
        clipboardPromptOpen = true
        let alert = NSAlert(); alert.messageText = "Allow a program to copy to the clipboard?"
        let characters = text.count, preview = ClipboardPolicy.writePreview(text)
        alert.informativeText = "A program in this terminal wants to copy \(characters) \(characters == 1 ? "character" : "characters")"
            + (preview.isEmpty ? "." : ":\n\n\u{201C}\(preview)\u{201D}")
        alert.addButton(withTitle: "Allow"); alert.addButton(withTitle: "Deny")
        alert.buttons[1].keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        let suppression = alert.suppressionButton
        suppression?.title = "Always allow (change in Settings)"
        transferSheet = alert.window
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            guard let self else { return }
            self.clipboardPromptOpen = false
            if response == .alertFirstButtonReturn, let window, self.window === window, self.acceptsTransfer {
                if suppression?.state == .on {
                    var saved = TerminalPreferences.load(from: self.preferenceDefaults)
                    saved.confirmClipboardWrite = false
                    do { try saved.save(to: self.preferenceDefaults) }
                    catch { self.show(error) }
                    self.preferences.confirmClipboardWrite = false
                }
                self.writeClipboard(text)
            }
            self.showClipboardRequest()
        }
    }
    private func writeClipboard(_ text: String) {
        transferPasteboard.clearContents(); transferPasteboard.setString(text, forType: .string)
        let characters = text.count
        publishStatus("Copied \(characters) \(characters == 1 ? "character" : "characters") to the clipboard", kind: .notice, force: true)
    }
    public func changeFont(_ delta: CGFloat?) { fontSize = delta.map { min(36,max(9,fontSize + $0)) } ?? preferences.fontSize; resizeTerminal(); redraw() }
    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    public override func accessibilityLabel() -> String? {
        // AppKit can query a view before its session has been installed.
        // Use the same pane number as the workspace bar, never the shell title.
        guard let session = sessionStorage, let target = session.workspace else { return "AkiTTY terminal" }
        let identity = target.spokenPane(session.workspacePane?.id)
        guard let state = workspaceDisplayState, state != .notifications, state != .polling else { return identity }
        return "\(identity), \(state.label(hasScreen: hasWorkspaceScreen))"
    }
    public override func accessibilityHelp() -> String? {
        guard sessionStorage?.workspace != nil else { return super.accessibilityHelp() }
        switch workspaceDisplayState {
        case .connecting: return "Input unavailable until the first screen arrives."
        case .stale: return WorkspaceDisplayState.delayedInput
        case .disconnected:
            return hasWorkspaceScreen ? "The last screen is read only. Input is unavailable." : WorkspaceDisplayState.noScreen
        case .exited: return snapshot?.exit_code.map { "Exit code \($0)." }
        case .failed: return "Terminal error. Check the pane status before sending input."
        default: return super.accessibilityHelp()
        }
    }
    public override func accessibilityValue() -> Any? { snapshot?.text ?? "" }
    public override func accessibilitySelectedText() -> String? { selectedText }
    public override func accessibilitySelectedTextRange() -> NSRange { selectedRange() }
    public override func accessibilityNumberOfCharacters() -> Int { snapshot?.text.utf16.count ?? 0 }
    public override func accessibilityVisibleCharacterRange() -> NSRange { NSRange(location: 0, length: accessibilityNumberOfCharacters()) }
    public override func accessibilityString(for range: NSRange) -> String? { attributedSubstring(forProposedRange: range, actualRange: nil)?.string }
    public override func accessibilityInsertionPointLineNumber() -> Int { snapshot?.cursor.row ?? 0 }
    public override func accessibilityLine(for index: Int) -> Int {
        guard index >= 0, index <= accessibilityNumberOfCharacters(), let lines = snapshot?.lines, !lines.isEmpty else { return NSNotFound }
        var start = 0
        for (line, text) in lines.enumerated() {
            let end = start + text.utf16.count
            if index <= end { return line }
            start = end + 1
        }
        return NSNotFound
    }
    public override func accessibilityRange(forLine line: Int) -> NSRange {
        guard let lines = snapshot?.lines, lines.indices.contains(line) else { return NSRange(location: NSNotFound, length: 0) }
        // Snapshot.text joins rows with one LF. As in accessibilityLine(for:),
        // the separator belongs to the preceding row.
        let length = lines[line].utf16.count + (line + 1 < lines.count ? 1 : 0)
        return NSRange(location: lines.prefix(line).reduce(0) { $0 + $1.utf16.count + 1 }, length: length)
    }
    private func updateAccessibility(previous: Snapshot?, next: Snapshot) {
        // Coalesce output bursts, including a trailing update, without reading output aloud.
        if previous?.lines != next.lines, accessibilityValueTimer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    self.accessibilityValueTimer = nil
                    NSAccessibility.post(element: self, notification: .valueChanged)
                }
            }
            // Common modes, like the safety tick: a default-mode timer waits out a window drag or menu
            // tracking, and while it is pending every later change is coalesced into it.
            RunLoop.main.add(timer, forMode: .common)
            accessibilityValueTimer = timer
        }
        guard window?.isKeyWindow == true, let change = Self.accessibilityAnnouncement(previous: previous, next: next),
              let message = announcementInKeyWindow(change) else { return }
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }
    /// A visible sibling may report a transition even when it has no keyboard focus.
    func announcementInKeyWindow(_ change: String) -> String? {
        guard session.workspace != nil else { return change }
        guard paneVisible else { return nil }
        return "Pane \(session.workspacePane?.id ?? 1). \(change)"
    }
    /// Announce state transitions, never progress frames, command output, or claimed authenticated identities.
    static func accessibilityAnnouncement(previous: Snapshot?, next: Snapshot) -> String? {
        guard let previous else { return nil }
        if previous.control?.agent != next.control?.agent || previous.control?.owner != next.control?.owner {
            return next.control?.agent == true ? "Terminal input is controlled by \(next.control?.owner ?? "agent"). Use Reclaim Terminal Control to take input back."
                : "Terminal input returned to you. Running processes have not been stopped."
        }
        if next.chrome?.mark == .error, previous.chrome?.mark != .error { return "Program reports an error." }
        if previous.chrome?.mark == .busy, next.chrome?.mark == .idle { return "Program reports it is idle." }
        if next.exited, !previous.exited { return "Terminal shell exited." }
        return nil
    }
}

/// Owns the duplicate until dispatch stops monitoring it. Releasing a paused
/// source must balance its suspension even during window teardown.
@MainActor private final class TerminalWakeSource {
    private let fd: Int32
    private let source: DispatchSourceRead
    private(set) var paused = false

    init(fd: Int32, wake: @escaping @MainActor @Sendable () -> Void) {
        self.fd = fd
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { wake() } }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
    }
    deinit {
        source.cancel()
        if paused { source.resume() }
    }
    func pause() {
        guard !paused else { return }
        paused = true; source.suspend()
    }
    func resume() {
        guard paused else { return }
        paused = false; source.resume()
    }
    /// Each byte has the same meaning. Bound main-thread work even if a
    /// producer keeps writing. EOF retires the source in favour of the timer.
    func drain() -> Bool {
        withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 1) { buffer in
            for _ in 0..<16 {
                let count = Darwin.read(fd, buffer.baseAddress, buffer.count)
                if count > 0 || (count < 0 && errno == EINTR) { continue }
                return count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
            }
            return true
        }
    }
}

/// Forwards display-link ticks without keeping the view alive; a released view leaves the link to its `deinit`.
private final class DisplayLinkProxy: NSObject {
    private weak var view: TerminalView?
    init(_ view: TerminalView) { self.view = view }
    @MainActor @objc func tick(_ link: CADisplayLink) {
        if let view { view.displayTick(link) } else { link.invalidate() }
    }
}

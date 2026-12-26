import AppKit

/// One pane's status message and the source that decides how it is shown. Program reports and host state stay
/// apart: only the core's control record produces `.agent`, so a program cannot paint itself as the host.
struct PaneStatus: Equatable {
    enum Kind: Equatable {
        /// Nothing to report beyond the grid size. Shown briefly only when the size changes.
        case geometry
        /// Status a program in the pane reported. Untrusted text, never styled like host state.
        case program
        /// An agent holds the host's input lease for this pane.
        case agent
        /// A core error, renderer fallback or shell exit. Stays while the state lasts.
        case problem
        /// A short note about the user's own action, such as a paste or a copy.
        case notice
        /// An operation the user asked for failed.
        case failure
    }
    let text: String
    let kind: Kind
    /// The shorter text the capsule shows; `text` is the complete message.
    let display: String
    init(text: String, kind: Kind, display: String? = nil) {
        self.text = text; self.kind = kind; self.display = display ?? text
    }
    /// Host-owned states outrank a short note and are never faded or click-through.
    var isHostState: Bool { kind == .agent || kind == .problem }
}

/// What a pane's status capsule shows over time. Snapshot-derived states replace each other; notes and failures are
/// held for a few seconds so the next frame cannot erase them before they are read. Pure value logic, so tests can
/// drive the clock.
struct PaneStatusSchedule {
    static let noticeDuration: TimeInterval = 4
    static let failureDuration: TimeInterval = 6
    static let geometryDuration: TimeInterval = 1.2
    private(set) var steady: PaneStatus?
    private(set) var held: PaneStatus?
    private var heldUntil: TimeInterval = 0
    private var geometryUntil: TimeInterval = 0
    private var lastGeometry: String?
    mutating func receive(_ status: PaneStatus, now: TimeInterval) {
        switch status.kind {
        case .notice, .failure:
            held = status
            heldUntil = now + (status.kind == .failure ? Self.failureDuration : Self.noticeDuration)
        case .geometry, .program, .agent, .problem:
            if status.kind == .geometry {
                // The first size is the pane opening, not a change the user made.
                if let lastGeometry, lastGeometry != status.text { geometryUntil = now + Self.geometryDuration }
                lastGeometry = status.text
            }
            if status.isHostState { held = nil }
            steady = status
        }
    }
    /// The status to show (nil hides the capsule) and the text its label holds either way.
    func current(at now: TimeInterval) -> (shown: PaneStatus?, label: String) {
        // An agent's lease or a problem stays on screen with its Reclaim button; a note never covers it.
        if let steady, steady.isHostState { return (steady, steady.display) }
        if let held, now < heldUntil { return (held, held.display) }
        guard let steady else { return (nil, "") }
        if steady.kind == .geometry { return (now < geometryUntil ? steady : nil, steady.display) }
        return (steady, steady.display)
    }
    /// When the shown status next changes without new input, if it will.
    func nextChange(after now: TimeInterval) -> TimeInterval? {
        if steady?.isHostState == true { return nil }
        return [held == nil ? 0 : heldUntil, steady?.kind == .geometry ? geometryUntil : 0].filter { $0 > now }.min()
    }
}

/// The pace at which a pane's title reaches its tab and the window. A program can rename its pane many times a
/// second (a progress count, a timer), which nobody can read. A new title shows at once unless two others already
/// showed within `window` seconds; then it waits until the older of those is `window` seconds old, and any title
/// sent meanwhile replaces it, so the latest wins. Pure value logic, so tests can drive the clock.
struct PaneTitleSchedule {
    static let window: TimeInterval = 1
    static let burst = 2
    enum Outcome: Equatable {
        /// `shown` changed; the tab should show it now.
        case shown
        /// Nothing new to show: the title repeats the shown one, or replaced one already waiting.
        case unchanged
        /// The title waits; show it with `flush` at this time.
        case held(until: TimeInterval)
    }
    private(set) var shown: String?
    private(set) var pending: String?
    private(set) var pendingUntil: TimeInterval?
    private var recent: [TimeInterval] = []
    mutating func receive(_ title: String, now: TimeInterval) -> Outcome {
        if pending != nil { pending = title; return .unchanged }
        guard title != shown else { return .unchanged }
        recent.removeAll { now - $0 >= Self.window }
        guard recent.count >= Self.burst, let oldest = recent.first else { show(title, at: now); return .shown }
        pending = title; pendingUntil = oldest + Self.window
        return .held(until: oldest + Self.window)
    }
    /// Shows the waiting title; true when that changed `shown` (a later title can return to the shown one).
    mutating func flush(now: TimeInterval) -> Bool {
        guard let title = pending else { return false }
        pending = nil; pendingUntil = nil
        guard title != shown else { return false }
        recent.removeAll { now - $0 >= Self.window }
        show(title, at: now)
        return true
    }
    private mutating func show(_ title: String, at now: TimeInterval) {
        shown = title; recent.append(now)
        if recent.count > Self.burst { recent.removeFirst(recent.count - Self.burst) }
    }
}

@MainActor private final class PaneReclaimButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A small status capsule at the pane's top-right corner. It floats over the terminal instead of taking a row from
/// it, so a status appearing or clearing never resizes the PTY. Program reports and notes are click-through and
/// fade while the pointer is over them, so the text beneath stays reachable; host state keeps its tint and stays
/// put, and an agent's input lease offers Reclaim directly.
@MainActor final class PaneStatusCapsule: NSView {
    let label = NSTextField(labelWithString: "")
    let reclaimButton: NSButton = PaneReclaimButton(title: "Reclaim Input", target: nil, action: #selector(TerminalView.reclaimAgentControl(_:)))
    var prefersGlass: @MainActor () -> Bool = {
        let workspace = NSWorkspace.shared
        return PaneStatusCapsule.usesGlass(reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
                                          increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast)
    }
    private var glass: NSGlassEffectView?
    /// Replaces the glass when Reduce Transparency or Increase Contrast is on, so text never shows through.
    private let solid = SolidChromeView(cornerRadius: 12)
    private let stack = NSStackView()
    private let icon = NSImageView()
    private enum ReclaimStyle { case full, short, symbol }
    private var reclaimStyle = ReclaimStyle.full
    private lazy var widthLimit = widthAnchor.constraint(lessThanOrEqualToConstant: 440)
    private(set) var shown: PaneStatus?
    private var hovering = false { didSet { if hovering != oldValue { updateOpacity(animated: true) } } }
    init() {
        super.init(frame: .zero)
        isHidden = true
        label.font = .systemFont(ofSize: 11, weight: .medium); label.lineBreakMode = .byTruncatingTail
        // Break the tie at 250 that can collapse the first glass label to its insets.
        // The text still yields to Reclaim and the pane's width limit.
        label.setContentCompressionResistancePriority(.init(251), for: .horizontal)
        label.setAccessibilityIdentifier("pane-status")
        reclaimButton.controlSize = .small; reclaimButton.bezelStyle = .push; reclaimButton.isHidden = true
        reclaimButton.toolTip = "Return keyboard input to you. The running process keeps running."
        reclaimButton.setAccessibilityLabel("Reclaim terminal control"); reclaimButton.setAccessibilityIdentifier("pane-status-reclaim")
        icon.imageScaling = .scaleProportionallyDown; icon.setAccessibilityElement(false)
        for view in [icon, label, reclaimButton] { stack.addArrangedSubview(view) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal; stack.spacing = 5; stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 9, bottom: 0, right: 9)
        installBackground(solid)
        // During a drag the pane can briefly be narrower than the required icon.
        widthLimit.priority = .init(999); widthLimit.isActive = true
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 13), icon.heightAnchor.constraint(equalToConstant: 13)])
        setAccessibilityElement(false)
    }
    private func installBackground(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
    /// Glass normally; an opaque capsule when the person asked for less transparency or more contrast.
    nonisolated static func usesGlass(reduceTransparency: Bool, increaseContrast: Bool) -> Bool { !reduceTransparency && !increaseContrast }
    var glassBacked: Bool { glass != nil }
    private func removeGlass() {
        guard let glass else { return }
        glass.contentView = nil
        glass.removeFromSuperview()
        self.glass = nil
    }
    /// Moves the content only when the background kind changes, so a status update never pulls keyboard or
    /// VoiceOver focus off the Reclaim button; tint changes are applied in place.
    private func chooseBackground(tint: NSColor?, agentControlled: Bool) {
        // Even a never-shown window can start glass display links during layout. Use the solid
        // background until first exposure and keep existing glass through temporary occlusion.
        let visible = window?.occlusionState.contains(.visible) == true && superview?.isHiddenOrHasHiddenAncestor != true
        if !agentControlled && (glass != nil || visible) && prefersGlass() {
            if glass == nil {
                stack.removeFromSuperview()
                solid.isHidden = true
                let background = NSGlassEffectView()
                background.cornerRadius = 12
                background.contentView = stack
                installBackground(background)
                glass = background
            }
            glass?.tintColor = tint?.withAlphaComponent(0.28)
        } else {
            removeGlass()
            if stack.superview !== solid { solid.contain(stack) }
            solid.isHidden = false
            solid.border = tint ?? .separatorColor
        }
    }
    required init?(coder: NSCoder) { nil }
    func fit(to width: CGFloat) {
        let limit = min(440, max(0, width))
        guard widthLimit.constant != limit else { return }
        widthLimit.constant = limit
        if shown?.kind == .agent { updateReclaimStyle() }
    }
    private func updateReclaimStyle() {
        // Keep the same keyboard-accessible control even in a narrow split. The normal
        // button, symbol, spacing and insets need about 135 points before the label.
        let style: ReclaimStyle
        if shown?.kind != .agent || widthLimit.constant >= 160 { style = .full }
        else if widthLimit.constant >= 76 { style = .short }
        else { style = .symbol }
        reclaimButton.setAccessibilityHelp(style == .full ? nil : shown?.text)
        guard style != reclaimStyle else { return }
        reclaimStyle = style
        let padding: CGFloat = style == .full ? 9 : 3
        stack.edgeInsets = NSEdgeInsets(top: 0, left: padding, bottom: 0, right: padding)
        label.isHidden = style != .full
        icon.isHidden = style != .full || icon.image == nil
        reclaimButton.title = style == .short ? "Reclaim" : "Reclaim Input"
        reclaimButton.image = style == .symbol ? icon.image : nil
        reclaimButton.imagePosition = style == .symbol ? .imageOnly : .noImage
    }
    /// `label` keeps the latest text even while hidden, as the old status line did.
    func show(_ status: PaneStatus?, label text: String, reclaimTarget: AnyObject?) {
        label.stringValue = text
        guard let status, !status.display.isEmpty else {
            shown = nil; isHidden = true; hovering = false
            reclaimButton.isHidden = true; reclaimButton.target = nil
            removeGlass()
            return
        }
        shown = status
        let symbol: String?, tint: NSColor?
        switch status.kind {
        case .agent: symbol = "hand.raised.fill"; tint = .systemOrange
        case .problem, .failure: symbol = "exclamationmark.triangle.fill"; tint = .systemRed
        case .geometry, .program, .notice: symbol = nil; tint = nil
        }
        icon.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        icon.contentTintColor = tint; icon.isHidden = symbol == nil || reclaimStyle != .full
        chooseBackground(tint: tint, agentControlled: status.kind == .agent)
        label.textColor = tint == nil && glassBacked ? .secondaryLabelColor : .labelColor
        // Say where the text came from, as Agent Overview does: a program's report is not the host's word.
        label.setAccessibilityLabel(Self.spokenSource(status.kind) + status.display)
        let showsDetails = status.isHostState && (status.kind == .agent || status.display != status.text)
        label.toolTip = showsDetails ? status.text : nil
        label.setAccessibilityHelp(label.toolTip)
        label.font = status.kind == .geometry ? .monospacedDigitSystemFont(ofSize: 11, weight: .medium) : .systemFont(ofSize: 11, weight: status.kind == .agent ? .semibold : .medium)
        reclaimButton.isHidden = status.kind != .agent
        reclaimButton.target = status.kind == .agent ? reclaimTarget : nil
        updateReclaimStyle()
        isHidden = false
        updateOpacity(animated: false)
    }
    nonisolated static func spokenSource(_ kind: PaneStatus.Kind) -> String {
        switch kind {
        case .program: return "Program reports, unverified: "
        case .agent, .problem: return "AkiTTY: "
        case .geometry, .notice, .failure: return ""
        }
    }
    /// Only host state takes clicks; everything else lets the terminal underneath keep its mouse.
    override func hitTest(_ point: NSPoint) -> NSView? { shown?.isHostState == true ? super.hitTest(point) : nil }
    private var fades: Bool { !(shown?.isHostState ?? true) && shown?.kind != .failure }
    private func updateOpacity(animated: Bool) {
        let alpha: CGFloat = hovering && fades ? 0.08 : 1
        guard alphaValue != alpha else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { context in context.duration = 0.15; animator().alphaValue = alpha }
        } else { alphaValue = alpha }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
}

/// Shows which pane has keyboard focus in a tab with more than one pane: the focused pane gets a thin accent
/// outline and the others a light veil of their own background. Click-through, so a click on a dimmed pane still
/// reaches it. Increase Contrast drops the veil, which would lower text contrast, and strengthens the outline.
@MainActor final class PaneFocusVeil: NSView {
    enum State: Equatable { case plain, focused, dimmed }
    /// The terminal's background, so a dimmed pane fades towards its own colours rather than towards grey.
    var color: NSColor = .black { didSet { if color != oldValue { updateLayer(for: state) } } }
    private(set) var state = State.plain
    var dimmed: Bool { state == .dimmed }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true; setAccessibilityElement(false); setAccessibilityIdentifier("pane-focus-veil")
        updateLayer(for: .plain)
    }
    required init?(coder: NSCoder) { nil }
    nonisolated static func veilOpacity(increaseContrast: Bool) -> CGFloat { increaseContrast ? 0 : 0.2 }
    nonisolated static func outlineOpacity(increaseContrast: Bool) -> CGFloat { increaseContrast ? 0.9 : 0.5 }
    private func updateLayer(for state: State) {
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = state == .dimmed ? color.withAlphaComponent(Self.veilOpacity(increaseContrast: contrast)).cgColor : nil
            layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(Self.outlineOpacity(increaseContrast: contrast)).cgColor
        }
        layer?.borderWidth = state == .focused ? (contrast ? 2 : 1) : 0
    }
    /// Re-reads the accessibility display options for the current state.
    func refresh() { CATransaction.begin(); CATransaction.setDisableActions(true); updateLayer(for: state); CATransaction.commit() }
    func setState(_ value: State, animated: Bool) {
        guard value != state else { return }
        state = value
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12; context.allowsImplicitAnimation = true
                updateLayer(for: value)
            }
        } else {
            CATransaction.begin(); CATransaction.setDisableActions(true); updateLayer(for: value); CATransaction.commit()
        }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Marks a pane the phone can see. It floats in the top-left corner, opposite the status capsule,
/// and passes every click and drag through to the terminal.
@MainActor final class PaneSharedMark: NSView {
    private static let symbol = NSImage(systemSymbolName: "iphone.radiowaves.left.and.right", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold).applying(.init(paletteColors: [.labelColor])))
    private(set) var phoneNumber: Int?
    init() {
        super.init(frame: .zero)
        isHidden = true
        setAccessibilityElement(true); setAccessibilityRole(.image)
        setAccessibilityLabel("Shared via Remote Control"); setAccessibilityIdentifier("shared-with-phone")
    }
    required init?(coder: NSCoder) { nil }
    func setPhoneNumber(_ number: Int?) {
        guard number != phoneNumber else { return }
        phoneNumber = number
        setAccessibilityLabel(number.map { "Shared via Remote Control on Phone \($0)" } ?? "Shared via Remote Control")
    }
    override var acceptsFirstResponder: Bool { false }
    override var canBecomeKeyView: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func refresh() { needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        // A solid badge in system colours stays legible over any terminal theme, in both appearances
        // and with Increase Contrast, where the border becomes stronger.
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
            NSColor.windowBackgroundColor.setFill(); path.fill()
            (contrast ? NSColor.labelColor : NSColor.separatorColor).setStroke()
            path.lineWidth = contrast ? 2 : 1
            path.stroke()
            Self.symbol?.draw(in: bounds.insetBy(dx: 4, dy: 4), from: .zero, operation: .sourceOver, fraction: 1)
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor final class TerminalPane: NSView {
    private var terminalStorage: TerminalView?
    var terminal: TerminalView { terminalStorage! }
    let capsule = PaneStatusCapsule()
    private lazy var capsuleEdge = capsule.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
    let veil = PaneFocusVeil()
    let sharedMark = PaneSharedMark()
    /// Set by the window while the app's Remote Control controller shares this pane.
    var sharedWithPhone = false {
        didSet {
            guard sharedWithPhone != oldValue else { return }
            if !sharedWithPhone { sharedPhoneNumber = nil }
            sharedMark.isHidden = !sharedWithPhone
        }
    }
    /// The phone number whose share owns this pane when several shares exist; nil for a single share.
    var sharedPhoneNumber: Int? {
        didSet {
            guard sharedPhoneNumber != oldValue else { return }
            sharedMark.setPhoneNumber(sharedPhoneNumber)
        }
    }
    /// The latest status text, kept even while the capsule is hidden.
    var status: NSTextField { capsule.label }
    /// Directory passed at creation. Nil means the Settings directory.
    let launchDirectory: String?
    private var schedule = PaneStatusSchedule()
    private var statusTimer: Timer?
    private var titles = PaneTitleSchedule()
    private var titleTimer: Timer?
    /// The title the tab and the window show for this pane: the program's latest, without spinner frames and at a
    /// readable pace. Nil until the program reports one.
    var shownTitle: String? { titles.shown }
    /// Called when `shownTitle` changes.
    var onShownTitle: (() -> Void)?
    /// Tests replace the clock to step through held and transient states.
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    init(headless: Bool = false, directory: String? = nil, profile: UUID? = nil, restoredText: String? = nil, workspaceSession: TerminalSession? = nil) throws {
        launchDirectory = directory
        super.init(frame: .zero)
        terminalStorage = try TerminalView(headless: headless, directory: directory, profile: profile, restoredText: restoredText, workspaceSession: workspaceSession)
        for view in [terminal, veil, sharedMark, capsule] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            terminal.topAnchor.constraint(equalTo: topAnchor), terminal.leadingAnchor.constraint(equalTo: leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: trailingAnchor), terminal.bottomAnchor.constraint(equalTo: bottomAnchor),
            veil.topAnchor.constraint(equalTo: topAnchor), veil.leadingAnchor.constraint(equalTo: leadingAnchor),
            veil.trailingAnchor.constraint(equalTo: trailingAnchor), veil.bottomAnchor.constraint(equalTo: bottomAnchor),
            sharedMark.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            sharedMark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            sharedMark.widthAnchor.constraint(equalToConstant: 20), sharedMark.heightAnchor.constraint(equalToConstant: 20),
            capsule.topAnchor.constraint(equalTo: topAnchor, constant: 6), capsuleEdge,
            capsule.heightAnchor.constraint(equalToConstant: 24)
        ])
        terminal.onPaneStatus = { [weak self] status in self?.receive(status) }
        terminal.onPaneReveal = { [weak self] in
            guard let self, !self.capsule.isHidden else { return }
            self.renderStatus()
        }
    }
    required init?(coder: NSCoder) { nil }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // Let the split choose its width before fitting the status. Constraining both
        // edges to the pane lets a long status push the neighboring dividers away.
        let inset = min(8, max(0, (newSize.width - 40) / 2))
        if capsuleEdge.constant != -inset { capsuleEdge.constant = -inset }
        capsule.fit(to: newSize.width - 2 * inset)
    }
    /// A pane leaving its window (closed, or between windows while its tab moves) drops its wake-up; arriving shows
    /// whatever is current.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        renderStatus()
        if window == nil {
            titleTimer?.invalidate(); titleTimer = nil
        } else { scheduleTitleFlush() }
    }
    func receiveTitle(_ title: String) {
        // A title that was only a spinner reads as cleared, which the core shows as its default title.
        let stable = TabTitle.stable(title)
        switch titles.receive(stable.isEmpty ? TabTitle.defaultTitle : stable, now: clock()) {
        case .shown: onShownTitle?()
        case .held: scheduleTitleFlush()
        case .unchanged: break
        }
    }
    /// Wakes once when a held title is due. A pane out of a window (its tab moving) waits until it arrives.
    private func scheduleTitleFlush() {
        guard titleTimer == nil, window != nil, let until = titles.pendingUntil else { return }
        let timer = Timer(timeInterval: max(0.05, until - clock()), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.titleTimer = nil
                if self.titles.flush(now: self.clock()) { self.onShownTitle?() }
            }
        }
        RunLoop.main.add(timer, forMode: .common); titleTimer = timer
    }
    /// Increase Contrast or Reduce Transparency changed: restyle the veil, the shared mark and the capsule.
    func accessibilityDisplayChanged() { veil.refresh(); sharedMark.refresh(); renderStatus() }
    func receive(_ status: PaneStatus) {
        schedule.receive(status, now: clock())
        renderStatus()
    }
    /// Shows what the schedule says now and wakes once when that will change on its own.
    func renderStatus() {
        let now = clock(), current = schedule.current(at: now)
        statusTimer?.invalidate(); statusTimer = nil
        guard let window else {
            capsule.show(nil, label: current.label, reclaimTarget: nil)
            return
        }
        // A lease can end without a click. Hand focus back only if this pane's button owned it.
        let reclaimFocused = window.firstResponder === capsule.reclaimButton
        capsule.show(current.shown, label: current.label, reclaimTarget: terminal)
        if reclaimFocused, capsule.reclaimButton.isHidden, terminal.window === window, !terminal.isHiddenOrHasHiddenAncestor {
            window.makeFirstResponder(terminal)
        }
        guard let next = schedule.nextChange(after: now) else { return }
        let timer = Timer(timeInterval: max(0.05, next - now), repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.renderStatus() } }
        RunLoop.main.add(timer, forMode: .common); statusTimer = timer
    }
    /// The veil follows the pane's own theme background; `recolour` re-reads it after a theme change.
    func setFocusState(_ value: PaneFocusVeil.State, animated: Bool = true, recolour: Bool = false) {
        if recolour || value != veil.state { veil.color = NSColor(cgColor: terminal.renderAppearance.backgroundColor) ?? .black }
        veil.setState(value, animated: animated)
    }
}

/// An opaque rounded background for chrome shown with Reduce Transparency or Increase Contrast. It resolves its
/// colours in `updateLayer`, so they follow the view's own appearance (which may differ from the app's) and change
/// with it.
@MainActor final class SolidChromeView: NSView {
    var fill: NSColor = .windowBackgroundColor { didSet { needsDisplay = true } }
    var border: NSColor = .separatorColor { didSet { needsDisplay = true } }
    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = cornerRadius; layer?.masksToBounds = true; layer?.borderWidth = 1
    }
    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = fill.cgColor
        layer?.borderColor = border.cgColor
    }
    /// Pins `content` to all four edges.
    func contain(_ content: NSView) {
        content.translatesAutoresizingMaskIntoConstraints = false; addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
}

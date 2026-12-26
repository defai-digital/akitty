import AppKit

/// What a tab's programs report through program chrome, shown in its chip. Several tabs can run agents at once, so
/// the state belongs to each tab rather than to the window.
enum TabActivity: Equatable {
    case none
    /// Progress or the busy mark is current. Pixels are the shown sprite frame, when the program sent a sprite.
    case working(pixels: Data?, width: Int, height: Int)
    /// Work ended while the tab was not in view. Cleared when the tab is shown.
    case finished
    /// The bell rang while the tab was not in view. Cleared when the tab is shown.
    case bell
    case blocked, reportedError, reportedDone
    /// What assistive technology reads for the mark; nil when there is nothing to show.
    var accessibilityName: String? {
        switch self {
        case .none: return nil
        case .working: return "Working"
        case .finished: return "Finished"
        case .bell: return "Bell"
        case .blocked: return "Program reports waiting for you"
        case .reportedError: return "Program reports an error"
        case .reportedDone: return "Program reports completion; result not verified"
        }
    }
}

/// What a tab and the window show for a shell title. Like Ghostty, a bell that rang while the tab was out of view
/// prefixes the title with 🔔 until the tab is shown, so a window in the background says which tab wants attention.
enum TabTitle {
    /// The core's title before a program sets one and after it clears or resets it. It is a protocol value shared
    /// with the core (`DEFAULT_TITLE`), not the product name, so it is shown as `appName`.
    static let defaultTitle = "Akitty"
    /// The product name as people see it in the menu bar, the Dock and titles.
    static let appName = "AkiTTY"
    /// The title without the spinner frames programs put at its start or end while they work (Codex and Claude Code
    /// among them). A frame changes several times a second, which made the tab title look like it was moving; the
    /// chip's activity mark says a program is busy instead. A spinner glyph inside the title is left alone, since one
    /// there is a separator such as "·" rather than a frame.
    static func stable(_ title: String) -> String {
        let scalars = Array(title.unicodeScalars)
        func strippable(_ scalar: Unicode.Scalar) -> Bool { isSpinner(scalar) || scalar.properties.isWhitespace || scalar.value == 0xFE0F }
        var start = 0, end = scalars.count, sawSpinner = false
        while start < end, strippable(scalars[start]) { sawSpinner = sawSpinner || isSpinner(scalars[start]); start += 1 }
        if !sawSpinner { start = 0 }
        sawSpinner = false
        var trailing = end
        while trailing > start, strippable(scalars[trailing - 1]) { sawSpinner = sawSpinner || isSpinner(scalars[trailing - 1]); trailing -= 1 }
        if sawSpinner { end = trailing }
        guard start > 0 || end < scalars.count else { return title }
        var kept = String.UnicodeScalarView(); kept.append(contentsOf: scalars[start..<end])
        return String(kept)
    }
    /// Glyphs terminal programs animate as spinners: Braille dots, Claude Code's stars, dots, arcs and quarter
    /// circles, hourglasses, clock faces and moon phases.
    private static func isSpinner(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2800...0x28FF, 0x00B7, 0x2022, 0x2219, 0x2722, 0x2733, 0x2736, 0x273B, 0x273D,
             0x25D0...0x25D3, 0x25DC...0x25E1, 0x25F4...0x25F7, 0x231B, 0x23F3, 0x1F311...0x1F318, 0x1F550...0x1F567:
            return true
        default: return false
        }
    }
    static func label(_ title: String, bell: Bool) -> String {
        let shown = title == defaultTitle ? appName : title
        return bell ? "🔔 \(shown)" : shown
    }
    /// The window names its selected tab, then the app after an em dash unless the tab still has the default title.
    static func window(_ title: String, bell: Bool) -> String {
        let label = label(title, bell: bell)
        return title == defaultTitle ? label : "\(label) — \(appName)"
    }
}

/// The title-bar row that holds the tabs. Its empty space acts as a title bar: dragging moves the window and a
/// double-click does what System Settings › Desktop & Dock asks for.
@MainActor final class TitlebarStrip: NSStackView {
    enum DoubleClickAction: Equatable { case zoom, minimize, none }
    /// `AppleActionOnDoubleClick` is Maximize, Fill, Minimize or None; older systems used a Boolean for minimize.
    nonisolated static func doubleClickAction(_ defaults: UserDefaults = .standard) -> DoubleClickAction {
        switch defaults.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": return .minimize
        case "None": return .none
        case "Maximize", "Fill": return .zoom
        default: return defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick") ? .minimize : .zoom
        }
    }
    override var mouseDownCanMoveWindow: Bool { false }
    /// A title bar moves a background window in one motion; without this the first click only brings it forward.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        guard event.clickCount == 2 else { window.performDrag(with: event); return }
        Self.performDoubleClick(on: window)
    }
    static func performDoubleClick(on window: NSWindow) {
        switch doubleClickAction() {
        case .zoom: window.performZoom(nil)
        case .minimize: window.performMiniaturize(nil)
        case .none: break
        }
    }
}

/// Empty title-bar space after the tabs. Its clicks fall through to `TitlebarStrip`, which moves or zooms the window.
@MainActor final class TitlebarDragArea: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    /// The click is hit-tested here, so the first-click answer has to be here too.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Semibold keeps the outlines legible in a 14-point slot on 1× displays.
@MainActor enum TabStatusSymbol {
    private static let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        .applying(.init(paletteColors: [.labelColor]))

    static func image(_ name: String, description: String? = nil) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: description)?.withSymbolConfiguration(configuration)
    }
}

/// The chip's activity mark: the program's own sprite while it works, a dot once work it did out of view ends, and a
/// bell when it rang out of view. The bell lives here as well as in the title because the title truncates its head.
@MainActor final class TabActivityMark: NSView {
    var activity: TabActivity = .none {
        didSet {
            guard activity != oldValue else { return }
            image = Self.image(for: activity)
            isHidden = activity == .none
            setAccessibilityLabel(activity.accessibilityName)
            needsDisplay = true
        }
    }
    private var image: NSBitmapImageRep?
    /// Ghostty's bell glyph, in the warning colour so it reads apart from the working and finished dots.
    private static let bellImage = NSImage(systemSymbolName: "bell.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold).applying(.init(paletteColors: [.systemOrange])))
    init() {
        super.init(frame: .zero)
        isHidden = true
        setAccessibilityElement(true); setAccessibilityRole(.image); setAccessibilityIdentifier("tab-activity")
    }
    required init?(coder: NSCoder) { nil }
    /// Copies one straight-alpha RGBA8 frame into a bitmap; nil when the size does not match.
    static func bitmap(pixels: Data, width: Int, height: Int) -> NSBitmapImageRep? {
        guard width > 0, height > 0, pixels.count == width * height * 4,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bitmapFormat: .alphaNonpremultiplied, bytesPerRow: width * 4, bitsPerPixel: 32),
              let destination = rep.bitmapData else { return nil }
        pixels.withUnsafeBytes { raw in
            if let source = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) { destination.update(from: source, count: pixels.count) }
        }
        return rep
    }
    /// Whole-number enlargement keeps pixel art crisp; any other scale (a detailed sprite on a 1x display) is smoothed.
    nonisolated static func interpolation(edge: Int, devicePixels: CGFloat) -> NSImageInterpolation {
        let ratio = devicePixels / CGFloat(max(1, edge))
        return ratio >= 1 && ratio.rounded() == ratio ? .none : .high
    }
    private static func image(for activity: TabActivity) -> NSBitmapImageRep? {
        guard case let .working(pixels?, width, height) = activity else { return nil }
        return bitmap(pixels: pixels, width: width, height: height)
    }
    override func draw(_ dirtyRect: NSRect) {
        switch activity {
        case .none: return
        case .finished:
            NSColor.systemGreen.setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - 3.5, y: bounds.midY - 3.5, width: 7, height: 7)).fill()
        case .bell:
            guard let bell = Self.bellImage else { return }
            let size = bell.size
            bell.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        case .blocked, .reportedError, .reportedDone:
            let name = activity == .blocked ? "pause.circle" : activity == .reportedError ? "exclamationmark.circle" : "checkmark.circle"
            TabStatusSymbol.image(name, description: activity.accessibilityName)?.draw(in: bounds)
        case .working:
            guard let image else {
                // A program that reports work without a sprite gets a plain accent dot.
                NSColor.controlAccentColor.setFill()
                NSBezierPath(ovalIn: NSRect(x: bounds.midX - 3.5, y: bounds.midY - 3.5, width: 7, height: 7)).fill()
                return
            }
            let side = min(bounds.width, bounds.height)
            let edge = max(image.pixelsWide, image.pixelsHigh)
            let scale = side / CGFloat(edge)
            let size = NSSize(width: CGFloat(image.pixelsWide) * scale, height: CGFloat(image.pixelsHigh) * scale)
            let rect = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
            let interpolation = Self.interpolation(edge: edge, devicePixels: side * (window?.backingScaleFactor ?? 2))
            NSGraphicsContext.current?.imageInterpolation = interpolation
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSNumber(value: interpolation.rawValue)])
        }
    }
}

/// The chip's phone badge for a tab that holds a pane shared via Remote Control. It is only
/// visual; the chip's accessibility label names the state so narrow tabs can hide the badge.
@MainActor final class TabSharedMark: NSView {
    private static let symbol = NSImage(systemSymbolName: "iphone.radiowaves.left.and.right", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold).applying(.init(paletteColors: [.labelColor])))
    init() {
        super.init(frame: .zero)
        isHidden = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        Self.symbol?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
    }
}

/// One tab in the bar, laid out like a native macOS tab (Ghostty's): a close button on the left, the centred title,
/// and the ⌘-number that selects it on the right. The close button shows on the selected tab and on hover; clicking
/// anywhere else selects the tab, and dragging sideways reorders it.
///
/// A control, not a plain view: the window server moves a window by its title bar before the app sees the drag, and
/// AppKit tells it to leave only controls' rectangles alone. `mouseDownCanMoveWindow` and `hitTest` route the click,
/// but a plain view under the title bar still lets a real drag move the window instead of the tab. AppKit reports a
/// control only while it is enabled and accepts first responder, so keep both defaults; a click on a control still
/// leaves keyboard focus in the terminal, and `canBecomeKeyView` keeps Full Keyboard Access from tabbing onto it.
@MainActor final class TabChip: NSControl {
    let closeButton = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close tab")!, target: nil, action: nil)
    private let title = NSTextField(labelWithString: "")
    private let shortcutLabel = NSTextField(labelWithString: "")
    let activityMark = TabActivityMark()
    let sharedMark = TabSharedMark()
    private lazy var titleEnd = title.trailingAnchor.constraint(equalTo: activityMark.leadingAnchor, constant: -4)
    private lazy var activityEnd = activityMark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -28)
    private(set) var workspaceMark: WorkspaceTabMark?
    /// True when any pane in this tab is shared. An unchanged value leaves the chip alone, and
    /// narrow tabs keep the badge hidden while VoiceOver still hears the state.
    var sharedWithPhone = false {
        didSet {
            guard sharedWithPhone != oldValue else { return }
            refresh()
        }
    }
    /// The phone numbers of the shares that own panes in this tab, sorted; empty for a single share.
    var sharedPhoneNumbers: [Int] = [] {
        didSet {
            guard sharedPhoneNumbers != oldValue else { return }
            refresh()
        }
    }
    var workspaceSummary: WorkspaceTabSummary? {
        didSet {
            guard workspaceSummary != oldValue else { return }
            if workspaceSummary != nil, workspaceMark == nil {
                let mark = WorkspaceTabMark(frame: .zero)
                addSubview(mark)
                workspaceMark = mark
            }
            workspaceMark?.mark = workspaceSummary?.mark
            refresh()
        }
    }
    var labelHelp: String? {
        didSet { if labelHelp != oldValue { refreshHelp() } }
    }
    var workspacePaneNumber: UInt32? {
        didSet { if workspacePaneNumber != oldValue { refresh() } }
    }
    private func refreshHelp() {
        let help = workspaceSummary.map { summary in
            [label, summary.detail, shortcut].filter { !$0.isEmpty }.joined(separator: "\n")
        } ?? (workspacePaneNumber != nil && label != title.stringValue ? label : labelHelp)
        if toolTip != help { toolTip = help }
    }
    /// The window reassigns every chip's activity and selection whenever any tab's chrome changes, which a
    /// program animating a sprite does at its frame rate; an unchanged value redraws nothing.
    var activity: TabActivity {
        get { activityMark.activity }
        set { guard newValue != activityMark.activity else { return }; activityMark.activity = newValue; refresh() }
    }
    var shortcut: String {
        get { shortcutLabel.stringValue }
        set {
            guard newValue != shortcutLabel.stringValue else { return }
            shortcutLabel.stringValue = newValue
            refreshHelp()
        }
    }
    var onSelect: (() -> Void)?, onClose: (() -> Void)?, contextMenu: (() -> NSMenu)?
    /// Screen coordinates keep a drag attached to its source even over another window.
    var onDrag: ((NSPoint) -> Void)?, onDrop: ((NSPoint) -> Void)?, onCancelDrag: (() -> Void)?
    /// Called after the chip turns down keyboard focus, so the window can give it back to a terminal.
    var onRefuseFocus: (() -> Void)?
    private var dragStart: NSPoint?, dragging = false
    var trackingTab: Bool { dragStart != nil }
    private var dragKeyMonitor: Any?
    private var dragDeactivateObserver: NSObjectProtocol?
    private weak var dragWindow: NSWindow?
    /// VoiceOver reads the chip by its title, so a new title refreshes the chip's own label too.
    var label = "" {
        didSet {
            guard oldValue != label else { return }
            closeButton.setAccessibilityLabel("Close \(label)")
            refresh()
        }
    }
    var isSelected = false { didSet { if isSelected != oldValue { refresh() } } }
    /// A window's only tab reads as its title: no selected fill and no ⌘-number.
    var isSole = false { didSet { if isSole != oldValue { refresh() } } }
    /// Tabs share the bar up to this width; past it the bar's empty space stays free for moving the window.
    static let maximumWidth: CGFloat = 240
    /// The chip fills the title bar's height and its neighbours' gaps; it draws a face of this height, inset from
    /// each side, so tabs look the same whatever the title-bar height.
    static let faceHeight: CGFloat = 24
    var faceRect: NSRect {
        NSRect(x: bounds.minX + 2, y: bounds.midY - Self.faceHeight / 2, width: max(0, bounds.width - 4), height: Self.faceHeight)
    }
    private var hovering = false { didSet { refresh() } }
    init() {
        super.init(frame: .zero)
        closeButton.isBordered = false; closeButton.imageScaling = .scaleProportionallyDown; closeButton.contentTintColor = .secondaryLabelColor
        closeButton.toolTip = "Close tab"; closeButton.setAccessibilityIdentifier("close-terminal-tab")
        closeButton.target = self; closeButton.action = #selector(closeClicked(_:))
        title.font = .systemFont(ofSize: 12); title.alignment = .center
        // Like Ghostty, keep the end of a long title: the deepest directory or the command's arguments.
        title.lineBreakMode = .byTruncatingHead
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        shortcutLabel.font = .systemFont(ofSize: 11); shortcutLabel.textColor = .tertiaryLabelColor; shortcutLabel.alignment = .right
        shortcutLabel.setAccessibilityElement(false)
        for view in [closeButton, title, sharedMark, activityMark, shortcutLabel] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        // The label can run out of space before a very narrow tab does.
        // Leave the gap to the mark flexible in that case.
        titleEnd.priority = .init(999)
        // The mark sits just before the ⌘-number; the title keeps clear of it either way, so it does not jump.
        NSLayoutConstraint.activate([
            closeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16), closeButton.heightAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: 4), titleEnd,
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            activityEnd, activityMark.centerYAnchor.constraint(equalTo: centerYAnchor),
            activityMark.widthAnchor.constraint(equalToConstant: 14), activityMark.heightAnchor.constraint(equalToConstant: 14),
            sharedMark.leadingAnchor.constraint(equalTo: activityMark.trailingAnchor, constant: 2),
            sharedMark.centerYAnchor.constraint(equalTo: centerYAnchor),
            sharedMark.widthAnchor.constraint(equalToConstant: 14), sharedMark.heightAnchor.constraint(equalToConstant: 14),
            shortcutLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6), shortcutLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            shortcutLabel.widthAnchor.constraint(equalToConstant: 20)
        ])
        setAccessibilityElement(true); setAccessibilityRole(.radioButton)
        refresh()
    }
    required init?(coder: NSCoder) { nil }
    private static func sharedDescription(_ numbers: [Int]) -> String {
        guard !numbers.isEmpty else { return ", shared via Remote Control" }
        let names = numbers.map { "Phone \($0)" }
        if names.count == 1 { return ", shared via Remote Control on \(names[0])" }
        if names.count == 2 { return ", shared via Remote Control on \(names[0]) and \(names[1])" }
        return ", shared via Remote Control on " + names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
    private func refresh() {
        closeButton.alphaValue = (isSelected && !isSole) || hovering ? 1 : 0
        // A narrow tab gives its room to the title first.
        shortcutLabel.isHidden = bounds.width < 120
        let showsShared = sharedWithPhone && bounds.width >= 64 && workspacePaneNumber == nil && workspaceMark == nil
        if sharedMark.isHidden != !showsShared { sharedMark.isHidden = !showsShared }
        if workspacePaneNumber == nil && workspaceMark == nil {
            // Compact tabs can use the space reserved for the hidden shortcut. If both marks
            // cannot fit alongside a readable title, preserve the phone badge and expose
            // the activity through the chip's accessibility label.
            let compact = shortcutLabel.isHidden
            let crowded = compact && bounds.width < (showsShared ? 84 : 64)
            let inset: CGFloat = compact ? (showsShared ? -22 : -6) : (showsShared ? -46 : -28)
            if activityEnd.constant != inset { activityEnd.constant = inset }
            let gap: CGFloat = crowded ? 12 : -4
            if titleEnd.constant != gap { titleEnd.constant = gap }
            activityMark.isHidden = crowded || activity == .none
        }
        if workspacePaneNumber != nil || workspaceMark != nil {
            // Use the shortcut's space on compact tabs. Wider tabs show both.
            let wide = !shortcutLabel.isHidden && workspaceSummary != nil
            let spare = shortcutLabel.isHidden && workspaceSummary == nil
            let inset: CGFloat = spare ? -6 : -28
            if activityEnd.constant != inset { activityEnd.constant = inset }
            let gap: CGFloat = wide ? -26 : spare && bounds.width < 56 ? 12 : -4
            if titleEnd.constant != gap { titleEnd.constant = gap }
            // Below the preferred 64 pt minimum keep the close button and
            // host hint. The chip still speaks the title and program report.
            let crowded = bounds.width < (spare ? 56 : 64)
            activityMark.isHidden = crowded || activity == .none
            let trailing = bounds.maxX - (wide ? 46 : bounds.width < 72 ? 2 : 6)
            let width = max(0, min(20, trailing - (crowded ? 26 : 46)))
            workspaceMark?.frame = NSRect(x: trailing - width, y: bounds.midY - 7, width: width, height: 14)
        }
        // A truncated workspace label can lose the number entirely. Below
        // the compact threshold keep that number, with the full name in help.
        let name: String
        if let number = workspacePaneNumber, title.bounds.width < 68 {
            name = title.bounds.width >= 44 ? "Pane \(number)" : title.bounds.width >= 20 ? "#\(number)" : String(number)
        } else { name = label }
        if title.stringValue != name { title.stringValue = name }
        title.isHidden = workspaceSummary != nil && bounds.width < 78
        title.textColor = isSelected ? .labelColor : .secondaryLabelColor
        let state = activity.accessibilityName.map { ", \($0.lowercased())" } ?? ""
        let shared = sharedWithPhone ? Self.sharedDescription(sharedPhoneNumbers) : ""
        let hint = workspaceSummary.map { ". " + $0.detail } ?? ""
        setAccessibilityLabel(label + state + shared + hint); setAccessibilityValue(isSelected)
        refreshHelp()
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard (isSelected && !isSole) || hovering else { return }
        (isSelected && !isSole ? NSColor.quaternaryLabelColor : NSColor.quaternaryLabelColor.withAlphaComponent(0.06)).setFill()
        NSBezierPath(roundedRect: faceRect, xRadius: 6, yRadius: 6).fill()
    }
    override func layout() { super.layout(); refresh() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    // In-app dispatch of a title-bar press; the window server's own drag is held off by being a control (see above).
    override var mouseDownCanMoveWindow: Bool { false }
    /// The chip has no keyboard handling or focus ring, so it never joins the key-view loop, and assistive technology
    /// presses it rather than focusing it, as it could not focus the plain view this used to be.
    override var canBecomeKeyView: Bool { false }
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        selector == #selector(setAccessibilityFocused(_:)) ? false : super.isAccessibilitySelectorAllowed(selector)
    }
    /// `acceptsFirstResponder` stays true for the window server (see above), so a call that still tries to focus the
    /// chip is turned down here and the window returns focus to the terminal once the call has finished.
    override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { [weak self] in self?.onRefuseFocus?() }
        return false
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { event == nil || event?.type == .leftMouseDown }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if closeButton.alphaValue > 0, hit === closeButton || hit.isDescendant(of: closeButton) { return hit }
        return self
    }
    override func mouseDown(with event: NSEvent) {
        // The only tab stands in for the window title, so a double-click on it does what a title bar's would.
        if isSole, event.clickCount == 2, let window { endDrag(); TitlebarStrip.performDoubleClick(on: window); return }
        endDrag(); dragWindow = window; dragStart = window?.convertPoint(toScreen: event.locationInWindow)
        // AppKit can deliver mouse-up to another app even before we
        // cross the drag threshold. Release tracking on deactivation.
        dragDeactivateObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelDrag() }
        }
        onSelect?()
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, let window = dragWindow else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        // A few points of slack so a slightly shaky click is still a click.
        if !dragging, hypot(point.x - start.x, point.y - start.y) < 4 { return }
        if !dragging {
            dragKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53 else { return event }
                self?.cancelDrag(); return nil
            }
        }
        dragging = true
        onDrag?(point)
    }
    override func mouseUp(with event: NSEvent) {
        let point = dragging ? dragWindow?.convertPoint(toScreen: event.locationInWindow) : nil
        endDrag()
        if let point { onDrop?(point) }
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { cancelDrag() }
        super.viewWillMove(toWindow: newWindow)
    }
    func cancelDrag() { let wasDragging = dragging; endDrag(); if wasDragging { onCancelDrag?() } }
    private func endDrag() {
        if let dragKeyMonitor { NSEvent.removeMonitor(dragKeyMonitor) }
        if let dragDeactivateObserver { NotificationCenter.default.removeObserver(dragDeactivateObserver) }
        dragKeyMonitor = nil; dragDeactivateObserver = nil; dragStart = nil; dragWindow = nil; dragging = false
    }
    deinit {
        if let dragKeyMonitor { NSEvent.removeMonitor(dragKeyMonitor) }
        if let dragDeactivateObserver { NotificationCenter.default.removeObserver(dragDeactivateObserver) }
    }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { onClose?() } }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }
    override func accessibilityPerformPress() -> Bool { onSelect?(); return true }
    @objc private func closeClicked(_ sender: Any?) { onClose?() }
}

/// A tab menu entry that remembers which tabs it acts on.
final class TabMenuItem: NSMenuItem { var tabs: [NSTabViewItem] = [] }

/// A noninteractive label follows a tab outside its strip; the live panes stay put until drop.
@MainActor final class TabDragPreview: NSPanel {
    init(title: String) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 240, height: 32), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false; ignoresMouseEvents = true; hasShadow = true; level = .floating
        isOpaque = false; backgroundColor = .clear; isExcludedFromWindowsMenu = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let background = NSVisualEffectView(); background.material = .popover; background.state = .active
        background.wantsLayer = true; background.layer?.cornerRadius = 7; background.layer?.masksToBounds = true
        let label = NSTextField(labelWithString: title); label.lineBreakMode = .byTruncatingMiddle
        label.frame = NSRect(x: 10, y: 8, width: 220, height: 18); background.addSubview(label)
        contentView = background
    }
    func follow(_ point: NSPoint) { setFrameOrigin(NSPoint(x: point.x - 120, y: point.y - 16)); orderFront(nil) }
}

import AppKit

/// A close request must not enter a nested application-modal event loop or
/// enqueue more confirmations behind a sheet the user is already answering.
@MainActor final class CloseConfirmation {
    private var alert: NSAlert?
    @discardableResult func present(in window: NSWindow, title: String, message: String, action: String = "Close",
                                    destructive: Bool = false, completion: @escaping (Bool) -> Void) -> Bool {
        guard alert == nil, window.attachedSheet == nil else {
            window.attachedSheet?.makeKeyAndOrderFront(nil)
            return false
        }
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = message
        alert.addButton(withTitle: action); alert.addButton(withTitle: "Cancel")
        if destructive {
            alert.buttons[0].hasDestructiveAction = true
            alert.buttons[0].keyEquivalent = ""
            alert.buttons[1].keyEquivalent = "\r"
        } else {
            alert.buttons[0].keyEquivalent = "\r"; alert.buttons[1].keyEquivalent = "\u{1b}"
        }
        self.alert = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            alert.window.orderOut(nil)
            self?.alert = nil
            completion(response == .alertFirstButtonReturn)
        }
        return true
    }
    func cancel() {
        if let alert, let parent = alert.window.sheetParent { parent.endSheet(alert.window, returnCode: .abort) }
    }
}

@MainActor final class TerminalWindow: NSWindowController, NSWindowDelegate, NSTabViewDelegate, NSSplitViewDelegate {
    var quickDismiss: (() -> Void)?
    let tabs = NSTabView()
    /// The title-bar row: the tab strip and the new-tab button, laid out where the title would be.
    private let bar = TitlebarStrip()
    private let tabStrip = NSStackView()
    private var barLeading: NSLayoutConstraint!
    private var barTrailing: NSLayoutConstraint!
    private var barHeight: NSLayoutConstraint!
    /// The background the window chrome took from the focused pane's theme, so the title bar and the terminal
    /// read as one surface.
    private(set) var chromeBackground: NSColor?
    /// The pane that most recently had keyboard focus here; it stays undimmed while focus is elsewhere.
    private weak var lastFocusedTerminal: TerminalView?
    /// The pane each tab last had focused, held weakly both ways, so returning to a tab types where the user left off.
    private let tabFocus = NSMapTable<NSSplitView, TerminalView>.weakToWeakObjects()
    private(set) var tabChips: [TabChip] = []
    /// The tab being dragged. Chips are reused by position, so after a move the chip under the pointer shows a
    /// different tab; the drag follows the tab, not the chip.
    private weak var draggedTab: NSTabViewItem?
    private var dragOriginalIndex = 0
    private weak var dragOriginalSelection: NSTabViewItem?
    private var dragPreview: TabDragPreview?
    let headless: Bool
    private var closing = false
    /// Folder this window was opened with. The first tab and splits use this folder.
    /// Later tabs follow the focused pane's reported directory or its starting folder.
    /// Nil uses the Settings directory.
    let directory: String?
    /// Profile of the window's first pane. New tabs and splits take the focused pane's profile instead, so a
    /// window opened with a profile keeps it as it grows.
    let profile: UUID?
    /// Defaults to the system setting. Tests set this to force the sprite onto frame 0.
    var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { didSet { if reduceMotion != oldValue { refreshTabs() } } }
    /// Tabs (by their split view) whose programs reported work at the last chrome update.
    private var workingTabs: Set<ObjectIdentifier> = []
    /// Tabs whose work ended while they were out of view; each keeps a dot until it is shown.
    private var finishedTabs: Set<ObjectIdentifier> = []
    /// Tabs whose bell rang while they were out of view; each keeps a bell mark and a 🔔 title until it is shown.
    private var belledTabs: Set<ObjectIdentifier> = []
    /// While a tab is detached to reorder it, NSTabView selects a neighbour; that is not the user looking at it.
    private var reorderingTabs = false
    private var updateReminder: UpdateReminder?
    weak var app: AkittyApplication?
    private var palette: PaletteController?
    private let closeConfirmation = CloseConfirmation()
    let findBar = FindBar()
    private var findBarHeight: NSLayoutConstraint!
    private var findBarGap: NSLayoutConstraint!
    /// The query last sent to the core. Return advances when the field still holds it.
    private var searchedQuery: String?
    /// Remember the focused or palette-targeted pane while the find bar owns the keyboard.
    private weak var findTarget: TerminalView?
    var panes: [TerminalPane] { tabs.tabViewItems.flatMap { ($0.view as? NSSplitView)?.terminalPanes ?? [] } }
    var active: TerminalView? {
        if workspace != nil { return workspaceFocus }
        return (window?.firstResponder as? TerminalView) ?? selectedPane
    }
    /// The selected tab's first pane. `newTab()` selects its tab before returning,
    /// so a foreground action reads the pane it created even before focus settles.
    var selectedPane: TerminalView? { (tabs.selectedTabViewItem?.view as? NSSplitView)?.terminalPanes.first?.terminal }
    let workspace: WorkspaceTarget?
    private(set) var workspaceBar: WorkspaceBar?
    private var workspaceController: WorkspaceLayoutController?
    private var fullScreenSession = false
    private var endingWorkspace = false
    private var searchRequest = 0
    init(app: AkittyApplication, headless: Bool = false, directory: String? = nil, profile: UUID? = nil, restoredText: String? = nil, createInitialTab: Bool = true,
         workspaceSession: TerminalSession? = nil, workspaceSize: WorkspaceLayout.WindowSize? = nil) throws {
        workspace = workspaceSession?.workspace
        self.headless = headless
        self.directory = directory
        self.profile = profile
        self.app = app
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        // Mount the panes at the restored width. Even a temporary resize
        // can cause shells to redraw a wrapped prompt over retained output.
        let stored = workspaceSession?.workspacePane?.attachment.supportsWindowSize == true ? workspaceSize : nil
        let screen = stored == nil ? nil : NSScreen.main ?? NSScreen.screens.first
        let available = screen.map { NSWindow.contentRect(forFrameRect: $0.visibleFrame, styleMask: style).size }
        let size = WindowLayoutGeometry.workspaceContentSize(stored, available: available)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        window.title = TabTitle.appName; window.minSize = WindowLayoutGeometry.minimumSize; window.center()
        // The tabs take the title's place in the title bar; the title stays set for the Window menu,
        // Mission Control and assistive technology.
        window.titlebarAppearsTransparent = true; window.titleVisibility = .hidden
        // The controller owns the window and is itself released from windowWillClose; a window that also
        // releases itself on close risks an over-release, as every other window in the app already avoids.
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self; tabs.delegate = self; tabs.tabViewType = .noTabsNoBorder
        let content = NSView()
        bar.orientation = .horizontal; bar.spacing = 6; bar.distribution = .fill
        // Every tab gets an equal share of the bar up to `TabChip.maximumWidth`, and Auto Layout keeps it so as the
        // window resizes.
        // Chips touch and fill the bar's height, so no strip point between or around them is plain title bar that the
        // window server would drag the window by; each chip draws its face inset (`TabChip.faceRect`).
        tabStrip.orientation = .horizontal; tabStrip.spacing = 0; tabStrip.distribution = .fillEqually
        tabStrip.setHuggingPriority(.defaultLow, for: .horizontal)
        tabStrip.setAccessibilityElement(true); tabStrip.setAccessibilityRole(.tabGroup); tabStrip.setAccessibilityLabel("Terminal tabs")
        let plus = NSButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: "New terminal tab")!, target: self, action: #selector(addTab(_:)))
        plus.isBordered = false; plus.contentTintColor = .secondaryLabelColor; plus.toolTip = "New tab (⌘T)"; plus.setAccessibilityIdentifier("new-terminal-tab")
        plus.setContentHuggingPriority(.required, for: .horizontal)
        // Tabs stop at a comfortable width, leaving the rest of the title bar to move or zoom the window.
        let dragArea = TitlebarDragArea()
        dragArea.setContentHuggingPriority(.init(1), for: .horizontal)
        dragArea.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        bar.addArrangedSubview(tabStrip); bar.addArrangedSubview(plus); bar.addArrangedSubview(dragArea)
        let dragMinimum = dragArea.widthAnchor.constraint(greaterThanOrEqualToConstant: 40)
        dragMinimum.priority = .init(740)
        dragMinimum.isActive = true
        findBar.isHidden = true
        findBar.onChange = { [weak self] in self?.runSearch("latest") }
        findBar.onSubmit = { [weak self] shift in self?.runSearch(shift ? "previous" : "next") }
        findBar.onStep = { [weak self] previous in self?.runSearch(previous ? "previous" : "next") }
        findBar.onCancel = { [weak self] in self?.closeFind() }
        for view in [bar, findBar, tabs] { view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view) }
        if workspace != nil {
            let strip = WorkspaceBar(owner: self)
            workspaceBar = strip
            strip.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(strip)
            NSLayoutConstraint.activate([
                strip.leadingAnchor.constraint(equalTo: content.leadingAnchor), strip.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                strip.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        }
        findBarHeight = findBar.heightAnchor.constraint(equalToConstant: 0)
        // A hidden bar adds nothing between the tab strip and the terminals.
        findBarGap = tabs.topAnchor.constraint(equalTo: findBar.bottomAnchor)
        barLeading = bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 78)
        barTrailing = bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8)
        barHeight = bar.heightAnchor.constraint(equalToConstant: 28)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor), barLeading, barTrailing, barHeight,
            plus.widthAnchor.constraint(equalToConstant: 28), tabStrip.heightAnchor.constraint(equalTo: bar.heightAnchor),
            findBar.topAnchor.constraint(equalTo: bar.bottomAnchor), findBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            findBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8), findBarHeight, findBarGap,
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor), tabs.bottomAnchor.constraint(equalTo: workspaceBar?.topAnchor ?? content.bottomAnchor)
        ])
        window.contentView = content
        layoutTitlebar()
        NotificationCenter.default.addObserver(self, selector: #selector(preferencesChanged), name: .terminalPreferencesChanged, object: nil)
        // Only the app's own controller marks shared panes and tabs in this window.
        NotificationCenter.default.addObserver(self, selector: #selector(remoteControlChanged), name: .remoteControlChanged, object: app.remoteControl)
        // Increase Contrast and Reduce Transparency change the veil and capsule styles without changing appearance.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityDisplayChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        if createInitialTab { try newTab(profile: profile, restoredText: restoredText, workspaceSession: workspaceSession) }
        refreshUpdateReminder(app.updates.availableVersion)
        refreshChrome()
    }
    /// Fits the tab row to the title bar: as tall as the title bar, clear of the window buttons, and flush left in
    /// full screen where the buttons hide.
    func layoutTitlebar() {
        guard let window else { return }
        let height = window.frame.height - window.contentLayoutRect.height
        barHeight.constant = max(28, min(52, height.isFinite ? height : 28))
        var leading: CGFloat = 8
        if !window.styleMask.contains(.fullScreen) {
            // Before the title bar is laid out the buttons can report an empty frame; assume the standard three.
            let buttons = window.standardWindowButton(.zoomButton).flatMap { zoom in zoom.superview.map { $0.convert(zoom.frame, to: nil).maxX } } ?? 0
            leading = buttons > 20 ? buttons + 10 : 78
        }
        if barLeading.constant != max(8, leading) { barLeading.constant = max(8, leading) }
    }
    @objc func accessibilityDisplayChanged() {
        reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panes.forEach { $0.accessibilityDisplayChanged() }
    }
    @objc private func preferencesChanged() {
        // Panes reload their own preferences from the same notification; read their themes after they have.
        DispatchQueue.main.async { [weak self] in self?.refreshPaneFocus(animated: false, recolour: true) }
    }
    /// Window controls can take first responder while the workspace bar
    /// still names a pane. Keep menu actions, Find and the bar on that
    /// pane, and never accept a responder belonging to another tab.
    private var workspaceFocus: TerminalView? {
        guard let split = tabs.selectedTabViewItem?.view as? NSSplitView else { return nil }
        if let target = window?.firstResponder as? TerminalView,
           target.tabSplit === split {
            return target
        }
        return rememberedPane(in: split)?.terminal
    }
    /// The pane with keyboard focus, the find bar's pane while its field is edited, then the pane that last had
    /// focus, then the selected tab's first pane.
    var focusedTerminal: TerminalView? {
        if workspace != nil { return workspaceFocus }
        let open = panes.map(\.terminal)
        if let terminal = window?.firstResponder as? TerminalView, open.contains(where: { $0 === terminal }) { return terminal }
        if editingFind, let owner = searchOwner { return owner }
        if let last = lastFocusedTerminal, open.contains(where: { $0 === last }) { return last }
        return selectedPane
    }
    /// Outlines the focused pane and dims the others in tabs that hold more than one, and recolours the chrome.
    func refreshPaneFocus(animated: Bool = true, recolour: Bool = false) {
        let focused = focusedTerminal
        if let focused {
            lastFocusedTerminal = focused
            if let split = focused.tabSplit { tabFocus.setObject(focused, forKey: split) }
        }
        for item in tabs.tabViewItems {
            let tabPanes = (item.view as? NSSplitView)?.terminalPanes ?? []
            for pane in tabPanes {
                let state: PaneFocusVeil.State = tabPanes.count < 2 ? .plain : pane.terminal === focused ? .focused : .dimmed
                pane.setFocusState(state, animated: animated && item === tabs.selectedTabViewItem, recolour: recolour)
            }
        }
        // Focus moving to another pane of the tab moves the tab's title with it.
        if syncTabTitles() { refreshTabLabels() }
        refreshChrome()
        refreshWorkspaceBar()
        workspaceController?.changed()
    }
    /// The window takes the focused pane's background and the matching light or dark appearance, so labels, the
    /// find bar and sheets stay legible on it.
    private func refreshChrome() {
        guard let window else { return }
        let background = focusedTerminal.flatMap { NSColor(cgColor: $0.renderAppearance.backgroundColor) } ?? TerminalTheme.named(TerminalTheme.defaultID).backgroundColor
        guard background != chromeBackground else { return }
        chromeBackground = background
        window.backgroundColor = background
        window.appearance = NSAppearance(named: Self.isDark(background) ? .darkAqua : .aqua)
    }
    /// Relative luminance below the midpoint reads as a dark surface.
    nonisolated static func isDark(_ color: NSColor) -> Bool {
        guard let rgb = color.usingColorSpace(.sRGB) else { return true }
        func linear(_ value: CGFloat) -> CGFloat { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        let luminance = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        return luminance < 0.18
    }
    required init?(coder: NSCoder) { nil }
    func newTab() throws { try newTab(profile: inheritedProfile, copyDirectory: true) }
    /// While editing Find, keep its target even in an ordinary terminal window.
    private var commandTarget: TerminalView? { editingFind ? searchOwner : active }
    /// The focused pane's profile, even when that is the defaults (nil); the window's own profile only without a pane.
    private var inheritedProfile: UUID? { if let commandTarget { return commandTarget.profileID }; return profile }
    private func emptyTab() -> (NSTabViewItem, NSSplitView) {
        let split = workspace == nil ? NSSplitView() : WorkspaceSplitView()
        split.isVertical = true; split.dividerStyle = .thin
        if workspace != nil { split.delegate = self }
        let item = NSTabViewItem(identifier: UUID()); item.label = TabTitle.defaultTitle; item.view = split
        return (item, split)
    }
    /// Opens a tab whose first pane uses `profile` (nil: the Settings defaults). A tab chosen from New Tab with Profile
    /// passes `copyDirectory: false`, so it starts in the profile's (or Settings') folder rather than the focused pane's.
    /// A restored layout passes its saved folder as `directory`; nil there falls back to this window's folder.
    func newTab(profile: UUID?, copyDirectory: Bool = true, directory savedDirectory: String?? = nil, restoredText: String? = nil, workspaceSession: TerminalSession? = nil) throws {
        guard workspace == nil || workspaceSession != nil else { throw AkittyError.core("Open a separate window for a new terminal.") }
        let (item, split) = emptyTab()
        // Read the focused pane before the new tab becomes selected.
        let directory = savedDirectory ?? (copyDirectory ? directoryForNewTab() : nil)
        // Ordinary tabs already resolved their source pane's folder; a missing one uses the profile defaults.
        let useWindowDirectory = savedDirectory != nil
        let selected = tabs.selectedTabViewItem.map { tabs.indexOfTabViewItem($0) } ?? NSNotFound
        let index = selected == NSNotFound ? tabs.numberOfTabViewItems : selected + 1
        if index >= tabs.numberOfTabViewItems { tabs.addTabViewItem(item) } else { tabs.insertTabViewItem(item, at: index) }
        tabs.selectTabViewItem(item)
        do { try addPane(to: split, directory: directory, profile: profile, useWindowDirectory: useWindowDirectory, restoredText: restoredText, workspaceSession: workspaceSession) }
        catch { tabs.removeTabViewItem(item); refreshTabs(); throw error }
        refreshTabs()
    }
    /// Records this window's tabs, panes, split shares and starting folders for a named layout. The shell's
    /// reported directory wins while it still exists; otherwise the folder the pane started with is kept.
    /// `conversation` adds each pane's resumable agent conversation; only the saved workspace passes it.
    func captureLayout(includeTasks: Bool = false, conversation: (TerminalView) -> AgentConversation? = { _ in nil }) -> WindowLayout.Window {
        let selected = tabs.selectedTabViewItem.map { tabs.indexOfTabViewItem($0) } ?? 0
        let captured = tabs.tabViewItems.map { item -> WindowLayout.Tab in
            let panes = (item.view as? NSSplitView)?.arrangedSubviews.compactMap { $0 as? TerminalPane } ?? []
            return WindowLayout.Tab(panes: panes.map { pane in
                let reported = (try? pane.terminal.session.shellState())?.shell?.cwd
                let directory = reported.flatMap { Self.existingDirectory($0) ? $0 : nil } ?? pane.terminal.startingDirectory
                return WindowLayout.Pane(directory: directory, profile: pane.terminal.profileID, agent: conversation(pane.terminal),
                                         task: includeTasks ? pane.terminal.agentTask : nil)
            }, fractions: fractions(of: panes))
        }
        let frame = window?.frame ?? NSRect(x: 0, y: 0, width: 1000, height: 650)
        return WindowLayout.Window(frame: [Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height)], selectedTab: selected, tabs: captured)
    }
    func captureLayout(includeScrollback: Bool) throws -> WindowLayout.Window {
        var value = captureLayout()
        guard includeScrollback else { return value }
        for (tab, item) in tabs.tabViewItems.enumerated() {
            let panes = (item.view as? NSSplitView)?.arrangedSubviews.compactMap { $0 as? TerminalPane } ?? []
            for (pane, source) in panes.enumerated() {
                let text = try source.terminal.session.recentText()
                value.tabs[tab].panes[pane].scrollback = text.isEmpty ? nil : text
            }
        }
        return value
    }
    /// Each pane's width over the split's total. Before AppKit lays out a headless window every width is zero,
    /// so equal shares keep a captured layout usable.
    private func fractions(of panes: [TerminalPane]) -> [Double] {
        guard !panes.isEmpty else { return [] }
        let widths = panes.map { max(0, Double($0.frame.width)) }
        let total = widths.reduce(0, +)
        guard total > 0 else { return Array(repeating: 1 / Double(panes.count), count: panes.count) }
        return widths.map { $0 / total }
    }
    /// Builds a new window from a saved layout. The window opens in the first pane's folder (or the Settings
    /// folder), then every other pane and tab starts in its own saved folder. Processes are intentionally new.
    static func restored(app: AkittyApplication, headless: Bool = false, layout: WindowLayout.Window) throws -> TerminalWindow {
        let layoutTabs = layout.tabs.isEmpty ? [WindowLayout.Tab()] : layout.tabs
        let first = layoutTabs.first?.panes.first
        let controller = try TerminalWindow(app: app, headless: headless, directory: first.flatMap { restoringDirectory($0.directory) }, profile: first?.profile, restoredText: first?.scrollback)
        if let firstTab = layoutTabs.first, let split = controller.tabs.tabViewItems.first?.view as? NSSplitView {
            for pane in firstTab.panes.dropFirst() { try controller.addPane(to: split, directory: restoringDirectory(pane.directory), profile: .some(pane.profile), restoredText: pane.scrollback) }
        }
        for tab in layoutTabs.dropFirst() {
            let lead = tab.panes.first
            try controller.newTab(profile: lead?.profile, copyDirectory: false, directory: .some(lead.flatMap { restoringDirectory($0.directory) }), restoredText: lead?.scrollback)
            if let split = controller.tabs.selectedTabViewItem?.view as? NSSplitView {
                for pane in tab.panes.dropFirst() { try controller.addPane(to: split, directory: restoringDirectory(pane.directory), profile: .some(pane.profile), restoredText: pane.scrollback) }
            }
        }
        for (item, saved) in zip(controller.tabs.tabViewItems, layoutTabs) {
            let panes = (item.view as? NSSplitView)?.arrangedSubviews.compactMap { $0 as? TerminalPane } ?? []
            guard panes.count == saved.panes.count else { continue }
            for (pane, record) in zip(panes, saved.panes) {
                guard let task = record.task, task.task.hasOriginalCheckout, task.task.containsDirectory(record.directory),
                      pane.terminal.startingDirectory == record.directory else { continue }
                pane.terminal.agentTask = task
            }
        }
        controller.refreshTabLabels()
        // Saved indices are literal; selectTab(at:) reserves 8 for the Command-9 last-tab shortcut.
        controller.tabs.selectTabViewItem(at: min(max(0, layout.selectedTab), controller.tabs.numberOfTabViewItems - 1))
        controller.window?.setFrame(WindowLayoutGeometry.restoredFrame(layout.frame), display: false)
        // addPane queues its own equal-width layout, so saved shares must be applied after those blocks run.
        DispatchQueue.main.async { [weak controller] in controller?.applyFractions(layoutTabs) }
        return controller
    }
    /// A saved folder is reused only while it is still an existing absolute directory; otherwise the window default applies.
    private static func restoringDirectory(_ path: String) -> String? {
        existingDirectory(path) ? path : nil
    }
    private func applyFractions(_ layoutTabs: [WindowLayout.Tab]) {
        window?.layoutIfNeeded()
        for (item, tab) in zip(tabs.tabViewItems, layoutTabs) {
            guard let split = item.view as? NSSplitView else { continue }
            let count = split.arrangedSubviews.count
            guard count > 1 else { continue }
            split.setTerminalShares(tab.fractions.count == count ? tab.fractions : Array(repeating: 1, count: count))
        }
    }
    /// The focused pane's current directory, copied at the moment the tab is created.
    /// A missing or non-directory report falls back to where that pane started, including profile tabs.
    private func directoryForNewTab() -> String? {
        guard let terminal = commandTarget else { return directory }
        let reported = (try? terminal.session.shellState())?.shell?.cwd
        if let reported, Self.existingDirectory(reported) { return reported }
        return Self.existingDirectory(terminal.startingDirectory) ? terminal.startingDirectory : nil
    }
    /// True when `path` is an absolute directory the new shell can start in.
    static func existingDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
    @discardableResult
    private func addPane(to split: NSSplitView, directory paneDirectory: String? = nil, at index: Int? = nil,
                         profile paneProfile: UUID?? = nil, useWindowDirectory: Bool = true, restoredText: String? = nil,
                         workspaceSession: TerminalSession? = nil, below anchor: TerminalPane? = nil, focus: Bool = true) throws -> TerminalPane? {
        guard workspace == nil || workspaceSession != nil else { throw AkittyError.core("Open a separate window for a new terminal.") }
        // A restart replaces a pane, so it may briefly hold a ninth before the old one is removed.
        guard index != nil || split.terminalPanes.count < WorkspaceLayout.limit else { return nil }
        // A split takes the profile of the pane it splits from; an explicit profile (even nil, the defaults) wins.
        let inheritedDirectory = useWindowDirectory ? directory.flatMap { Self.existingDirectory($0) ? $0 : nil } : nil
        let pane = try TerminalPane(headless: headless, directory: paneDirectory ?? inheritedDirectory, profile: paneProfile ?? inheritedProfile, restoredText: restoredText, workspaceSession: workspaceSession)
        // A restart inserts in place; a new split appends as before.
        if let anchor {
            guard let root = split as? WorkspaceSplitView else { throw AkittyError.core("Select a workspace pane.") }
            try root.insert(pane, below: anchor)
        } else if let index { split.insertArrangedSubview(pane, at: min(max(index, 0), split.arrangedSubviews.count)) }
        else { split.addArrangedSubview(pane) }
        app?.registerAgentTerminal(pane.terminal)
        bindPane(pane, in: split)
        // Share the width at once, so a pane is never laid out at its minimum before the deferred pass below
        // (for example when Find opens in the same turn). The deferred pass repeats it after the window settles.
        if anchor == nil, split.bounds.width > 0 {
            split.adjustSubviews()
            split.setTerminalShares(Array(repeating: 1, count: split.arrangedSubviews.count))
        }
        // Both attachment and structural edits supply their own shares.
        // Never queue an equal-width pass behind those committed weights.
        if workspaceSession?.workspacePane == nil {
            DispatchQueue.main.async { [weak split] in
                guard let split else { return }
                split.adjustSubviews()
                split.setTerminalShares(Array(repeating: 1, count: split.arrangedSubviews.count))
            }
        }
        if focus { window?.makeFirstResponder(pane.terminal) }
        return pane
    }
    /// Window callbacks follow the pane when its tab moves; session registration stays unchanged.
    private func bindPane(_ pane: TerminalPane, in split: NSSplitView) {
        pane.terminal.onExit = { [weak self, weak pane] in
            guard let self, let pane, self.workspace == nil else { return }
            self.close(pane.terminal)
        }
        // The pane paces its program's titles; the tab takes one only from the pane it names (see `syncTabTitles`).
        pane.terminal.onTitle = { [weak pane] title in pane?.receiveTitle(title) }
        pane.onShownTitle = { [weak self] in
            guard let self, self.syncTabTitles() else { return }
            self.refreshTabLabels()
        }
        // An out-of-view bell marks the tab until the user looks, independently of the bell sound setting.
        pane.terminal.onBell = { [weak self, weak split] in
            guard let self, let split, !self.inView(split), (split as? WorkspaceSplitView)?.lostWriter != true else { return }
            self.belledTabs.insert(ObjectIdentifier(split)); self.refreshTabs()
        }
        // Every tab reports, not only the selected one: background tabs are the ones whose state matters most.
        pane.terminal.onChrome = { [weak self, weak split] _ in
            guard let self, let split else { return }
            self.refreshActivity(of: split)
        }
        // Agent hooks report turns independently of program chrome; they mark the tab the same way.
        pane.terminal.onAgentActivity = { [weak self, weak split] in
            guard let self, let split else { return }
            self.refreshActivity(of: split)
            self.app?.agentOverview?.scheduleRefresh()
        }
        pane.terminal.onWorkspaceStateChange = { [weak self, weak split] in
            guard let self, let split else { return }
            self.refreshActivity(of: split)
        }
        pane.terminal.onFocusChange = { [weak self, weak terminal = pane.terminal] in
            if let terminal, terminal.window?.isKeyWindow == true, terminal.window?.firstResponder === terminal {
                terminal.agentAttention.acknowledge()
            }
            self?.refreshPaneFocus()
        }
        if let app {
            let controller = app.remoteControl
            let share = controller.share(for: pane.terminal)
            pane.sharedPhoneNumber = controller.shares.count > 1 ? share?.number : nil
            pane.sharedWithPhone = share != nil
        }
    }
    @objc private func remoteControlChanged() { refreshRemoteControlMarkers() }
    /// Keeps pane corners and tab badges in step with the app's Remote Control shares. Unchanged
    /// panes and chips ignore the assignment, so unshared tabs are not laid out or redrawn.
    private func refreshRemoteControlMarkers() {
        let controller = app?.remoteControl
        let active = controller?.isActive == true
        let several = (controller?.shares.count ?? 0) > 1
        for pane in panes {
            let share = active ? controller?.share(for: pane.terminal) : nil
            pane.sharedPhoneNumber = several ? share?.number : nil
            pane.sharedWithPhone = share != nil
        }
        for (chip, item) in zip(tabChips, tabs.tabViewItems) {
            let split = item.view as? NSSplitView
            let terminals = split?.terminalPanes.map(\.terminal) ?? []
            let numbers = active && several
                ? Array(Set(terminals.compactMap { controller?.share(for: $0)?.number })).sorted()
                : []
            let shared = active && terminals.contains { controller?.share(for: $0) != nil }
            chip.sharedPhoneNumbers = numbers
            chip.sharedWithPhone = shared
        }
    }
    /// Split the tab holding `terminal` (or the active pane) and return the new
    /// pane. Unlike the key command, a full tab reports why instead of doing nothing.
    func splitPane(containing terminal: TerminalView?) throws -> TerminalView {
        guard workspace == nil else { throw AkittyError.core("Use the Shell menu to split a persistent workspace pane.") }
        guard let target = terminal ?? active else { throw AkittyError.core("Open an AkiTTY terminal first.") }
        guard let item = tabs.tabViewItems.first(where: { (($0.view as? NSSplitView)?.arrangedSubviews ?? []).contains { ($0 as? TerminalPane)?.terminal === target } }),
              let split = item.view as? NSSplitView else {
            throw AkittyError.core("That terminal is no longer open. Choose a current AkiTTY terminal.")
        }
        // Check before selecting, so a refused split leaves the user's tab and focus alone.
        guard split.arrangedSubviews.count < 8 else { throw AkittyError.core("This tab already has 8 panes.") }
        tabs.selectTabViewItem(item)
        guard let pane = try addPane(to: split, profile: .some(target.profileID)) else { throw AkittyError.core("This tab already has 8 panes.") }
        return pane.terminal
    }
    /// Restart the focused pane, keeping its tab and index.
    func restartFocusedPane() { if let terminal = commandTarget { restart(terminal) } }
    /// Replaces a pane with a fresh shell in the same slot, so an engine failure is recoverable.
    private func restart(_ terminal: TerminalView) {
        guard workspace == nil, panes.contains(where: { $0.terminal === terminal }) else { return }
        // An exited pane (including an engine failure) has nothing left to stop, so restart at once.
        if terminal.snapshot?.exited == true { replace(terminal); return }
        guard let window else { return }
        closeConfirmation.present(in: window, title: "Restart this terminal?", message: "Running processes will be stopped.") { [weak self, weak terminal] approved in
            if approved, let terminal { self?.replace(terminal) }
        }
    }
    private func replace(_ terminal: TerminalView) {
        guard let pane = panes.first(where: { $0.terminal === terminal }), let split = pane.superview as? NSSplitView,
              let index = split.arrangedSubviews.firstIndex(of: pane) else { return }
        // A failed session may no longer report, so fall back to where this pane started.
        let reported = (try? terminal.session.shellState())?.shell?.cwd
        let preferred = reported.flatMap { Self.existingDirectory($0) ? $0 : nil }
            ?? (Self.existingDirectory(terminal.startingDirectory) ? terminal.startingDirectory : nil)
        var directory = preferred
        var restoredText: String?
        let task = terminal.agentTask.flatMap { $0.task.hasOriginalCheckout ? $0 : nil }
        if let task {
            directory = preferred.flatMap { task.task.containsDirectory($0) ? $0 : nil } ?? task.task.worktree
        } else if terminal.agentTask != nil {
            directory = nil
            restoredText = "AkiTTY: the original task worktree is unavailable. Opened a fresh shell.\n"
        }
        do {
            // Insert before removing: an empty split would close the tab (and window) in between.
            guard let replacement = try addPane(to: split, directory: directory, at: index, profile: .some(terminal.profileID),
                                                useWindowDirectory: false, restoredText: restoredText) else { return }
            replacement.terminal.agentTask = task
            remove(terminal)
            window?.makeFirstResponder(replacement.terminal)
            refreshTabs()
        } catch { NSAlert(error: error).runModal() }
    }
    @objc private func addTab(_ sender: Any?) { perform(.newTab) }
    /// The pane a tab last had focused while it is still there, else its first pane. Selecting the tab focuses it.
    private func rememberedPane(in split: NSSplitView) -> TerminalPane? {
        let tabPanes = split.terminalPanes
        let remembered = tabFocus.object(forKey: split)
        return tabPanes.first { $0.terminal === remembered } ?? tabPanes.first
    }
    private func titlePane(in item: NSTabViewItem, focused: TerminalView?) -> TerminalPane? {
        guard let split = item.view as? NSSplitView else { return nil }
        return split.terminalPanes.first(where: { $0.terminal === focused })
            ?? rememberedPane(in: split)
    }
    /// Each tab names one pane: the focused one, or the one selecting the tab would focus while focus is in another
    /// tab (`rememberedPane`). Every pane used to rename its tab, so programs in split panes took turns at the
    /// title, several times a second when they animate it. The item keeps the pane's title, including the core's
    /// default-title sentinel; the chip and the window add the bell prefix when they show it. True when a label
    /// changed.
    @discardableResult private func syncTabTitles() -> Bool {
        let focused = focusedTerminal
        var changed = false
        for item in tabs.tabViewItems {
            guard let named = titlePane(in: item, focused: focused) else { continue }
            let title = named.terminal.session.workspaceLabel ?? named.terminal.agentTask?.label ?? named.shownTitle ?? TabTitle.defaultTitle
            if item.label != title { item.label = title; changed = true }
        }
        return changed
    }
    /// Keep the window title and stored tab name independent of local navigation labels.
    private func nameChip(_ chip: TabChip, for item: NSTabViewItem) {
        let title = TabTitle.label(item.label, bell: belled(item))
        guard workspace != nil, let session = titlePane(in: item, focused: focusedTerminal)?.terminal.session,
              session.workspaceLabel == item.label else {
            chip.workspacePaneNumber = nil
            chip.label = title
            chip.labelHelp = nil
            return
        }
        chip.workspacePaneNumber = session.workspacePane?.id
        let label = app?.workspacePaneLabels.label(for: session)
        chip.label = label.map { "\(title) [\($0)]" } ?? title
        chip.labelHelp = label == nil ? nil : chip.label
    }
    func refreshWorkspaceLabels() {
        syncTabTitles()
        refreshTabLabels()
        refreshWorkspaceBar()
    }
    /// Shows the items' labels in their chips and the window title, without rebuilding the strip.
    private func refreshTabLabels() {
        for (chip, item) in zip(tabChips, tabs.tabViewItems) { nameChip(chip, for: item) }
        refreshWindowTitle()
    }
    private func refreshTabs() {
        syncTabTitles()
        // Chips are reused, not rebuilt, so a title change under the pointer keeps the hover state.
        while tabChips.count > tabs.numberOfTabViewItems { tabChips.removeLast().removeFromSuperview() }
        while tabChips.count < tabs.numberOfTabViewItems {
            let chip = TabChip(); chip.translatesAutoresizingMaskIntoConstraints = false
            // Soft, so many tabs truncate their titles instead of forcing the window wider.
            let minimum = chip.widthAnchor.constraint(greaterThanOrEqualToConstant: 64); minimum.priority = .defaultHigh; minimum.isActive = true
            chip.widthAnchor.constraint(lessThanOrEqualToConstant: TabChip.maximumWidth).isActive = true
            let preferred = chip.widthAnchor.constraint(equalToConstant: TabChip.maximumWidth); preferred.priority = .init(260); preferred.isActive = true
            tabStrip.addArrangedSubview(chip); tabChips.append(chip)
            chip.heightAnchor.constraint(equalTo: tabStrip.heightAnchor).isActive = true
        }
        let sole = tabs.numberOfTabViewItems == 1
        for (index, (chip, item)) in zip(tabChips, tabs.tabViewItems).enumerated() {
            nameChip(chip, for: item); chip.isSelected = item === tabs.selectedTabViewItem; chip.activity = activity(of: item)
            chip.isSole = sole
            chip.shortcut = sole ? "" : shortcut(forTab: index)
            chip.onSelect = { [weak self, weak item] in
                guard let self, let item else { return }
                self.draggedTab = item; self.dragOriginalIndex = self.tabs.indexOfTabViewItem(item)
                self.dragOriginalSelection = self.tabs.selectedTabViewItem
                self.tabs.selectTabViewItem(item)
            }
            chip.onDrag = { [weak self] point in self?.dragTab(to: point) }
            chip.onDrop = { [weak self] point in self?.dropTab(at: point) }
            chip.onCancelDrag = { [weak self] in self?.cancelTabDrag() }
            chip.onRefuseFocus = { [weak self] in self?.restoreTerminalFocus() }
            chip.onClose = { [weak self, weak item] in if let item { self?.closeTab(item) } }
            chip.contextMenu = { [weak self, weak item] in self.flatMap { owner in item.map(owner.tabMenu) } ?? NSMenu() }
        }
        refreshRemoteControlMarkers()
        refreshWindowTitle()
        refreshPaneFocus()
    }
    /// The window names the selected tab, so switching tabs or acknowledging its bell renames it at once.
    private func refreshWindowTitle() {
        guard let item = tabs.selectedTabViewItem else { return }
        window?.title = TabTitle.window(item.label, bell: belled(item))
    }
    private func belled(_ item: NSTabViewItem) -> Bool {
        (item.view as? NSSplitView).map { belledTabs.contains(ObjectIdentifier($0)) } ?? false
    }
    /// Moves a tab to a new position, keeping it selected if it was.
    func moveTab(_ item: NSTabViewItem, to index: Int) {
        let from = tabs.indexOfTabViewItem(item)
        guard from != NSNotFound, from != index, tabs.tabViewItems.indices.contains(index) else { return }
        reorderingTabs = true
        if tabs.selectedTabViewItem === item {
            // Removing the selected item makes AppKit select a neighbor.
            // That can end a Find edit and disturb the focused split. Move
            // only the intervening background tabs around the live view.
            let step = from < index ? 1 : -1
            for slot in stride(from: from, to: index, by: step) {
                let adjacent = tabs.tabViewItem(at: slot + step)
                tabs.removeTabViewItem(adjacent); tabs.insertTabViewItem(adjacent, at: slot)
            }
        } else {
            tabs.removeTabViewItem(item); tabs.insertTabViewItem(item, at: index)
        }
        reorderingTabs = false
        refreshTabs()
    }
    var allowsTabTransfer: Bool {
        workspace == nil && !closing && quickDismiss == nil && window != nil && window?.attachedSheet == nil && NSApp.modalWindow == nil && app?.allowsTabTransfer == true
    }
    /// Reordering inside this window needs no application coordinator, so the quick terminal can reorder too.
    private var allowsTabReorder: Bool {
        !closing && !workspaceEditing && window != nil && window?.attachedSheet == nil && NSApp.modalWindow == nil
            && app?.allowsTabTransfer != false && (workspace == nil || focusedTerminal?.session.workspaceDisconnected == false)
    }
    // Mouse tracking can be in progress even before the drag crosses its
    // threshold. Reorder commands must never compete with drop or Escape.
    private func destination(for item: NSTabViewItem, command: NativeCommand) -> Int? {
        guard let step = command.tabMove, allowsTabReorder, !reorderingTabs,
              !tabChips.contains(where: \.trackingTab) else { return nil }
        let index = tabs.indexOfTabViewItem(item)
        guard index != NSNotFound, tabs.tabViewItems.indices.contains(index + step) else { return nil }
        return index + step
    }
    func canMoveSelectedTab(_ command: NativeCommand) -> Bool {
        guard let item = tabs.selectedTabViewItem else { return false }
        return destination(for: item, command: command) != nil
    }
    private func moveTab(_ item: NSTabViewItem, using command: NativeCommand) {
        guard let index = destination(for: item, command: command) else { return }
        let from = tabs.indexOfTabViewItem(item)
        moveTab(item, to: index)
        if let window {
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: "Moved tab \(from + 1) to position \(index + 1) of \(tabs.numberOfTabViewItems).",
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ])
        }
    }
    func canTransferTab(_ item: NSTabViewItem) -> Bool {
        allowsTabTransfer && tabs.indexOfTabViewItem(item) != NSNotFound && (item.view as? NSSplitView)?.arrangedSubviews.isEmpty == false
    }
    /// Drops land anywhere along the title-bar row, with vertical slack for a slightly diagonal drag. The strip is
    /// only as wide as its tabs, so a drop on the free space past them (where a new tab would go) appends.
    func tabInsertionIndex(at point: NSPoint) -> Int? {
        guard allowsTabTransfer, let window else { return nil }
        let inWindow = window.convertPoint(fromScreen: point)
        guard bar.bounds.insetBy(dx: -12, dy: -16).contains(bar.convert(inWindow, from: nil)) else { return nil }
        let local = tabStrip.convert(inWindow, from: nil)
        return tabChips.firstIndex { local.x < $0.frame.midX } ?? tabs.numberOfTabViewItems
    }
    /// The source's title-bar row is the reorder band. Extending it beyond the row swallows tear-offs just
    /// below the title bar and can reorder tabs even when the pointer is already above the window.
    private func isInReorderBand(_ point: NSPoint) -> Bool {
        guard let window else { return false }
        let inWindow = window.convertPoint(fromScreen: point)
        // The quick terminal cannot tear off tabs, so keep its tolerance for a slightly diagonal reorder.
        if quickDismiss != nil {
            guard (window.frame.minX...window.frame.maxX).contains(point.x) else { return false }
            let local = tabStrip.convert(inWindow, from: nil)
            let reach = TabChip.faceHeight / 2 + 1 + 24
            return abs(local.y - tabStrip.bounds.midY) <= reach
        }
        guard window.frame.contains(point) else { return false }
        let local = bar.convert(inWindow, from: nil)
        return local.y >= bar.bounds.minY && local.y < bar.bounds.maxY
    }
    /// Something tried to focus a tab chip (assistive technology or a programmatic call); typing belongs in the
    /// selected tab's terminal, so focus goes back there unless something else took it meanwhile.
    private func restoreTerminalFocus() {
        guard let window, window.firstResponder === window || window.firstResponder == nil,
              let pane = (tabs.selectedTabViewItem?.view as? NSSplitView).flatMap(rememberedPane(in:)) else { return }
        window.makeFirstResponder(pane.terminal)
    }
    /// The topmost window at `point` across every app on the active Space. Nil when another app's
    /// window, or nothing of ours, is there, so a covered or off-Space window never takes the drop.
    /// The window server's topmost window number at a screen point. Tests replace it, since other apps'
    /// windows on the test machine would otherwise decide where a synthetic drop lands.
    static var windowNumberAtPoint: (NSPoint) -> Int = { NSWindow.windowNumber(at: $0, belowWindowWithWindowNumber: 0) }
    private func frontmostAppWindow(at point: NSPoint) -> NSWindow? {
        let number = Self.windowNumberAtPoint(point)
        guard let hit = NSApp.windows.first(where: { $0.windowNumber == number }), hit.isOnActiveSpace,
              hit.isVisible, !hit.isMiniaturized, !hit.ignoresMouseEvents else { return nil }
        return hit
    }
    private func detachTab(_ item: NSTabViewItem, at point: NSPoint? = nil) -> Bool {
        guard let app else { return false }
        do { return try app.moveTabToNewWindow(item, from: self, at: point) != nil }
        catch { NSAlert(error: error).runModal(); return false }
    }
    private func dragTab(to point: NSPoint) {
        guard allowsTabReorder, let item = draggedTab else { return }
        if isInReorderBand(point) {
            dragPreview?.orderOut(nil)
            guard let window else { return }
            let x = tabStrip.convert(window.convertPoint(fromScreen: point), from: nil).x
            if let index = tabChips.firstIndex(where: { x < $0.frame.maxX }) ?? tabChips.indices.last { moveTab(item, to: index) }
        } else if canTransferTab(item) {
            if dragPreview == nil { dragPreview = TabDragPreview(title: item.label) }
            dragPreview?.follow(point)
        }
    }
    private func dropTab(at point: NSPoint) {
        let item = draggedTab, originalSelection = dragOriginalSelection, originalIndex = dragOriginalIndex
        dragPreview?.orderOut(nil); dragPreview = nil; draggedTab = nil; dragOriginalSelection = nil
        guard let item else { return }
        var accepted = false
        defer { if !accepted { restoreTabDrag(item, index: originalIndex, selection: originalSelection) } }
        guard canTransferTab(item), let app else { accepted = allowsTabReorder && isInReorderBand(point); return }
        // Hit the frontmost window, so a sheet, settings window or another app never drops through to a terminal behind it.
        guard let hit = frontmostAppWindow(at: point) else {
            accepted = detachTab(item, at: point); return
        }
        guard let destination = hit.windowController as? TerminalWindow, destination.app === app else { return }
        if destination === self {
            // A window's only tab dropped on its own content stays put: detaching would just replace the window.
            accepted = isInReorderBand(point) || (tabs.numberOfTabViewItems > 1 && detachTab(item, at: point))
        } else if let index = destination.tabInsertionIndex(at: point), transferTab(item, to: destination, at: index) {
            accepted = true
            destination.showWindow(nil); destination.window?.makeKeyAndOrderFront(nil)
        }
    }
    func windowWillBeginSheet(_ notification: Notification) {
        // Selection may have opened a review for the dragged tab. Keep
        // that tab in place and let the sheet receive Escape and mouse-up.
        cancelTabDrag(restore: false)
        tabChips.forEach { $0.cancelDrag() }
    }
    private func cancelTabDrag(restore: Bool = true) {
        let item = draggedTab, selection = dragOriginalSelection, index = dragOriginalIndex
        dragPreview?.orderOut(nil); dragPreview = nil
        draggedTab = nil; dragOriginalSelection = nil
        if restore, let item { restoreTabDrag(item, index: index, selection: selection) }
    }
    private func restoreTabDrag(_ item: NSTabViewItem, index: Int, selection: NSTabViewItem?) {
        guard allowsTabReorder else { return }
        if tabs.indexOfTabViewItem(item) != NSNotFound { moveTab(item, to: max(0, min(index, tabs.numberOfTabViewItems - 1))) }
        if let selection, tabs.indexOfTabViewItem(selection) != NSNotFound { tabs.selectTabViewItem(selection) }
    }
    /// Moves the retained split tree atomically on the main actor. No PTY is opened, closed or registered again.
    @discardableResult func transferTab(_ item: NSTabViewItem, to destination: TerminalWindow, at index: Int) -> Bool {
        guard destination !== self, canTransferTab(item), destination.allowsTabTransfer,
              let app, destination.app === app, (0...destination.tabs.numberOfTabViewItems).contains(index),
              let split = item.view as? NSSplitView else { return false }
        let moved = split.arrangedSubviews.compactMap { $0 as? TerminalPane }
        guard !moved.isEmpty, moved.allSatisfy({ !$0.terminal.isShutdown }) else { return false }
        let shares = fractions(of: moved), key = ObjectIdentifier(split)
        // The Find target is the pane the user was searching, even when the field editor holds focus
        // or the tab is in the background, so it wins over the first responder.
        let searched = findTarget.flatMap { target in moved.contains { $0.terminal === target } ? target : nil }
        let responder = window?.firstResponder
        let focused = searched ?? moved.first {
            $0.terminal === responder || $0.capsule.reclaimButton === responder
        }?.terminal ?? rememberedPane(in: split)?.terminal
        let movingSelected = tabs.selectedTabViewItem === item, keepFindFocus = editingFind && !movingSelected
        let remainingFocus = movingSelected ? nil : window?.firstResponder as? TerminalView
        if searched != nil { releaseFind(of: moved.map(\.terminal), hideBar: movingSelected) }
        reorderingTabs = true; destination.reorderingTabs = true
        let wasWorking = workingTabs.remove(key) != nil, wasFinished = finishedTabs.remove(key) != nil, wasBelled = belledTabs.remove(key) != nil
        tabs.removeTabViewItem(item)
        for pane in moved { destination.bindPane(pane, in: split) }
        destination.tabs.insertTabViewItem(item, at: index); destination.tabs.selectTabViewItem(item)
        if wasWorking { destination.workingTabs.insert(key) }
        if wasFinished { destination.finishedTabs.insert(key) }
        if wasBelled { destination.belledTabs.insert(key) }
        reorderingTabs = false; destination.reorderingTabs = false
        // The normal selection callbacks were suppressed during the move. Restore focus before
        // refreshing chrome, which records the focused pane and uses it for the tab title.
        if let focused { destination.window?.makeFirstResponder(focused) }
        if keepFindFocus { window?.makeFirstResponder(findBar.field) }
        else if let next = remainingFocus ?? (tabs.selectedTabViewItem?.view as? NSSplitView).flatMap(rememberedPane(in:))?.terminal {
            window?.makeFirstResponder(next)
        }
        refreshTabs(); destination.refreshTabs()
        destination.window?.layoutIfNeeded()
        destination.restoreTabShares(shares, item: item, split: split)
        // AppKit may lay out the adopted split again after the window is shown.
        DispatchQueue.main.async { [weak destination, weak split, weak item] in
            guard let destination, let split, let item, destination.tabs.indexOfTabViewItem(item) != NSNotFound else { return }
            destination.window?.layoutIfNeeded(); destination.restoreTabShares(shares, item: item, split: split)
        }
        if searched == nil { focused?.poll() }
        if destination.window?.isKeyWindow == true { destination.acknowledgeSelectedTab() }
        if tabs.numberOfTabViewItems == 0 { window?.close(); return true }
        // removeTabViewItem selected the next tab while didSelect was suppressed, so acknowledge it here.
        if window?.isKeyWindow == true { acknowledgeSelectedTab() }
        return true
    }
    private func restoreTabShares(_ shares: [Double], item: NSTabViewItem, split: NSSplitView) {
        guard tabs.indexOfTabViewItem(item) != NSNotFound, split.arrangedSubviews.count == shares.count else { return }
        split.adjustSubviews()
        split.setTerminalShares(shares)
    }
    /// ⌘1 to ⌘8 select that tab and ⌘9 the last one; an index past the last tab does nothing.
    /// Selects the tab holding `terminal`, brings this window forward and focuses that pane.
    func focus(_ terminal: TerminalView) {
        guard let root = terminal.tabSplit, let item = tabs.tabViewItems.first(where: { $0.view === root }) else { return }
        tabs.selectTabViewItem(item)
        showWindow(nil); window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(terminal)
        if workspace != nil { refreshPaneFocus() }
    }
    /// Moves to the tab `step` places away, wrapping at either end, as Safari and Terminal do.
    func selectAdjacentTab(_ step: Int) {
        let count = tabs.numberOfTabViewItems
        guard count > 1, let selected = tabs.selectedTabViewItem else { return }
        let index = tabs.indexOfTabViewItem(selected)
        tabs.selectTabViewItem(at: ((index + step) % count + count) % count)
    }
    /// Focuses the pane `step` places away in the selected tab, wrapping at either end.
    func focusAdjacentPane(_ step: Int, from terminal: TerminalView? = nil) {
        guard let split = tabs.selectedTabViewItem?.view as? NSSplitView else { return }
        let tabPanes = split.terminalPanes.map(\.terminal)
        guard tabPanes.count > 1 else { return }
        let origin = terminal ?? focusedTerminal
        let current = origin.flatMap { focused in tabPanes.firstIndex { $0 === focused } } ?? 0
        let next = tabPanes[((current + step) % tabPanes.count + tabPanes.count) % tabPanes.count]
        window?.makeFirstResponder(next)
        refreshPaneFocus()
    }
    func selectTab(at index: Int) {
        let target = index == 8 ? tabs.numberOfTabViewItems - 1 : index
        if tabs.tabViewItems.indices.contains(target) { tabs.selectTabViewItem(at: target) }
    }
    func refreshUpdateReminder(_ version: String?) {
        if let old = updateReminder, let index = window?.titlebarAccessoryViewControllers.firstIndex(of: old) { window?.removeTitlebarAccessoryViewController(at: index) }
        updateReminder = nil
        if let version, let updater = app?.updates { let reminder = UpdateReminder(version: version, updater: updater); window?.addTitlebarAccessoryViewController(reminder); updateReminder = reminder }
        // The reminder sits at the title bar's trailing edge, over the tab row; keep the tabs clear of it.
        barTrailing.constant = -(8 + (updateReminder.map { $0.view.frame.width + 8 } ?? 0))
    }
    private func reportingPanes(in split: NSSplitView) -> [TerminalView] {
        split.terminalPanes.compactMap { pane in
            let terminal = pane.terminal
            switch terminal.workspaceDisplayState {
            case nil, .notifications, .polling: return terminal
            case .connecting, .disconnected, .stale, .exited, .failed: return nil
            }
        }
    }
    /// Whether the user can see this tab now: it is selected in the key window.
    private func inView(_ split: NSSplitView) -> Bool { tabs.selectedTabViewItem?.view === split && window?.isKeyWindow == true }
    private func refreshActivity(of split: NSSplitView) {
        let id = ObjectIdentifier(split)
        if (split as? WorkspaceSplitView)?.lostWriter == true {
            // Losing the writer is not a completed turn, even in an unseen tab.
            workingTabs.remove(id); finishedTabs.remove(id); belledTabs.remove(id)
            refreshTabs()
            return
        }
        // A failed turn the person is looking at needs no mark.
        if inView(split) { clearAgentErrors(in: split) }
        let current = reportingPanes(in: split)
        let working = current.filter {
            ($0.snapshot?.exited == false && $0.snapshot?.chrome?.isWorking == true)
                || $0.agentActivity.map { $0.state != .error } == true
        }
        if !working.isEmpty {
            workingTabs.insert(id); finishedTabs.remove(id)
            (split as? WorkspaceSplitView)?.lastWorkingSessions = Set(working.map { $0.session.id })
        } else if let group = split as? WorkspaceSplitView,
                  !current.contains(where: { group.lastWorkingSessions.contains($0.session.id) }) {
            workingTabs.remove(id); finishedTabs.remove(id)
        } else if workingTabs.remove(id) != nil, !inView(split) { finishedTabs.insert(id) }
        refreshTabs()
    }
    private func activity(of item: NSTabViewItem) -> TabActivity {
        guard let split = item.view as? NSSplitView, (split as? WorkspaceSplitView)?.lostWriter != true else { return .none }
        // A bell asks for the user, so it outranks the sprite until the tab is shown.
        if belledTabs.contains(ObjectIdentifier(split)) { return .bell }
        let current = reportingPanes(in: split)
        guard !current.isEmpty else { return .none }
        let reports = current.compactMap { $0.snapshot?.program_status?.active }
        let agents = current.compactMap { $0.agentActivity?.state }
        if reports.contains(where: { $0.state == "blocked" }) || agents.contains(.waiting) { return .blocked }
        if reports.contains(where: { $0.state == "error" }) || agents.contains(.error) { return .reportedError }
        if reports.contains(where: { $0.state == "working" }) {
            // Take the chrome of the same first pane whose report is working, not the first pane's.
            let chrome = current.compactMap(\.snapshot)
                .first { $0.program_status?.active?.state == "working" }?.chrome
            return .working(pixels: chrome?.shownPixels(reduceMotion: reduceMotion), width: chrome?.sprite?.w ?? 0, height: chrome?.sprite?.h ?? 0)
        }
        // A workspace completion report covers only its source. Keep a
        // sibling's work visible. Ordinary tabs retain their report priority.
        let done = reports.contains { $0.state == "done" }
        if done && workspace == nil { return .reportedDone }
        let remaining = done ? current.filter { $0.snapshot?.program_status?.active?.state != "done" } : current
        if let chrome = remaining.lazy.compactMap(\.snapshot).first(where: { !$0.exited && $0.chrome?.isWorking == true })?.chrome {
            guard let sprite = chrome.sprite else { return .working(pixels: nil, width: 0, height: 0) }
            return .working(pixels: chrome.shownPixels(reduceMotion: reduceMotion), width: sprite.w, height: sprite.h)
        }
        if remaining.contains(where: { $0.agentActivity?.state == .working }) { return .working(pixels: nil, width: 0, height: 0) }
        if done { return .reportedDone }
        return finishedTabs.contains(ObjectIdentifier(split)) ? .finished : .none
    }
    /// Showing a tab acknowledges work that finished, and a bell that rang, out of view.
    private func acknowledgeSelectedTab() {
        guard let split = tabs.selectedTabViewItem?.view as? NSSplitView else { return }
        let id = ObjectIdentifier(split)
        let finished = finishedTabs.remove(id) != nil, belled = belledTabs.remove(id) != nil
        if finished || belled { refreshTabs() }
        clearAgentErrors(in: split)
    }
    /// Seeing the pane acknowledges a turn that failed out of view, as it does a finished one.
    private func clearAgentErrors(in split: NSSplitView) {
        for pane in split.terminalPanes where pane.terminal.agentActivity?.state == .error {
            // Acknowledging the tab clears its mark while preserving the report in Overview.
            pane.terminal.setAgentActivity(nil, receipt: pane.terminal.lastAgentReport)
        }
    }
    func windowDidBecomeKey(_ notification: Notification) { acknowledgeSelectedTab(); layoutTitlebar() }
    func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        guard !reorderingTabs, workspaceController != nil,
              let split = tabView.selectedTabViewItem?.view as? WorkspaceSplitView else { return }
        if let current = window?.firstResponder as? TerminalView, current.tabSplit === split {
            tabFocus.setObject(current, forKey: split)
        }
        if let id = rememberedPane(in: split)?.terminal.session.workspacePane?.id {
            _ = split.capture(focused: id, selected: true)
        }
    }
    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard !reorderingTabs else { return }
        // Refreshing the tab strip records the current responder. AppKit
        // can temporarily point at the last pane created during restore.
        let restored = (tabViewItem?.view as? WorkspaceSplitView).flatMap(rememberedPane(in:))
        (tabViewItem?.view as? WorkspaceSplitView)?.restoreShares()
        if window?.isKeyWindow == true, let split = tabViewItem?.view as? NSSplitView {
            finishedTabs.remove(ObjectIdentifier(split)); belledTabs.remove(ObjectIdentifier(split))
            clearAgentErrors(in: split)
        }
        refreshTabs()
        if let pane = restored ?? (tabViewItem?.view as? NSSplitView).flatMap(rememberedPane(in:)) {
            window?.makeFirstResponder(pane.terminal)
        }
        // Settle the new tab's dimming at once, so its panes do not fade in after the switch.
        refreshPaneFocus(animated: false)
    }
    func perform(_ command: NativeCommand, target: TerminalView? = nil) {
        let terminal = target ?? commandTarget
        do {
            switch command {
            case .newWindow: app?.newWindow(nil)
            case .newTab:
                if workspace != nil { addWorkspacePane(.tab, source: terminal) }
                else { try newTab() }
            case .split:
                if workspace != nil { addWorkspacePane(.split, source: terminal) }
                else if let split = tabs.selectedTabViewItem?.view as? NSSplitView { try addPane(to: split) }
            case .closePane: if let terminal { close(terminal) }
            case .copy: if self.editingFind { NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) } else { terminal?.copy(nil) }
            case .paste: if self.editingFind { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) } else { terminal?.paste(nil) }
            case .find: showFind(target)
            case .findNext: showFind(target); runSearch("next")
            case .findPrevious: showFind(target); runSearch("previous")
            case .findAll: app?.showGlobalFind(anchor: self)
            case .fontIncrease: terminal?.changeFont(1)
            case .fontDecrease: terminal?.changeFont(-1)
            case .fontReset: terminal?.changeFont(nil)
            case .agentOverview: app?.showAgentOverview(nil)
            case .nextTab: selectAdjacentTab(1)
            case .previousTab: selectAdjacentTab(-1)
            case .moveTabLeft, .moveTabRight:
                if let item = tabs.selectedTabViewItem { moveTab(item, using: command) }
            case .nextPane: focusAdjacentPane(1, from: terminal)
            case .previousPane: focusAdjacentPane(-1, from: terminal)
            case .restartTerminal: if let terminal { restart(terminal) }
            case .reclaimControl: terminal?.reclaimAgentControl(nil)
            case .resumeAgent: if let terminal { app?.resumeAgent(in: terminal) }
            case .toggleFullScreen: window?.toggleFullScreen(nil)
            case .remoteControl: if let terminal { app?.remoteControl.start(for: terminal, anchor: window) }
            case .addToPhoneShare: if let terminal { app?.remoteControl.add(terminal, anchor: window) }
            case .shareToAnotherPhone: if let terminal { app?.remoteControl.startAnother(for: terminal, anchor: window) }
            case .settings, .soundSettings, .quickTerminal, .saveLayout, .agentIntegrations, .agentTimeline, .checkUpdates:
                app?.performAppCommand(command, anchor: self)
            }
        } catch { NSAlert(error: error).runModal() }
    }
    func showPalette() {
        guard let window, window.attachedSheet == nil else { return }
        if palette?.isPresented == true { palette?.dismiss(restoreFocus: true); return }
        let target = commandTarget, selected = tabs.selectedTabViewItem
        palette = PaletteController(available: { [weak self, weak selected, weak target] command in
            if command == .addToPhoneShare {
                guard let self, let target else { return false }
                return self.app?.remoteControl.canAdd(target) == true
            }
            if command == .shareToAnotherPhone {
                guard let self, let target else { return false }
                return self.app?.remoteControl.canStartAnother(target) == true
            }
            guard command.tabMove != nil else { return true }
            guard let self, let selected, self.tabs.selectedTabViewItem === selected else { return false }
            return self.canMoveSelectedTab(command)
        }) { [weak self, weak target] command in self?.perform(command, target: target) }
        palette?.present(over: window)
    }
    var paletteController: PaletteController? { palette }
    private func close(_ terminal: TerminalView) {
        guard panes.contains(where: { $0.terminal === terminal }) else { return }
        if workspace != nil { closeWorkspacePanes([terminal]); return }
        if terminal.snapshot?.exited == true { remove(terminal); return }
        guard let window else { return }
        closeConfirmation.present(in: window, title: "Close this terminal?", message: "Running processes will be stopped.") { [weak self, weak terminal] approved in
            if approved, let terminal { self?.remove(terminal) }
        }
    }
    func closeTab(_ item: NSTabViewItem) { closeTabs([item], title: "Close Tab?") }
    /// Closes every pane in the given tabs, after one confirmation if any of them is still running (as Ghostty does).
    func closeTabs(_ items: [NSTabViewItem], title: String) {
        let terminals = items.flatMap { ($0.view as? NSSplitView)?.terminalPanes.map(\.terminal) ?? [] }
        if workspace != nil { closeWorkspacePanes(terminals); return }
        if terminals.allSatisfy({ $0.snapshot?.exited == true }) { terminals.forEach(remove); return }
        guard let window else { return }
        let message = items.count == 1 ? "The terminal still has a running process. If you close the tab the process will be stopped." : "A terminal still has a running process. If you close these tabs the processes will be stopped."
        closeConfirmation.present(in: window, title: title, message: message) { [weak self] approved in
            if approved { terminals.forEach { self?.remove($0) } }
        }
    }
    /// The tab's right-click menu, with Ghostty's (and Safari's) close actions.
    func tabMenu(for item: NSTabViewItem) -> NSMenu {
        let menu = NSMenu(), index = tabs.indexOfTabViewItem(item), all = tabs.tabViewItems
        func add(_ title: String, _ items: [NSTabViewItem]) {
            let entry = TabMenuItem(title: title, action: #selector(closeTabsFromMenu(_:)), keyEquivalent: ""); entry.target = self
            entry.tabs = items; entry.isEnabled = !items.isEmpty; entry.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
            menu.addItem(entry)
        }
        menu.autoenablesItems = false
        for command in [NativeCommand.moveTabLeft, .moveTabRight] {
            let entry = TabMenuItem(title: command.title, action: #selector(reorderTabFromMenu(_:)), keyEquivalent: "")
            entry.tabs = [item]; entry.target = self; entry.representedObject = command.rawValue
            entry.isEnabled = destination(for: item, command: command) != nil
            menu.addItem(entry)
        }
        let detach = TabMenuItem(title: "Move Tab to New Window", action: #selector(moveTabToNewWindowFromMenu(_:)), keyEquivalent: ""); detach.target = self
        detach.tabs = [item]; detach.isEnabled = canTransferTab(item)
        menu.addItem(detach); menu.addItem(.separator())
        add("Close Tab", [item])
        add("Close Other Tabs", all.filter { $0 !== item })
        add("Close Tabs to the Right", index == NSNotFound ? [] : Array(all.dropFirst(index + 1)))
        return menu
    }
    @objc private func reorderTabFromMenu(_ sender: TabMenuItem) {
        guard let item = sender.tabs.first, let id = sender.representedObject as? String,
              let command = NativeCommand(rawValue: id) else { return }
        moveTab(item, using: command)
    }
    @objc private func moveTabToNewWindowFromMenu(_ sender: TabMenuItem) {
        guard let item = sender.tabs.first, canTransferTab(item) else { return }
        _ = detachTab(item)
    }
    @objc private func closeTabsFromMenu(_ sender: TabMenuItem) {
        let items = sender.tabs.filter { tabs.indexOfTabViewItem($0) != NSNotFound }
        if !items.isEmpty { closeTabs(items, title: items.count == 1 ? "Close Tab?" : "\(sender.title)?") }
    }
    /// ⌘1 to ⌘8 name the first eight tabs and ⌘9 the last, as in Ghostty, Safari and Terminal.
    private func shortcut(forTab index: Int) -> String {
        index == tabs.numberOfTabViewItems - 1 && index >= 8 ? "⌘9" : index < 8 ? "⌘\(index + 1)" : ""
    }
    private func remove(_ terminal: TerminalView) {
        guard let pane = panes.first(where: { $0.terminal === terminal }), let split = terminal.tabSplit else { return }
        terminal.shutdown()
        if let root = split as? WorkspaceSplitView { root.removePane(pane) }
        else { split.removeArrangedSubview(pane); pane.removeFromSuperview() }
        if split.arrangedSubviews.isEmpty, let item = tabs.tabViewItems.first(where: { $0.view === split }) {
            tabs.removeTabViewItem(item)
            workingTabs.remove(ObjectIdentifier(split)); finishedTabs.remove(ObjectIdentifier(split)); belledTabs.remove(ObjectIdentifier(split))
        } else {
            refreshActivity(of: split)
        }
        refreshTabs()
        if tabs.numberOfTabViewItems == 0 { window?.close() }
        else if let window, window.firstResponder == nil || window.firstResponder === window || window.firstResponder === terminal {
            // A background shell can exit while the user is typing in the Find field.
            let selected = (tabs.selectedTabViewItem?.view as? NSSplitView).flatMap(rememberedPane(in:))
            window.makeFirstResponder(selected?.terminal)
        }
    }
    private var editingFind: Bool { window?.firstResponder is NSTextView && findBar.window != nil && !findBar.isHidden }
    var findQuery: String { get { findBar.query } set { findBar.field.stringValue = newValue } }
    var findStatus: String { findBar.status.stringValue }
    var findBarVisible: Bool { !findBar.isHidden }
    /// The field owns focus while editing; otherwise the focused pane wins. A retained
    /// search owner is valid only in the selected tab, including after its old pane exits.
    private var searchOwner: TerminalView? {
        if workspace != nil { return workspaceFocus }
        let visible = (tabs.selectedTabViewItem?.view as? NSSplitView)?.arrangedSubviews.compactMap { ($0 as? TerminalPane)?.terminal } ?? []
        if let focused = window?.firstResponder as? TerminalView, visible.contains(where: { $0 === focused }) { return focused }
        if let findTarget, visible.contains(where: { $0 === findTarget }) { return findTarget }
        return visible.first
    }
    private func setFindTarget(_ target: TerminalView?) {
        if findTarget !== target { clearFindHighlights(); findBar.status.stringValue = "" }
        findTarget = target
    }
    func showFind(_ target: TerminalView? = nil) {
        let wasHidden = findBar.isHidden
        let explicit = target.flatMap { candidate in panes.contains(where: { $0.terminal === candidate }) ? candidate : nil }
        let owner = explicit ?? searchOwner
        setFindTarget(owner)
        findBar.isHidden = false; findBarHeight.constant = 28; findBarGap.constant = 4
        window?.layoutIfNeeded()
        window?.makeFirstResponder(findBar.field)
        if workspace != nil {
            // A palette can target a different split. Capture that choice
            // once, then follow the tab's normal focus as the user moves.
            if let owner, let split = tabs.selectedTabViewItem?.view as? NSSplitView,
               owner.tabSplit === split { tabFocus.setObject(owner, forKey: split) }
            refreshPaneFocus()
        }
        if wasHidden { findBar.field.currentEditor()?.selectAll(nil) }
    }
    func closeFind() {
        let owner = searchOwner
        findBar.isHidden = true; findBarHeight.constant = 0; findBarGap.constant = 0
        clearFindHighlights()
        findTarget = nil
        if let owner { window?.makeFirstResponder(owner) }
    }
    /// Drops a Find target that is leaving this window. Only the departing panes lose their highlights;
    /// the bar stays open for the remaining tabs unless the departing tab was the one on screen.
    private func releaseFind(of departing: [TerminalView], hideBar: Bool) {
        clearFindHighlights(in: departing)
        findTarget = nil; searchedQuery = nil; findBar.status.stringValue = ""
        if hideBar { findBar.isHidden = true; findBarHeight.constant = 0; findBarGap.constant = 0 }
    }
    /// The bar is one per window, and a search can have highlighted any pane, so clear them all.
    private func clearFindHighlights() {
        searchRequest &+= 1
        searchedQuery = nil
        clearFindHighlights(in: panes.map(\.terminal))
    }
    private func clearFindHighlights(in terminals: [TerminalView]) {
        for terminal in terminals {
            terminal.terminalRequest("find", ["clear": true]) { [weak terminal] _ in terminal?.poll() }
        }
    }
    /// `direction` is `latest`, `next`, or `previous`. An empty field clears the highlight.
    func runSearch(_ direction: String) {
        guard let terminal = searchOwner else { return }
        setFindTarget(terminal)
        let text = findBar.query
        if text.isEmpty {
            clearFindHighlights(); findBar.status.stringValue = ""; return
        }
        let direction = direction == "previous" || text == searchedQuery ? direction : "latest"
        // Workspace searches run in order. A following Find Next can arrive
        // before the first reply, so track the query as soon as it is queued.
        searchedQuery = text
        searchRequest &+= 1
        let request = searchRequest
        terminal.terminalRequest("find", ["text": text, "direction": direction]) { [weak self, weak terminal] result in
            guard let self, let terminal, self.searchRequest == request, self.searchOwner === terminal else { return }
            do {
                let object = try JSONSerialization.jsonObject(with: result.get()) as? [String: Any]
                let found = object?["found"] as? Bool ?? false
                self.findBar.status.stringValue = found ? ((object?["wrapped"] as? Bool == true) ? "Wrapped" : "") : "Not found"
                terminal.poll()
            } catch {
                self.searchedQuery = nil
                self.findBar.status.stringValue = error.localizedDescription
            }
        }
    }
    // MARK: - Persistent workspace layout

    var paneLabelEditor: WorkspacePaneLabelEditor?
    var workspaceEditing: Bool { endingWorkspace || workspaceController?.editing == true }

    /// Read the same bounded queues once for both the per-tab hints and
    /// the window total. Layout order can change while a request waits.
    func refreshWorkspaceSummaries(requests: AgentRequests?) -> Int {
        var waiting = 0
        for (chip, item) in zip(tabChips, tabs.tabViewItems) {
            guard let split = item.view as? WorkspaceSplitView else { continue }
            let entries = split.terminalPanes.compactMap { view -> WorkspaceTabSummary.Pane? in
                let pane = view.terminal
                guard let state = pane.workspaceDisplayState else { return nil }
                let count = requests?.pendingSummary(for: pane.session.id)?.count ?? 0
                return .init(number: pane.session.workspacePane?.id ?? 1, state: state, pending: count)
            }
            chip.workspaceSummary = WorkspaceTabSummary(entries)
            if case let .pending(count) = chip.workspaceSummary?.mark { waiting += count }
        }
        return waiting
    }
    func refreshWorkspaceBar() {
        guard let workspace, let workspaceBar else { return }
        let waiting = refreshWorkspaceSummaries(requests: app?.agentRequests)
        guard let terminal = focusedTerminal, let state = terminal.workspaceDisplayState else { return }
        workspaceBar.update(target: workspace, pane: terminal.session.workspacePane?.id,
                            paneLimit: terminal.session.workspacePane?.attachment.paneLimit ?? 1,
                            count: panes.count, state: state, exit: terminal.snapshot?.exit_code,
                            waiting: waiting, editing: workspaceEditing, note: app?.workspacePaneLabels.label(for: terminal.session),
                            hasScreen: terminal.hasWorkspaceScreen)
    }

    var allowsWorkspaceAction: Bool {
        workspace != nil && !closing && !workspaceEditing && window != nil && window?.attachedSheet == nil
            && NSApp.modalWindow == nil && app?.allowsTabTransfer == true
    }

    func detachWorkspace() {
        guard allowsWorkspaceAction else { return }
        window?.performClose(nil)
    }

    func confirmWorkspaceEnd() {
        guard allowsWorkspaceAction, let window, let workspace, let terminal = focusedTerminal,
              !terminal.session.workspaceDisconnected else { return }
        let sessions = panes.map(\.terminal.session.id)
        let scope = workspace.host == nil ? "local" : "SSH"
        let message = sessions.count == 1
            ? "This stops the shell and its terminal processes and removes its retained output."
            : "This stops all \(sessions.count) shells and their terminal processes and removes their retained output."
        closeConfirmation.present(in: window, title: "End \(scope) workspace \(workspace.title)?",
                                  message: message, action: "End Workspace", destructive: true) { [weak self, weak terminal] confirmed in
            // Another window may have become key while the sheet was open.
            guard confirmed, let self, let terminal, let app = self.app, self.allowsWorkspaceAction,
                  app.windows.contains(where: { $0 === self }), self.panes.map(\.terminal.session.id) == sessions,
                  !terminal.session.workspaceDisconnected else { return }
            self.endingWorkspace = true
            self.refreshWorkspaceBar()
            app.endWorkspace(in: self, session: terminal.session)
        }
    }

    func finishEndingWorkspace() { endingWorkspace = false; refreshWorkspaceBar() }

    func prepareWorkspaceDetach() {
        for pane in panes { pane.terminal.sshReview?.stop() }
        if !endingWorkspace { workspaceController?.detach() }
    }

    func restoreWorkspace(_ opening: WorkspaceOpening) throws {
        guard let layout = opening.layout else { return }
        try layout.validate()
        guard let attachment = opening.sessions.first?.workspacePane?.attachment,
              opening.sessions.compactMap({ $0.workspacePane?.id }) == layout.ids,
              opening.sessions.allSatisfy({ $0.workspacePane?.attachment === attachment }) else {
            throw AkittyError.core("Workspace panes do not match the saved layout.")
        }
        var sessions = opening.sessions.makeIterator()
        for (index, tab) in layout.tabs.enumerated() {
            guard let first = sessions.next() else { throw AkittyError.core("Missing workspace tab.") }
            if index != 0 { try newTab(profile: nil, copyDirectory: false, workspaceSession: first) }
            guard let split = tabs.selectedTabViewItem?.view as? WorkspaceSplitView else {
                throw AkittyError.core("Cannot restore this workspace tab.")
            }
            for range in tab.columnRanges {
                var previous: TerminalPane?
                for slot in range {
                    if slot == 0 { previous = split.terminalPanes.first; continue }
                    guard let session = sessions.next(),
                          let pane = try addPane(to: split, workspaceSession: session, below: previous) else {
                        throw AkittyError.core("Cannot restore this workspace pane.")
                    }
                    previous = pane
                }
            }
        }
        try checkWorkspaceViews(layout)
        applyWorkspaceLayout(layout)
        workspaceController = WorkspaceLayoutController(window: self, attachment: attachment, layout: layout)
    }

    private func checkWorkspaceViews(_ layout: WorkspaceLayout) throws {
        guard tabs.numberOfTabViewItems == layout.tabs.count,
              zip(tabs.tabViewItems, layout.tabs).allSatisfy({ item, tab in
                  (item.view as? WorkspaceSplitView)?.matches(tab) == true
              }) else { throw AkittyError.core("Cannot display the saved workspace layout. Attach again.") }
    }

    private func applyWorkspaceLayout(_ layout: WorkspaceLayout, focusTerminal: Bool = true) {
        var selected: TerminalView?
        for (item, tab) in zip(tabs.tabViewItems, layout.tabs) {
            guard let split = item.view as? WorkspaceSplitView,
                  let focus = split.terminalPanes.first(where: { $0.terminal.session.workspacePane?.id == tab.focused })?.terminal else { continue }
            tabFocus.setObject(focus, forKey: split)
            if tab.focused == layout.selected { selected = focus }
        }
        if let selected, let split = selected.tabSplit,
           let item = tabs.tabViewItems.first(where: { $0.view === split }) {
            tabs.selectTabViewItem(item)
            if focusTerminal { window?.makeFirstResponder(selected) }
        }
        window?.layoutIfNeeded()
        for (item, tab) in zip(tabs.tabViewItems, layout.tabs) { (item.view as? WorkspaceSplitView)?.apply(tab) }
        refreshTabs()
    }

    func workspaceLayout() -> WorkspaceLayout? {
        guard workspace != nil else { return nil }
        var rows: [WorkspaceLayout.Tab] = []
        var selected: UInt32?
        for item in tabs.tabViewItems {
            guard let split = item.view as? WorkspaceSplitView,
                  let focused = rememberedPane(in: split)?.terminal.session.workspacePane?.id,
                  let tab = split.capture(focused: focused, selected: item === tabs.selectedTabViewItem) else { return nil }
            if item === tabs.selectedTabViewItem { selected = focused }
            rows.append(tab)
        }
        return selected.map { WorkspaceLayout(selected: $0, tabs: rows, windowSize: workspaceController?.windowSize) }
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        workspaceController?.changed()
    }

    private var editableWorkspaceLayout: WorkspaceLayout? {
        guard workspaceController != nil, allowsTabReorder, !reorderingTabs,
              !tabChips.contains(where: \.trackingTab),
              let layout = workspaceLayout(), layout.selected == focusedTerminal?.session.workspacePane?.id,
              !panes.contains(where: { $0.terminal.session.workspaceDisconnected }) else { return nil }
        return layout
    }

    var canSplitWorkspaceBelow: Bool {
        guard let attachment = focusedTerminal?.session.workspacePane?.attachment, attachment.supportsStacks,
              let layout = editableWorkspaceLayout else { return false }
        return layout.ids.count < attachment.paneLimit
    }

    func splitWorkspaceBelow() {
        guard canSplitWorkspaceBelow else { return }
        addWorkspacePane(.below, source: focusedTerminal)
    }

    private func workspaceMove(_ move: WorkspacePaneMove) -> WorkspaceLayout? {
        editableWorkspaceLayout?.movingSelectedPane(move)
    }

    func canMoveWorkspacePane(_ move: WorkspacePaneMove) -> Bool { workspaceMove(move) != nil }

    /// This changes only geometry, just like reordering tabs. Keep the same
    /// TerminalPane, its original approval binding and the existing writer.
    @discardableResult func moveWorkspacePane(_ move: WorkspacePaneMove) -> Bool {
        guard let layout = workspaceMove(move), let item = tabs.selectedTabViewItem,
              let source = item.view as? WorkspaceSplitView, let pane = rememberedPane(in: source),
              pane.terminal.session.workspacePane?.id == layout.selected else { return false }
        let index = tabs.indexOfTabViewItem(item)
        let destination: NSTabViewItem, split: NSSplitView
        switch move {
        case .newTab:
            (destination, split) = emptyTab()
        case .left, .right:
            destination = tabs.tabViewItem(at: index + (move == .left ? -1 : 1))
            guard let existing = destination.view as? WorkspaceSplitView else { return false }
            split = existing
        }

        // Do not let AppKit select a temporary neighbour, take the Find
        // field's responder or acknowledge an unrelated tab during the move.
        let keepFind = editingFind
        reorderingTabs = true
        if move == .newTab { tabs.insertTabViewItem(destination, at: index + 1) }
        source.removePane(pane)
        split.addArrangedSubview(pane); bindPane(pane, in: split)
        tabs.selectTabViewItem(destination)
        if source.arrangedSubviews.isEmpty {
            tabs.removeTabViewItem(item)
            let id = ObjectIdentifier(source)
            workingTabs.remove(id); finishedTabs.remove(id); belledTabs.remove(id)
        }
        reorderingTabs = false
        applyWorkspaceLayout(layout, focusTerminal: !keepFind)
        if !source.arrangedSubviews.isEmpty { refreshActivity(of: source) }
        refreshActivity(of: split)
        if window?.isKeyWindow == true { acknowledgeSelectedTab() }
        if let window {
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: "Moved pane \(layout.selected) to tab \(tabs.indexOfTabViewItem(destination) + 1) of \(tabs.numberOfTabViewItems).",
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ])
        }
        return true
    }

    private func addWorkspacePane(_ placement: WorkspacePlacement, source: TerminalView?) {
        guard !closing, !workspaceEditing, let source, !source.session.workspaceDisconnected,
              let item = tabs.tabViewItems.first(where: { $0.view === source.tabSplit }),
              let container = item.view as? NSSplitView else { return }
        guard let controller = workspaceController, let pane = source.session.workspacePane else {
            source.show(AkittyError.core("This helper supports one pane. Use a newer workspace helper for tabs and splits."))
            return
        }
        guard panes.count < pane.attachment.paneLimit else {
            source.show(AkittyError.core(pane.attachment.limitMessage))
            return
        }
        let id = pane.id
        controller.edit({ try $0.add(relativeTo: id, placement: placement, layout: $1) }) { window, addition, before in
            let index = window.tabs.indexOfTabViewItem(item)
            guard index != NSNotFound, let newID = addition.session.workspacePane?.id else {
                throw AkittyError.core("The workspace tab is unavailable. Attach again.")
            }
            // The user may have switched panes, started typing in Find,
            // or adjusted a divider while the helper launched the shell.
            // Mount in place without briefly revealing a background tab.
            let current = window.workspaceLayout() ?? before
            let keepEditor = window.editingFind || window.window?.attachedSheet != nil
            let selectNew = !keepEditor && current.selected == before.selected
            var layout = addition.layout
            if !selectNew || current != before {
                guard let edited = current.addingPane(newID, relativeTo: id, placement: placement, selectNew: selectNew) else {
                    throw AkittyError.core("Cannot apply the latest workspace layout. Attach again.")
                }
                layout = edited
            }
            let destination: NSSplitView
            if placement == .tab {
                let (created, root) = window.emptyTab()
                window.tabs.insertTabViewItem(created, at: index + 1)
                destination = root
            } else { destination = container }
            let anchor = placement == .below ? source.superview as? TerminalPane : nil
            guard placement != .below || anchor != nil,
                  try window.addPane(to: destination, profile: placement == .tab ? .some(nil) : nil,
                                     workspaceSession: addition.session, below: anchor, focus: false) != nil else {
                throw AkittyError.core("Cannot show the new workspace pane. Attach again.")
            }
            try window.checkWorkspaceViews(layout)
            window.applyWorkspaceLayout(layout, focusTerminal: !keepEditor)
        }
    }

    private func closeWorkspacePanes(_ terminals: [TerminalView]) {
        guard let window, let workspace, !closing, !terminals.isEmpty else { return }
        // Closing the last visible tab has always meant detach. Only End
        // Workspace may stop every process in the group.
        if terminals.count == panes.count || terminals.contains(where: { $0.session.workspaceDisconnected }) {
            window.close()
            return
        }
        guard !workspaceEditing, let controller = workspaceController else { return }
        let sessions = terminals.map(\.session)
        let numbers = sessions.compactMap { $0.workspacePane?.id }.map(String.init).joined(separator: ", ")
        let label = terminals.count == 1 ? "Pane" : "Panes"
        closeConfirmation.present(in: window, title: "End \(label) \(numbers) in \(workspace.title)?",
            message: "This stops the selected shells and removes their retained output. Other panes keep running.",
            action: terminals.count == 1 ? "End Pane" : "End Panes", destructive: true) { [weak self, weak controller] confirmed in
            guard confirmed, let self, !self.closing, !self.workspaceEditing, let controller else { return }
            controller.edit({ try $0.end(sessions, layout: $1) }) { window, result, before in
                let current = window.workspaceLayout() ?? before
                let keepEditor = window.editingFind || window.window?.attachedSheet != nil
                let layout = current == before ? result.0 : current.removingPanes(sessions.compactMap { $0.workspacePane?.id }) ?? result.0
                for terminal in terminals {
                    window.app?.forgetEndedPane(terminal.session)
                    window.remove(terminal)
                }
                try window.checkWorkspaceViews(layout)
                window.applyWorkspaceLayout(layout, focusTerminal: !keepEditor)
                if let warning = result.1 { window.active?.show(AkittyError.core(warning)) }
            }
        }
    }

    private func recordWorkspaceSize() {
        guard let workspaceController, let window, !closing, !fullScreenSession,
              !window.styleMask.contains(.fullScreen), !window.isMiniaturized else { return }
        workspaceController.resized(to: window.contentRect(forFrameRect: window.frame).size)
    }

    func windowDidResize(_ notification: Notification) {
        if window?.inLiveResize == false { recordWorkspaceSize() }
    }
    func windowDidEndLiveResize(_ notification: Notification) { recordWorkspaceSize() }
    func windowWillEnterFullScreen(_ notification: Notification) { fullScreenSession = true }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { fullScreenSession = false }
    func windowDidEnterFullScreen(_ notification: Notification) { layoutTitlebar() }
    func windowDidExitFullScreen(_ notification: Notification) { fullScreenSession = false; layoutTitlebar() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let quickDismiss { quickDismiss(); return false }
        if workspace != nil || panes.isEmpty || panes.allSatisfy({ $0.terminal.snapshot?.exited == true }) { return true }
        closeConfirmation.present(in: sender, title: "Close this window?", message: "All terminal processes in this window will be stopped.") { [weak sender] approved in
            if approved { sender?.close() }
        }
        return false
    }
    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: .remoteControlChanged, object: nil)
        workspaceBar?.cancelAttach()
        prepareWorkspaceDetach()
        closing = true; palette?.dismiss(restoreFocus: false); tabChips.forEach { $0.cancelDrag() }; cancelTabDrag()
        if let sheet = paneLabelEditor?.prompt.window { sheet.sheetParent?.endSheet(sheet, returnCode: .abort) }
        closeConfirmation.cancel(); for pane in panes { pane.terminal.shutdown() }; app?.remove(self)
        // A locked display can leave one AppKit animation worker waiting per
        // close. Suppress only the hidden window's transition after ending sheets.
        if let host = notification.object as? NSWindow, !host.occlusionState.contains(.visible) {
            host.animationBehavior = .none
        }
    }
}

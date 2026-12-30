import AppKit

/// Menu bar item for the app's Remote Control shares. It exists only while a share is active and
/// reads the controller's state on every change, so stopping or a pane shutdown removes it.
@MainActor final class RemoteControlStatusItem: NSObject, NSMenuDelegate {
    /// The status bar item's button and removal, injectable so tests need no window server.
    struct Handle {
        let button: NSButton
        let setMenu: (NSMenu?) -> Void
        let remove: () -> Void
    }

    let menu = NSMenu()
    private weak var controller: RemoteControlController?
    private let makeItem: @MainActor () -> Handle?
    private let now: () -> Date
    private var item: Handle?
    var isInstalled: Bool { item != nil }
    var button: NSButton? { item?.button }

    init(controller: RemoteControlController,
         makeItem: @escaping @MainActor () -> Handle? = RemoteControlStatusItem.makeSystemItem,
         now: @escaping () -> Date = Date.init) {
        self.controller = controller
        self.makeItem = makeItem
        self.now = now
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        NotificationCenter.default.addObserver(self, selector: #selector(remoteControlChanged(_:)),
                                               name: .remoteControlChanged, object: controller)
        sync()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        item?.remove()
    }

    private static func makeSystemItem() -> Handle? {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = statusItem.button else {
            NSStatusBar.system.removeStatusItem(statusItem)
            return nil
        }
        return Handle(button: button, setMenu: { statusItem.menu = $0 },
                      remove: { NSStatusBar.system.removeStatusItem(statusItem) })
    }

    /// Template images let the menu bar tint the icon for light, dark and highlighted states.
    static func statusImage() -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        let image = ["iphone.radiowaves.left.and.right", "iphone"].lazy
            .compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            .first?
            .withSymbolConfiguration(configuration)
        image?.isTemplate = true
        return image
    }

    nonisolated static func phaseName(_ state: RemoteShareSession.State) -> String {
        switch state {
        case .startingTunnel: return "Starting"
        case .publishingAddress: return "Waiting for Cloudflare"
        case .waitingForScan: return "Waiting for scan"
        case .awaitingApproval: return "Awaiting approval"
        case .live: return "Connected"
        case .reconnecting: return "Reconnecting"
        case .ended, .failed: return "Stopped"
        }
    }

    nonisolated static func buttonLabel(for state: RemoteShareSession.State) -> String {
        "AkiTTY Remote Control: \(phaseName(state))"
    }

    nonisolated static func buttonLabel(activeCount: Int, states: [RemoteShareSession.State]) -> String {
        if activeCount == 1, let state = states.first { return buttonLabel(for: state) }
        let waiting = states.contains {
            if case .awaitingApproval = $0 { return true }
            return false
        }
        return "AkiTTY Remote Control: \(activeCount) phones" + (waiting ? ", awaiting approval" : "")
    }

    /// The menu phase line. Reconnecting counts down and publishing counts up from the state's
    /// date each time the menu opens; neither ever shows a negative time.
    nonisolated static func phaseText(_ state: RemoteShareSession.State, problem: RemoteWaitProblem? = nil,
                                     hostname: String? = nil, now: Date) -> String {
        switch state {
        case .reconnecting(let deadline):
            let remaining = max(0, deadline.timeIntervalSince(now))
            let seconds = Int(ceil(remaining))
            if seconds >= 3600 { return "Reconnecting, up to \(seconds / 3600) hr \(seconds % 3600 / 60) min left" }
            return "Reconnecting, up to \(seconds / 60):\(String(format: "%02d", seconds % 60)) left"
        case .publishingAddress(let since):
            return RemoteControlPanel.publishingText(since: since, now: now, hostname: hostname, problem: problem)
        default:
            return phaseName(state)
        }
    }

    @objc private func remoteControlChanged(_ notification: Notification) {
        guard let sender = notification.object as? RemoteControlController, sender === controller else { return }
        sync()
    }

    private func sync() {
        guard let controller, controller.isActive else {
            removeItem()
            return
        }
        if item == nil {
            guard let handle = makeItem() else { return }
            if let image = Self.statusImage() {
                handle.button.image = image
                handle.button.imagePosition = .imageOnly
            } else {
                handle.button.title = "RC"
            }
            handle.setMenu(menu)
            item = handle
        }
        guard let button = item?.button else { return }
        let active = controller.activeShares
        let label = Self.buttonLabel(activeCount: active.count, states: active.compactMap(\.state))
        if button.accessibilityLabel() != label { button.setAccessibilityLabel(label) }
        if button.toolTip != label { button.toolTip = label }
    }

    private func removeItem() {
        guard let item else { return }
        self.item = nil
        item.remove()
    }

    func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu(menu) }
    func menuWillOpen(_ menu: NSMenu) { rebuildMenu(menu) }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let active = controller?.activeShares ?? []
        if active.count > 1 {
            rebuildMultiShareMenu(menu, active: active)
            return
        }
        let share = active.first
        let phaseTitle = share?.state.map {
            Self.phaseText($0, problem: share?.waitProblem, hostname: share?.namedHostname, now: now())
        } ?? "Remote Control"
        let phase = NSMenuItem(title: phaseTitle, action: nil, keyEquivalent: "")
        phase.isEnabled = false
        menu.addItem(phase)
        let count = controller?.sharedPaneCount ?? 0
        let panes = NSMenuItem(title: count == 1 ? "1 shared pane" : "\(count) shared panes", action: nil, keyEquivalent: "")
        panes.isEnabled = false
        menu.addItem(panes)
        if let share = active.first { addBackgroundAction(share, to: menu) }
        menu.addItem(.separator())
        let show = NSMenuItem(title: "Show Remote Control…", action: #selector(showRemoteControl), keyEquivalent: "")
        show.target = self
        show.isEnabled = true
        menu.addItem(show)
        let stop = NSMenuItem(title: "Stop Sharing", action: #selector(stopSharing), keyEquivalent: "")
        stop.target = self
        stop.isEnabled = true
        menu.addItem(stop)
    }

    private func rebuildMultiShareMenu(_ menu: NSMenu, active: [RemoteShare]) {
        for share in active {
            let stateTitle = share.state.map {
                Self.phaseText($0, problem: share.waitProblem, hostname: share.namedHostname, now: now())
            } ?? "Remote Control"
            let row = NSMenuItem(title: "Phone \(share.number): \(stateTitle)", action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: row.title)
            let count = share.paneCount
            let panes = NSMenuItem(title: count == 1 ? "1 shared pane" : "\(count) shared panes", action: nil, keyEquivalent: "")
            panes.isEnabled = false
            submenu.addItem(panes)
            addBackgroundAction(share, to: submenu)
            let show = NSMenuItem(title: "Show Remote Control…", action: #selector(showShare(_:)), keyEquivalent: "")
            show.target = self
            show.representedObject = WeakRemoteShare(share)
            show.isEnabled = true
            submenu.addItem(show)
            let stop = NSMenuItem(title: "Stop Sharing", action: #selector(stopShare(_:)), keyEquivalent: "")
            stop.target = self
            stop.representedObject = WeakRemoteShare(share)
            stop.isEnabled = true
            submenu.addItem(stop)
            row.submenu = submenu
            row.isEnabled = true
            menu.addItem(row)
        }
        menu.addItem(.separator())
        let stopAll = NSMenuItem(title: "Stop All Sharing", action: #selector(stopAllSharing), keyEquivalent: "")
        stopAll.target = self
        stopAll.isEnabled = true
        menu.addItem(stopAll)
    }

    private func addBackgroundAction(_ share: RemoteShare, to menu: NSMenu) {
        guard let target = share.backgroundTarget else { return }
        let label = menu.addItem(withTitle: "Background workspace · " + target.title, action: nil, keyEquivalent: "")
        label.isEnabled = false
        let open = menu.addItem(withTitle: "Open on Mac", action: #selector(openOnMac(_:)), keyEquivalent: "")
        open.target = self
        open.representedObject = WeakRemoteShare(share)
        open.isEnabled = true
    }

    @objc private func openOnMac(_ sender: NSMenuItem) {
        NSApp.activate(ignoringOtherApps: true)
        liveShare(sender)?.requestOpenOnMac()
    }

    private func liveShare(_ sender: NSMenuItem) -> RemoteShare? {
        guard let reference = sender.representedObject as? WeakRemoteShare,
              let share = reference.share,
              let controller,
              controller.shares.contains(where: { $0 === share }) else { return nil }
        return share
    }

    @objc private func showRemoteControl() {
        NSApp.activate(ignoringOtherApps: true)
        controller?.activeShares.first?.show(anchor: nil)
    }

    @objc private func stopSharing() {
        controller?.stopActive()
    }

    @objc private func showShare(_ sender: NSMenuItem) {
        guard let share = liveShare(sender) else { return }
        NSApp.activate(ignoringOtherApps: true)
        share.show(anchor: nil)
    }

    @objc private func stopShare(_ sender: NSMenuItem) {
        guard let share = liveShare(sender) else { return }
        controller?.stop(share)
    }

    @objc private func stopAllSharing() {
        controller?.stop()
    }
}

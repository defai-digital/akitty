import AppKit

/// Menu bar item for the app's single Remote Control share. It exists only while the share does and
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

    /// The menu phase line. Reconnecting counts down from the state's deadline each time the menu
    /// opens and never shows a negative time.
    nonisolated static func phaseText(_ state: RemoteShareSession.State, now: Date) -> String {
        guard case .reconnecting(let deadline) = state else { return phaseName(state) }
        let remaining = max(0, deadline.timeIntervalSince(now))
        let seconds = Int(ceil(remaining))
        return "Reconnecting, up to \(seconds / 60):\(String(format: "%02d", seconds % 60)) left"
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
        guard let state = controller.activeState, let button = item?.button else { return }
        let label = Self.buttonLabel(for: state)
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
        let phaseTitle = controller?.activeState.map { Self.phaseText($0, now: now()) } ?? "Remote Control"
        let phase = NSMenuItem(title: phaseTitle, action: nil, keyEquivalent: "")
        phase.isEnabled = false
        menu.addItem(phase)
        let count = controller?.sharedPaneCount ?? 0
        let panes = NSMenuItem(title: count == 1 ? "1 shared pane" : "\(count) shared panes", action: nil, keyEquivalent: "")
        panes.isEnabled = false
        menu.addItem(panes)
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

    @objc private func showRemoteControl() {
        NSApp.activate(ignoringOtherApps: true)
        controller?.show(anchor: nil)
    }

    @objc private func stopSharing() {
        controller?.stop()
    }
}

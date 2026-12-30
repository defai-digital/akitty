import AppKit
import CoreImage

/// One candidate pane row in the Remote Control panel's "Shared panes" list.
struct RemotePaneItem {
    let identifier: ObjectIdentifier
    let title: String
    let shared: Bool
    let enabled: Bool
}

/// Floating panel for one Remote Control share. It only renders state and forwards button
/// actions; the controller owns the session. Closing the panel during a share only hides it.
@MainActor final class RemoteControlPanel: NSPanel, NSWindowDelegate {
    var onOpenOnMac: (() -> Void)?
    var backgroundTitle: String? {
        didSet {
            backgroundLabel.stringValue = backgroundTitle.map { "Background workspace\n" + $0 } ?? ""
            backgroundLabel.toolTip = backgroundTitle
        }
    }
    private let backgroundLabel = NSTextField(wrappingLabelWithString: "")
    private let openOnMac = NSButton(title: "Open on Mac", target: nil, action: nil)
    var onAllow: (() -> Void)?
    var onDeny: (() -> Void)?
    var onStop: (() -> Void)?
    var onRetry: (() -> Void)?
    var onUseTemporaryAddress: (() -> Void)?
    var onSetUpOwnAddress: (() -> Void)?
    var onUseOwnAddress: (() -> Void)?
    /// The saved host name, and whether another share is already using it. Read while waiting.
    var ownAddress: () -> (host: String?, blocked: Bool) = { (nil, false) }
    var onDownload: (() -> Void)?
    var onClose: (() -> Void)?
    var onTogglePane: ((ObjectIdentifier, Bool) -> Void)?
    var onRefreshPanes: (() -> Void)?
    var onKeepConnected: ((Bool) -> Void)?

    private let spinner = NSProgressIndicator()
    private let startingLabel = NSTextField(labelWithString: "Starting a Cloudflare tunnel…")
    private let publishingLabel = NSTextField(labelWithString: "")
    private let publishingDetailLabel = NSTextField(labelWithString: RemoteControlPanel.publishingDetail)
    private let ownAddressHint = NSTextField(labelWithString: "Have a domain on Cloudflare? Your own address skips this wait.")
    private let setUpOwnAddressButton = NSButton(title: "Set Up Your Own Address…", target: nil, action: nil)
    private let useOwnAddressButton = NSButton(title: "Use Your Address Now", target: nil, action: nil)
    private let qrImageView = NSImageView()
    private let scanLabel = NSTextField(labelWithString: "Scan with your phone. Works once, for 5 minutes.")
    private let copyLinkButton = NSButton(title: "Copy Link", target: nil, action: nil)
    private let codeLabel = NSTextField(labelWithString: "")
    private let approvalLabel = NSTextField(labelWithString: "Allow only if your phone shows this code. It can then see the checked panes and their last 200 lines, and type into them.")
    private let allowButton = NSButton(title: "Allow", target: nil, action: nil)
    private let denyButton = NSButton(title: "Deny", target: nil, action: nil)
    private let liveLabel = NSTextField(labelWithString: "Phone connected. It can see the checked panes and type into them.")
    private let reconnectingLabel = NSTextField(labelWithString: "Phone disconnected or asleep. It reconnects when the page is open again.")
    private let failureLabel = NSTextField(labelWithString: "")
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    private let useTemporaryButton = NSButton(title: "Use Temporary Address", target: nil, action: nil)
    private let installLabel = NSTextField(labelWithString: "Remote Control needs cloudflared, Cloudflare's tunnel program. Download it here, or install it with Homebrew and click Retry.")
    private let installField = NSTextField(labelWithString: "brew install cloudflared")
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let downloadExplanation = NSTextField(labelWithString: "About \(max(1, CloudflaredRelease.pinned.size / 1_000_000)) MB from Cloudflare's GitHub release, checked before use.")
    private let downloadButton = NSButton(title: "Download cloudflared", target: nil, action: nil)
    private let downloadProgress = NSProgressIndicator()
    private let downloadingLabel = NSTextField(labelWithString: "Downloading cloudflared…")
    private let downloadErrorLabel = NSTextField(labelWithString: "")
    private let retryDownloadButton = NSButton(title: "Retry download", target: nil, action: nil)
    private let stopButton = NSButton(title: "Stop Sharing", target: nil, action: nil)
    private let closeButton = NSButton(title: "Close", target: nil, action: nil)
    private let sharedPanesLabel = NSTextField(labelWithString: "Shared panes")
    private let keepButton = NSButton(checkboxWithTitle: "Keep sharing for up to 72 hours", target: nil, action: nil)
    private let keepDetail = NSTextField(labelWithString: "The phone can watch but not type while this Mac is locked. When off, sharing ends after 2 hours or when the Mac locks.")
    private let keepGroup = NSStackView()
    private let panesStack = NSStackView()
    private let panesGroup = NSStackView()

    private let startingGroup = NSStackView()
    private let publishingGroup = NSStackView()
    private var ownAddressGroup = NSStackView()
    private let publishingHeader = NSStackView()
    private let qrGroup = NSStackView()
    private let approvalGroup = NSStackView()
    private let liveGroup = NSStackView()
    private let reconnectingGroup = NSStackView()
    private let failureGroup = NSStackView()
    private let installGroup = NSStackView()
    private let downloadProgressRow = NSStackView()
    private var paneItems: [RemotePaneItem] = []
    private var panesVisible = true
    private var closingFromUser = false
    private var isNotInstalled = false
    private var isFailedState = false
    private var publishSince: Date?
    private var publishTimer: Timer?
    private var waitProblem: RemoteWaitProblem?
    private var failedUnpublished = false
    private var ownAddressVisible = false
    private var pairingLink: URL?

    nonisolated static let publishingDetail = "This can take several minutes. You can close this panel; it returns when the QR code is ready."
    nonisolated static let ownAddressBusyDetail = "Your own address is in use by another phone, so this one gets a temporary address. " + publishingDetail

    /// Tests observe the elapsed label and its timer without a window server.
    var publishElapsedText: String { publishingLabel.stringValue }
    var publishTimerActive: Bool { publishTimer?.isValid == true }
    var showsOwnAddressHint: Bool { !ownAddressHint.isHidden }
    var showsSetUpOwnAddress: Bool { !setUpOwnAddressButton.isHidden }
    var showsUseOwnAddress: Bool { !useOwnAddressButton.isHidden }

    /// The probe's last problem, or the session's not-connected report. The label updates in place.
    func apply(waitProblem: RemoteWaitProblem?) {
        guard self.waitProblem != waitProblem else { return }
        self.waitProblem = waitProblem
        refreshPublishingLabel(now: Date())
        updateOwnAddressOffer(now: Date())
        fit()
    }

    /// The named tunnel's host name for the waiting and failed states, or nil for a temporary share.
    var namedHostname: String? {
        didSet {
            guard namedHostname != oldValue else { return }
            if let since = publishSince {
                publishingLabel.stringValue = Self.publishingText(since: since, now: Date(), hostname: namedHostname, problem: waitProblem)
                publishingDetailLabel.isHidden = namedHostname != nil
            }
            if isFailedState {
                useTemporaryButton.isHidden = !(namedHostname != nil && !isNotInstalled)
                fit()
            }
        }
    }

    /// The share's phone number when several share objects exist, or nil for one share.
    /// Setting it adds the number to the title and the approval buttons.
    var phoneNumber: Int? {
        didSet { applyPhoneNumber() }
    }

    private let pairingPasteboard: NSPasteboard

    init(pairingPasteboard: NSPasteboard = .general) {
        self.pairingPasteboard = pairingPasteboard
        super.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 460),
                   styleMask: [.titled, .utilityWindow, .closable], backing: .buffered, defer: false)
        title = "Remote Control"
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = false
        level = .floating
        delegate = self
        buildContent()
        render(.startingTunnel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func render(_ state: RemoteShareSession.State, download: CloudflaredManager.DownloadState = .idle) {
        publishSince = nil
        publishTimer?.invalidate()
        publishTimer = nil
        waitProblem = nil
        failedUnpublished = false
        pairingLink = nil
        hideOwnAddressOffer()
        for group in [startingGroup, publishingGroup, qrGroup, approvalGroup, liveGroup, reconnectingGroup,
                      failureGroup, installGroup, panesGroup, keepGroup] {
            group.isHidden = true
        }
        retryButton.isHidden = true
        useTemporaryButton.isHidden = true
        failureLabel.isHidden = true
        stopButton.isHidden = false
        closeButton.isHidden = true
        spinner.stopAnimation(nil)
        isNotInstalled = false
        isFailedState = false
        panesVisible = true
        switch state {
        case .startingTunnel:
            startingGroup.isHidden = false
            placeSpinner(in: startingGroup)
            spinner.startAnimation(nil)
        case .publishingAddress(let since):
            publishingGroup.isHidden = false
            placeSpinner(in: publishingHeader)
            publishSince = since
            publishingDetailLabel.stringValue = ownAddress().blocked ? Self.ownAddressBusyDetail : Self.publishingDetail
            publishingLabel.stringValue = Self.publishingText(since: since, now: Date(), hostname: namedHostname, problem: waitProblem)
            publishingDetailLabel.isHidden = namedHostname != nil || (waitProblem != nil && waitProblem != .unpublished)
            spinner.startAnimation(nil)
        case .waitingForScan(let url):
            qrGroup.isHidden = false
            keepGroup.isHidden = false
            qrImageView.image = Self.qrImage(for: url)
            pairingLink = url
        case .awaitingApproval(let code):
            approvalGroup.isHidden = false
            keepGroup.isHidden = false
            codeLabel.stringValue = code
        case .live:
            liveGroup.isHidden = false
            keepGroup.isHidden = false
        case .reconnecting:
            reconnectingGroup.isHidden = false
            keepGroup.isHidden = false
        case .failed(let message):
            panesVisible = false
            isFailedState = true
            if message == RemoteTunnelError.notInstalledMessage {
                installGroup.isHidden = false
                isNotInstalled = true
            } else {
                failureGroup.isHidden = false
                failureLabel.isHidden = false
                failureLabel.stringValue = message
            }
            retryButton.isHidden = false
            failedUnpublished = namedHostname == nil && message == RemoteRoute.temporary.unreachableMessage
            if namedHostname != nil, message != RemoteTunnelError.notInstalledMessage {
                useTemporaryButton.isHidden = false
            }
        case .ended(let reason):
            panesVisible = false
            failureGroup.isHidden = false
            failureLabel.isHidden = false
            failureLabel.stringValue = Self.endedMessage(reason)
            stopButton.isHidden = true
            closeButton.isHidden = false
        }
        applyDownloadState(download)
        backgroundLabel.isHidden = backgroundTitle == nil || !panesVisible
        openOnMac.isHidden = backgroundLabel.isHidden
        if backgroundTitle != nil && isFailedState {
            stopButton.isHidden = true
            closeButton.isHidden = false
            retryButton.isHidden = true
            useTemporaryButton.isHidden = true
            if !isNotInstalled { failureLabel.stringValue += " The workspace was released. Choose Share Detached Workspace to Remote Control… to try again." }
        }
        applyPanesVisibility()
        updateOwnAddressOffer(now: Date())
        fit()
        syncPublishTimer()
    }

    /// Waiting copy. Elapsed time stays on every sentence. A named host keeps its own sentence
    /// unless cloudflared is not connected or DNS could not be reached.
    nonisolated static func publishingText(since: Date, now: Date, hostname: String? = nil,
                                           problem: RemoteWaitProblem? = nil) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(since)))
        let clock = String(format: "%d:%02d", seconds / 60, seconds % 60)
        if let detail = problem?.detail {
            return "\(detail) \(clock)"
        }
        if let hostname {
            return "Waiting for \(hostname) to answer… \(clock)"
        }
        return "Waiting for Cloudflare to publish the address… \(clock)"
    }

    /// How long a temporary share waits before offering the user's own address.
    static let ownAddressHintDelay: TimeInterval = 30

    /// The timer only exists while this state is shown on a visible panel.
    private func syncPublishTimer() {
        guard publishSince != nil, isVisible else {
            publishTimer?.invalidate()
            publishTimer = nil
            return
        }
        refreshPublishingLabel(now: Date())
        guard publishTimer?.isValid != true else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshPublishingLabel(now: Date())
                let wasShowing = self.ownAddressVisible
                self.updateOwnAddressOffer(now: Date())
                if self.ownAddressVisible != wasShowing { self.fit() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        publishTimer = timer
    }

    private func refreshPublishingLabel(now: Date) {
        guard let since = publishSince else { return }
        publishingLabel.stringValue = Self.publishingText(since: since, now: now, hostname: namedHostname, problem: waitProblem)
        publishingDetailLabel.isHidden = namedHostname != nil || (waitProblem != nil && waitProblem != .unpublished)
    }

    /// Shown for a temporary share that is still unpublished after 30 seconds, and again if that
    /// wait fails the same way. It does not order the panel front or take keyboard focus.
    private func updateOwnAddressOffer(now: Date) {
        let waitingQuietly = publishSince.map { since in
            namedHostname == nil && backgroundTitle == nil
                && now.timeIntervalSince(since) >= Self.ownAddressHintDelay
                && (waitProblem == nil || waitProblem == .unpublished)
        } ?? false
        let failedQuietly = failedUnpublished && namedHostname == nil && backgroundTitle == nil
        guard waitingQuietly || failedQuietly else {
            hideOwnAddressOffer()
            return
        }
        let offer = ownAddress()
        if offer.blocked {
            hideOwnAddressOffer()
            return
        }
        ownAddressVisible = true
        ownAddressGroup.isHidden = false
        if let host = offer.host {
            ownAddressHint.isHidden = true
            setUpOwnAddressButton.isHidden = true
            useOwnAddressButton.isHidden = false
            useOwnAddressButton.title = "Use \(host) Now"
            useOwnAddressButton.setAccessibilityLabel("Use \(host) Now")
        } else {
            ownAddressHint.isHidden = false
            setUpOwnAddressButton.isHidden = false
            useOwnAddressButton.isHidden = true
            setUpOwnAddressButton.setAccessibilityLabel("Set Up Your Own Address…")
        }
    }

    private func hideOwnAddressOffer() {
        ownAddressVisible = false
        ownAddressGroup.isHidden = true
        ownAddressHint.isHidden = true
        setUpOwnAddressButton.isHidden = true
        useOwnAddressButton.isHidden = true
    }

    /// The spinner is shared by the two waiting states; a view can only live in one stack at a time.
    private func placeSpinner(in group: NSStackView) {
        guard spinner.superview !== group else { return }
        if let current = spinner.superview as? NSStackView {
            current.removeArrangedSubview(spinner)
        }
        spinner.removeFromSuperview()
        group.insertArrangedSubview(spinner, at: 0)
    }

    /// Rebuilds the "Shared panes" checkbox list.
    func renderPanes(_ items: [RemotePaneItem]) {
        paneItems = items
        for view in panesStack.arrangedSubviews {
            panesStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, item) in items.enumerated() {
            if backgroundTitle != nil {
                // A background share has a fixed selection. Keep it legible and
                // avoid offering controls the owner cannot change in this panel.
                let label = NSTextField(labelWithString: "✓  " + item.title)
                label.lineBreakMode = .byTruncatingTail
                label.toolTip = item.title
                label.setAccessibilityLabel("Shared " + item.title)
                label.translatesAutoresizingMaskIntoConstraints = false
                panesStack.addArrangedSubview(label)
                continue
            }
            let button = NSButton(checkboxWithTitle: item.title, target: self, action: #selector(paneToggled(_:)))
            button.tag = index
            button.toolTip = item.title
            button.state = item.shared ? .on : .off
            button.isEnabled = item.enabled
            button.translatesAutoresizingMaskIntoConstraints = false
            button.cell?.lineBreakMode = .byTruncatingTail
            panesStack.addArrangedSubview(button)
        }
        applyPanesVisibility()
        fit()
    }

    /// Updates the install section while the not-installed state stays on screen.
    func renderDownload(_ state: CloudflaredManager.DownloadState) {
        guard isNotInstalled else { return }
        applyDownloadState(state)
        if backgroundTitle != nil { retryButton.isHidden = true }
        fit()
    }

    /// How often the panel asked for the keyboard. A background test process cannot observe real key status.
    private(set) var keyboardRequests = 0
    override func makeKeyAndOrderFront(_ sender: Any?) {
        keyboardRequests += 1
        super.makeKeyAndOrderFront(sender)
        syncPublishTimer()
    }

    override func orderFront(_ sender: Any?) {
        super.orderFront(sender)
        syncPublishTimer()
    }

    override func orderFrontRegardless() {
        super.orderFrontRegardless()
        syncPublishTimer()
    }

    override func orderOut(_ sender: Any?) {
        publishTimer?.invalidate()
        publishTimer = nil
        super.orderOut(sender)
    }

    override func close() {
        publishTimer?.invalidate()
        publishTimer = nil
        super.close()
    }

    deinit {
        publishTimer?.invalidate()
    }

    override func becomeKey() {
        super.becomeKey()
        onRefreshPanes?()
    }

    private func applyPanesVisibility() {
        panesGroup.isHidden = !(panesVisible && !paneItems.isEmpty)
    }

    private func applyPhoneNumber() {
        if let phoneNumber {
            title = "Remote Control — Phone \(phoneNumber)"
            allowButton.title = "Allow Phone \(phoneNumber)"
            denyButton.title = "Deny Phone \(phoneNumber)"
            qrImageView.setAccessibilityLabel("QR code for Remote Control, Phone \(phoneNumber)")
        } else {
            title = "Remote Control"
            allowButton.title = "Allow"
            denyButton.title = "Deny"
            qrImageView.setAccessibilityLabel("QR code for Remote Control")
        }
    }

    private func applyDownloadState(_ state: CloudflaredManager.DownloadState) {
        guard isNotInstalled else { return }
        switch state {
        case .idle:
            downloadExplanation.isHidden = false
            downloadButton.isHidden = false
            downloadProgressRow.isHidden = true
            downloadErrorLabel.isHidden = true
            retryDownloadButton.isHidden = true
            retryButton.isHidden = false
            downloadButton.keyEquivalent = "\r"
            retryDownloadButton.keyEquivalent = ""
        case .downloading(let progress):
            downloadExplanation.isHidden = true
            downloadButton.isHidden = true
            downloadProgressRow.isHidden = false
            downloadErrorLabel.isHidden = true
            retryDownloadButton.isHidden = true
            retryButton.isHidden = true
            downloadProgress.doubleValue = min(max(progress, 0), 1)
            downloadButton.keyEquivalent = ""
            retryDownloadButton.keyEquivalent = ""
        case .failed(let message):
            downloadExplanation.isHidden = true
            downloadButton.isHidden = true
            downloadProgressRow.isHidden = true
            downloadErrorLabel.isHidden = false
            downloadErrorLabel.stringValue = message
            retryDownloadButton.isHidden = false
            retryButton.isHidden = false
            downloadButton.keyEquivalent = ""
            retryDownloadButton.keyEquivalent = "\r"
        }
    }

    private static func endedMessage(_ reason: RemoteEndReason) -> String {
        switch reason {
        case .denied: return "You denied the phone. Sharing ended."
        case .expired: return "The pairing or session expired. Sharing ended."
        case .closed: return "The phone disconnected. Sharing ended."
        case .error, .replaced, .stopped: return "Sharing ended."
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !closingFromUser else { return true }
        closingFromUser = true
        // Report after the close finishes so the controller can tear down an ended share without re-entering.
        DispatchQueue.main.async { [weak self] in
            self?.closingFromUser = false
            self?.onClose?()
        }
        return true
    }

    private func buildContent() {
        func configure(_ field: NSTextField, size: CGFloat = 13, weight: NSFont.Weight = .regular) {
            field.font = .systemFont(ofSize: size, weight: weight)
            field.isEditable = false
            field.isSelectable = false
            field.isBezeled = false
            field.drawsBackground = false
            field.lineBreakMode = .byWordWrapping
            field.maximumNumberOfLines = 0
            field.alignment = .center
            field.translatesAutoresizingMaskIntoConstraints = false
        }
        for field in [startingLabel, publishingLabel, publishingDetailLabel, ownAddressHint, scanLabel, approvalLabel, liveLabel,
                      reconnectingLabel, failureLabel, installLabel, downloadExplanation, downloadingLabel,
                      downloadErrorLabel, sharedPanesLabel, keepDetail] {
            configure(field)
        }
        // Monospaced digits keep the elapsed time from shifting the sentence as it counts up.
        publishingLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        configure(backgroundLabel, weight: .semibold)
        backgroundLabel.maximumNumberOfLines = 2
        backgroundLabel.lineBreakMode = .byTruncatingMiddle
        backgroundLabel.isHidden = true
        openOnMac.isHidden = true
        openOnMac.toolTip = "Stop sharing and open the entire workspace on this Mac."
        sharedPanesLabel.alignment = .left
        keepDetail.alignment = .left
        keepDetail.font = .systemFont(ofSize: 11)
        keepDetail.textColor = .secondaryLabelColor
        keepButton.target = self
        keepButton.action = #selector(keepConnectedChanged)
        configure(codeLabel, size: 44, weight: .bold)
        codeLabel.font = .monospacedDigitSystemFont(ofSize: 44, weight: .bold)
        codeLabel.isSelectable = true
        configure(installField)
        installField.isSelectable = true
        installField.isBezeled = true
        installField.drawsBackground = true
        installField.font = .monospacedSystemFont(ofSize: 13, weight: .regular)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        downloadProgress.style = .bar
        downloadProgress.isIndeterminate = false
        downloadProgress.minValue = 0
        downloadProgress.maxValue = 1
        downloadProgress.doubleValue = 0
        downloadProgress.controlSize = .small
        downloadProgress.translatesAutoresizingMaskIntoConstraints = false

        qrImageView.translatesAutoresizingMaskIntoConstraints = false
        qrImageView.imageScaling = .scaleNone
        qrImageView.imageAlignment = .alignCenter
        qrImageView.setAccessibilityLabel("QR code for Remote Control")

        for button in [openOnMac, allowButton, denyButton, stopButton, closeButton, copyButton, retryButton,
                       useTemporaryButton, setUpOwnAddressButton, useOwnAddressButton, downloadButton, retryDownloadButton, copyLinkButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.bezelStyle = .rounded
            button.target = self
        }
        openOnMac.action = #selector(openOnMacClicked)
        allowButton.action = #selector(allowClicked)
        // No key equivalent: letting a phone type here takes a click, never a stray Return.
        denyButton.action = #selector(denyClicked)
        stopButton.action = #selector(stopClicked)
        closeButton.action = #selector(closeClicked)
        copyButton.action = #selector(copyClicked)
        copyLinkButton.action = #selector(copyLinkClicked)
        copyLinkButton.toolTip = "Open the link on the phone or another computer instead of scanning. You still approve it here."
        retryButton.action = #selector(retryClicked)
        useTemporaryButton.action = #selector(useTemporaryClicked)
        setUpOwnAddressButton.action = #selector(setUpOwnAddressClicked)
        useOwnAddressButton.action = #selector(useOwnAddressClicked)
        setUpOwnAddressButton.setAccessibilityLabel("Set Up Your Own Address…")
        ownAddressHint.isHidden = true
        setUpOwnAddressButton.isHidden = true
        useOwnAddressButton.isHidden = true
        downloadButton.action = #selector(downloadClicked)
        retryDownloadButton.action = #selector(downloadClicked)

        startingGroup.orientation = .horizontal
        startingGroup.alignment = .centerY
        startingGroup.spacing = 8
        startingGroup.addArrangedSubview(spinner)
        startingGroup.addArrangedSubview(startingLabel)

        publishingHeader.orientation = .horizontal
        publishingHeader.alignment = .centerY
        publishingHeader.spacing = 8
        publishingHeader.addArrangedSubview(publishingLabel)
        publishingGroup.orientation = .vertical
        publishingGroup.alignment = .centerX
        publishingGroup.spacing = 6
        publishingGroup.addArrangedSubview(publishingHeader)
        publishingGroup.addArrangedSubview(publishingDetailLabel)
        let ownAddressGroup = NSStackView(views: [ownAddressHint, setUpOwnAddressButton, useOwnAddressButton])
        ownAddressGroup.orientation = .vertical
        ownAddressGroup.alignment = .centerX
        ownAddressGroup.spacing = 8
        self.ownAddressGroup = ownAddressGroup
        ownAddressGroup.isHidden = true

        qrGroup.orientation = .vertical
        qrGroup.alignment = .centerX
        qrGroup.spacing = 10
        qrGroup.addArrangedSubview(qrImageView)
        qrGroup.addArrangedSubview(scanLabel)
        qrGroup.addArrangedSubview(copyLinkButton)

        let approvalButtons = NSStackView(views: [denyButton, allowButton])
        approvalButtons.orientation = .horizontal
        approvalButtons.spacing = 10
        approvalGroup.orientation = .vertical
        approvalGroup.alignment = .centerX
        approvalGroup.spacing = 10
        approvalGroup.addArrangedSubview(codeLabel)
        approvalGroup.addArrangedSubview(approvalLabel)
        approvalGroup.addArrangedSubview(approvalButtons)

        liveGroup.orientation = .vertical
        liveGroup.alignment = .centerX
        liveGroup.addArrangedSubview(liveLabel)

        reconnectingGroup.orientation = .vertical
        reconnectingGroup.alignment = .centerX
        reconnectingGroup.addArrangedSubview(reconnectingLabel)

        panesStack.orientation = .vertical
        panesStack.alignment = .leading
        panesStack.spacing = 4
        panesGroup.orientation = .vertical
        panesGroup.alignment = .leading
        panesGroup.spacing = 6
        panesGroup.addArrangedSubview(sharedPanesLabel)
        panesGroup.addArrangedSubview(panesStack)

        keepGroup.orientation = .vertical
        keepGroup.alignment = .leading
        keepGroup.spacing = 4
        keepGroup.addArrangedSubview(keepButton)
        keepGroup.addArrangedSubview(keepDetail)

        failureGroup.orientation = .vertical
        failureGroup.alignment = .centerX
        failureGroup.addArrangedSubview(failureLabel)

        let installRow = NSStackView(views: [installField, copyButton])
        installRow.orientation = .horizontal
        installRow.alignment = .centerY
        installRow.spacing = 8
        downloadProgressRow.orientation = .horizontal
        downloadProgressRow.alignment = .centerY
        downloadProgressRow.spacing = 8
        downloadProgressRow.addArrangedSubview(downloadProgress)
        downloadProgressRow.addArrangedSubview(downloadingLabel)
        installGroup.orientation = .vertical
        installGroup.alignment = .centerX
        installGroup.spacing = 10
        installGroup.addArrangedSubview(installLabel)
        installGroup.addArrangedSubview(downloadButton)
        installGroup.addArrangedSubview(downloadExplanation)
        installGroup.addArrangedSubview(downloadProgressRow)
        installGroup.addArrangedSubview(downloadErrorLabel)
        installGroup.addArrangedSubview(retryDownloadButton)
        installGroup.addArrangedSubview(installRow)
        downloadProgressRow.isHidden = true
        downloadErrorLabel.isHidden = true
        retryDownloadButton.isHidden = true

        let failureButtons = NSStackView(views: [retryButton, useTemporaryButton])
        failureButtons.orientation = .horizontal
        failureButtons.alignment = .centerY
        failureButtons.spacing = 10
        let root = NSStackView(views: [backgroundLabel, startingGroup, publishingGroup, ownAddressGroup, qrGroup, approvalGroup, liveGroup,
                                       reconnectingGroup, panesGroup, keepGroup, failureGroup, installGroup, failureButtons,
                                       openOnMac, stopButton, closeButton])
        root.orientation = .vertical
        root.alignment = .centerX
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 380),
            qrImageView.widthAnchor.constraint(equalToConstant: 240),
            qrImageView.heightAnchor.constraint(equalToConstant: 240),
            installField.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),
            backgroundLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            startingLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            publishingLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            publishingDetailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            ownAddressHint.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            scanLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            approvalLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            liveLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            reconnectingLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            failureLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            installLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            downloadExplanation.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            downloadErrorLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            downloadProgress.widthAnchor.constraint(equalToConstant: 120),
            keepDetail.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            panesGroup.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            panesStack.widthAnchor.constraint(lessThanOrEqualToConstant: 320)
        ])
        contentView = content
    }

    private func fit() {
        contentView?.layoutSubtreeIfNeeded()
        let height = max(120, contentView?.fittingSize.height ?? 320)
        setContentSize(NSSize(width: 380, height: height))
        contentView?.layoutSubtreeIfNeeded()
    }

    private static func qrImage(for url: URL) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(url.absoluteString.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let context = CIContext()
        guard let cgImage = context.createCGImage(output, from: output.extent) else { return nil }
        let source = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        let side: CGFloat = 240
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            let target = rect.insetBy(dx: 12, dy: 12)
            NSGraphicsContext.current?.imageInterpolation = .none
            source.draw(in: target, from: .zero, operation: .copy, fraction: 1)
            return true
        }
    }

    @objc private func openOnMacClicked() { onOpenOnMac?() }
    @objc private func allowClicked() { onAllow?() }
    @objc private func denyClicked() { onDeny?() }
    @objc private func stopClicked() { onStop?() }
    @objc private func closeClicked() { onClose?() }
    @objc private func retryClicked() { onRetry?() }
    @objc private func useTemporaryClicked() { onUseTemporaryAddress?() }
    @objc private func setUpOwnAddressClicked() { onSetUpOwnAddress?() }
    @objc private func useOwnAddressClicked() { onUseOwnAddress?() }
    @objc private func downloadClicked() { onDownload?() }
    @objc private func keepConnectedChanged() {
        onKeepConnected?(keepButton.state == .on)
    }
    @objc private func paneToggled(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < paneItems.count else { return }
        let item = paneItems[sender.tag]
        onTogglePane?(item.identifier, sender.state == .on)
    }
    /// The link holds the one-time pairing secret, so clipboard managers are asked not to keep it.
    @objc private func copyLinkClicked() {
        guard let pairingLink else { return }
        let item = NSPasteboardItem()
        item.setString(pairingLink.absoluteString, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pairingPasteboard.clearContents()
        pairingPasteboard.writeObjects([item])
    }
    @objc private func copyClicked() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("brew install cloudflared", forType: .string)
    }
}

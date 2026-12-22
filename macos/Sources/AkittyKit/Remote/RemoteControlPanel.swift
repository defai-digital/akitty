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
    enum DownloadState: Equatable {
        case idle
        case downloading(progress: Double)
        case failed(String)
    }

    var onAllow: (() -> Void)?
    var onDeny: (() -> Void)?
    var onStop: (() -> Void)?
    var onRetry: (() -> Void)?
    var onDownload: (() -> Void)?
    var onClose: (() -> Void)?
    var onTogglePane: ((ObjectIdentifier, Bool) -> Void)?
    var onRefreshPanes: (() -> Void)?

    private let spinner = NSProgressIndicator()
    private let startingLabel = NSTextField(labelWithString: "Starting a Cloudflare tunnel… This can take up to a minute.")
    private let qrImageView = NSImageView()
    private let scanLabel = NSTextField(labelWithString: "Scan with your phone's camera. The code works once and expires in 5 minutes.")
    private let codeLabel = NSTextField(labelWithString: "")
    private let approvalLabel = NSTextField(labelWithString: "Check that your phone shows the same code. Allowing lets the phone see the checked panes and their last 200 lines, and type or paste into them.")
    private let allowButton = NSButton(title: "Allow", target: nil, action: nil)
    private let denyButton = NSButton(title: "Deny", target: nil, action: nil)
    private let liveLabel = NSTextField(labelWithString: "Phone connected. It can see the checked panes and their last 200 lines, and type or paste into them.")
    private let reconnectingLabel = NSTextField(labelWithString: "Phone disconnected. Waiting up to 2 minutes for it to reconnect.")
    private let failureLabel = NSTextField(labelWithString: "")
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    private let installLabel = NSTextField(labelWithString: "Remote Control uses cloudflared to create a Cloudflare tunnel. Install it with Homebrew or download it below, then try again.")
    private let installField = NSTextField(labelWithString: "brew install cloudflared")
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let downloadExplanation = NSTextField(labelWithString: "Downloads Cloudflare's signed cloudflared 2026.12.2 (20 MB) from GitHub and checks it before use.")
    private let downloadButton = NSButton(title: "Download cloudflared", target: nil, action: nil)
    private let downloadProgress = NSProgressIndicator()
    private let downloadingLabel = NSTextField(labelWithString: "Downloading cloudflared…")
    private let downloadErrorLabel = NSTextField(labelWithString: "")
    private let retryDownloadButton = NSButton(title: "Retry download", target: nil, action: nil)
    private let footnote = NSTextField(labelWithString: "Cloudflare can read this session while it is shared.")
    private let stopButton = NSButton(title: "Stop Sharing", target: nil, action: nil)
    private let closeButton = NSButton(title: "Close", target: nil, action: nil)
    private let sharedPanesLabel = NSTextField(labelWithString: "Shared panes")
    private let panesStack = NSStackView()
    private let panesGroup = NSStackView()

    private let startingGroup = NSStackView()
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
    private var downloadState: DownloadState = .idle

    init() {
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

    func render(_ state: RemoteShareSession.State) {
        for group in [startingGroup, qrGroup, approvalGroup, liveGroup, reconnectingGroup, failureGroup, installGroup, panesGroup] {
            group.isHidden = true
        }
        retryButton.isHidden = true
        failureLabel.isHidden = true
        stopButton.isHidden = false
        closeButton.isHidden = true
        spinner.stopAnimation(nil)
        isNotInstalled = false
        panesVisible = true
        switch state {
        case .startingTunnel:
            startingGroup.isHidden = false
            spinner.startAnimation(nil)
        case .waitingForScan(let url):
            qrGroup.isHidden = false
            qrImageView.image = Self.qrImage(for: url)
        case .awaitingApproval(let code):
            approvalGroup.isHidden = false
            codeLabel.stringValue = code
        case .live:
            liveGroup.isHidden = false
        case .reconnecting:
            reconnectingGroup.isHidden = false
        case .failed(let message):
            panesVisible = false
            if message == RemoteTunnelError.notInstalledMessage {
                installGroup.isHidden = false
                isNotInstalled = true
                downloadState = .idle
            } else {
                failureGroup.isHidden = false
                failureLabel.isHidden = false
                failureLabel.stringValue = message
            }
            retryButton.isHidden = false
        case .ended(let reason):
            panesVisible = false
            failureGroup.isHidden = false
            failureLabel.isHidden = false
            failureLabel.stringValue = Self.endedMessage(reason)
            stopButton.isHidden = true
            closeButton.isHidden = false
        }
        applyDownloadState()
        applyPanesVisibility()
        fit()
    }

    /// Rebuilds the "Shared panes" checkbox list.
    func renderPanes(_ items: [RemotePaneItem]) {
        paneItems = items
        for view in panesStack.arrangedSubviews {
            panesStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, item) in items.enumerated() {
            let button = NSButton(checkboxWithTitle: item.title, target: self, action: #selector(paneToggled(_:)))
            button.tag = index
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
    func renderDownload(_ state: DownloadState) {
        downloadState = state
        applyDownloadState()
        fit()
    }

    /// How often the panel asked for the keyboard. A background test process cannot observe real key status.
    private(set) var keyboardRequests = 0
    override func makeKeyAndOrderFront(_ sender: Any?) {
        keyboardRequests += 1
        super.makeKeyAndOrderFront(sender)
    }

    override func becomeKey() {
        super.becomeKey()
        onRefreshPanes?()
    }

    private func applyPanesVisibility() {
        panesGroup.isHidden = !(panesVisible && !paneItems.isEmpty)
    }

    private func applyDownloadState() {
        guard isNotInstalled else { return }
        allowButton.keyEquivalent = ""
        switch downloadState {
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
            retryButton.isHidden = true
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
        for field in [startingLabel, scanLabel, approvalLabel, liveLabel, reconnectingLabel, failureLabel, installLabel,
                      downloadExplanation, downloadingLabel, downloadErrorLabel, footnote, sharedPanesLabel] {
            configure(field)
        }
        sharedPanesLabel.alignment = .left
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

        for button in [allowButton, denyButton, stopButton, closeButton, copyButton, retryButton,
                       downloadButton, retryDownloadButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.bezelStyle = .rounded
            button.target = self
        }
        allowButton.action = #selector(allowClicked)
        allowButton.keyEquivalent = "\r"
        denyButton.action = #selector(denyClicked)
        stopButton.action = #selector(stopClicked)
        closeButton.action = #selector(closeClicked)
        copyButton.action = #selector(copyClicked)
        retryButton.action = #selector(retryClicked)
        downloadButton.action = #selector(downloadClicked)
        retryDownloadButton.action = #selector(downloadClicked)

        startingGroup.orientation = .horizontal
        startingGroup.alignment = .centerY
        startingGroup.spacing = 8
        startingGroup.addArrangedSubview(spinner)
        startingGroup.addArrangedSubview(startingLabel)

        qrGroup.orientation = .vertical
        qrGroup.alignment = .centerX
        qrGroup.spacing = 10
        qrGroup.addArrangedSubview(qrImageView)
        qrGroup.addArrangedSubview(scanLabel)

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
        installGroup.addArrangedSubview(installRow)
        installGroup.addArrangedSubview(downloadExplanation)
        installGroup.addArrangedSubview(downloadButton)
        installGroup.addArrangedSubview(downloadProgressRow)
        installGroup.addArrangedSubview(downloadErrorLabel)
        installGroup.addArrangedSubview(retryDownloadButton)
        downloadProgressRow.isHidden = true
        downloadErrorLabel.isHidden = true
        retryDownloadButton.isHidden = true

        let root = NSStackView(views: [startingGroup, qrGroup, approvalGroup, liveGroup, reconnectingGroup, panesGroup,
                                       failureGroup, installGroup, retryButton, footnote, stopButton, closeButton])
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
            startingLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            scanLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            approvalLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            liveLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            reconnectingLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            failureLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            installLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            downloadExplanation.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            downloadErrorLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            downloadProgress.widthAnchor.constraint(equalToConstant: 120),
            footnote.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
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

    @objc private func allowClicked() { onAllow?() }
    @objc private func denyClicked() { onDeny?() }
    @objc private func stopClicked() { onStop?() }
    @objc private func closeClicked() { onClose?() }
    @objc private func retryClicked() { onRetry?() }
    @objc private func downloadClicked() { onDownload?() }
    @objc private func paneToggled(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < paneItems.count else { return }
        let item = paneItems[sender.tag]
        onTogglePane?(item.identifier, sender.state == .on)
    }
    @objc private func copyClicked() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("brew install cloudflared", forType: .string)
    }
}

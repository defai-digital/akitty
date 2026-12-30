import AppKit
import SwiftUI

/// Links to documentation for the running app version, or `main` when the bundle has no release version.
enum HelpLinks {
    static var userGuide: URL { userGuide(version: bundleVersion) }
    static var remoteControl: URL { remoteControl(version: bundleVersion) }

    static func userGuide(version: String?) -> URL { documentationURL("USER_GUIDE.md", version: version) }
    static func remoteControl(version: String?) -> URL { documentationURL("REMOTE_CONTROL.md", version: version) }

    static func documentationURL(_ file: String, version: String?) -> URL {
        URL(string: "https://github.com/defai-digital/akitty/blob/\(releaseReference(for: version))/docs/\(file)")!
    }

    /// Release tags are `v<version>`; anything not made only of digits and dots falls back to `main`.
    static func releaseReference(for version: String?) -> String {
        guard let version, !version.isEmpty,
              version.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              version.first != ".", version.last != ".", !version.contains("..") else {
            return "main"
        }
        return "v" + version
    }

    private static var bundleVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }
}

/// Settings → Remote Control: where cloudflared comes from, its version and the download controls.
/// Changes apply at once; they do not use Settings' Apply button.
@MainActor struct RemoteControlSettingsView: View {
    @ObservedObject var manager: CloudflaredManager
    @ObservedObject var named: RemoteNamedTunnelSettings
    @ObservedObject var setup: RemoteTunnelSetup
    @State private var confirmRemove = false
    @State private var removalError = ""
    @State private var shareActive = false
    @State private var editingNamed = false
    @State private var namedHostname = ""
    @State private var namedToken = ""
    @State private var namedError = ""
    @State private var confirmRemoveNamed = false

    init(manager: CloudflaredManager? = nil, named: RemoteNamedTunnelSettings? = nil, setup: RemoteTunnelSetup? = nil) {
        _manager = ObservedObject(wrappedValue: manager ?? .shared)
        _named = ObservedObject(wrappedValue: named ?? .shared)
        _setup = ObservedObject(wrappedValue: setup ?? .shared)
    }

    private var installation: CloudflaredManager.Installation? { manager.installation }

    private var sourceText: String {
        guard let installation else { return "Not installed" }
        switch installation.source {
        case .homebrew: return "Homebrew"
        case .path: return "PATH"
        case .managed: return "Downloaded by AkiTTY"
        }
    }

    private func sourceExplanation(_ source: CloudflaredManager.Installation.Source) -> String {
        switch source {
        case .homebrew: return "AkiTTY found cloudflared through Homebrew."
        case .path: return "AkiTTY found cloudflared on PATH."
        case .managed: return "AkiTTY downloaded and checked this copy from Cloudflare's GitHub release."
        }
    }

    private var showsBrewCommand: Bool { installation?.source != .homebrew }
    private var showsDownloadButton: Bool { !manager.hasCurrentManagedCopy }
    private var removeDisabled: Bool { manager.isDownloading || manager.isManagedCopyInUse }
    private var downloadMegabytes: Int { max(1, Int(CloudflaredRelease.pinned.size / 1_000_000)) }

    private var namedSaveDisabled: Bool {
        namedHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (named.hostname == nil && namedToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    private var namedTokenPrompt: String {
        named.hostname == nil ? "Paste the token or the install command" : "Leave empty to keep the saved token"
    }

    var body: some View {
        Form {
            Section("cloudflared") {
                LabeledContent("Source", value: sourceText)
                    .accessibilityIdentifier("remote-control-source")
                HStack(alignment: .firstTextBaseline) {
                    Text("Path")
                    Spacer(minLength: 12)
                    Text(installation?.path ?? "Not installed")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel(installation.map { "Path: \($0.path)" } ?? "Path: Not installed")
                        .accessibilityIdentifier("remote-control-path")
                }
                LabeledContent("Version", value: installation == nil ? "Not installed" : installation?.version ?? "Unknown")
                    .accessibilityIdentifier("remote-control-version")
                if let installation {
                    Text(sourceExplanation(installation.source))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            downloadSection

            if manager.hasManagedCopy {
                Section("Downloaded Copy") {
                    HStack {
                        Button("Reveal in Finder") { reveal() }
                            .accessibilityIdentifier("remote-control-reveal")
                        Button("Remove Downloaded Copy") { confirmRemove = true }
                            .accessibilityIdentifier("remote-control-remove")
                            .disabled(removeDisabled)
                    }
                    if manager.isDownloading {
                        Text("A download is running. Wait for it to finish before removing the downloaded copy.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if shareActive && manager.isManagedCopyInUse {
                        Text("Stop Remote Control before removing the downloaded copy.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Removes AkiTTY's downloaded cloudflared copies, including older versions. Homebrew and PATH copies are left alone.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !removalError.isEmpty {
                        Text(removalError).font(.caption).foregroundStyle(.red)
                            .accessibilityIdentifier("remote-control-remove-error")
                    }
                }
            }

            if showsBrewCommand {
                Section("Homebrew") {
                    HStack {
                        Text("brew install cloudflared")
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .accessibilityIdentifier("remote-control-brew-command")
                        Spacer()
                        Button("Copy") { copyBrewCommand() }
                            .accessibilityIdentifier("remote-control-brew-copy")
                    }
                    Text("AkiTTY also uses a Homebrew cloudflared when it is available.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            namedSection

            Section("Privacy") {
                Text("Your screen, History text and typing are encrypted between this Mac and the phone. Cloudflare delivers the phone page and can see when data is sent.")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote-control-privacy")
                Button("Remote Control Guide") { NSWorkspace.shared.open(HelpLinks.remoteControl) }
                    .accessibilityIdentifier("remote-control-guide")
            }
        }.formStyle(.grouped)
            .confirmationDialog("Remove downloaded cloudflared?", isPresented: $confirmRemove, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { removeManagedCopy() }
                    .accessibilityIdentifier("remote-control-remove-confirm")
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("remote-control-remove-cancel")
            } message: {
                Text("Removes AkiTTY's downloaded cloudflared copies, including older versions. Homebrew and PATH copies are left alone.")
            }
            .onAppear { reload() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
            .onReceive(NotificationCenter.default.publisher(for: .remoteControlChanged)) { _ in
                shareActive = !manager.pathsInUse().isEmpty
            }
            // A copy can be installed from an AkiTTY terminal, without the app ever becoming active again.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                if (note.object as? NSWindow)?.windowController is PreferencesWindow { reload() }
            }
            .onChange(of: named.hostname) { _, _ in
                editingNamed = false
            }
    }

    @ViewBuilder private var downloadSection: some View {
        if manager.download != .idle || showsDownloadButton {
            Section("Download") {
                switch manager.download {
                case .idle:
                    if showsDownloadButton {
                        Button("Download cloudflared") { startDownload() }
                            .accessibilityIdentifier("remote-control-download")
                    }
                case .downloading(let progress):
                    ProgressView(value: min(max(progress, 0), 1))
                        .accessibilityLabel("Cloudflared download progress")
                        .accessibilityIdentifier("remote-control-download-progress")
                    Text("Downloading cloudflared…")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("remote-control-downloading")
                case .failed(let message):
                    Text(message)
                        .font(.caption).foregroundStyle(.red)
                        .accessibilityIdentifier("remote-control-download-error")
                    Button("Retry") { startDownload() }
                        .accessibilityIdentifier("remote-control-download-retry")
                }
                Text("Downloads Cloudflare's signed cloudflared \(CloudflaredRelease.pinned.version) (about \(downloadMegabytes) MB) from GitHub and checks it before use.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var cloudflaredMissing: Bool { manager.locate() == nil }

    private var namedSection: some View {
        Section("Your Own Address (Optional)") {
            Text("By default each share gets a temporary Cloudflare address, which can take several minutes to appear. If you have a domain on Cloudflare, one phone at a time can use a fixed address that is ready at once.")
                .font(.caption).foregroundStyle(.secondary)
            if let hostname = named.hostname, !editingNamed {
                LabeledContent("Address", value: hostname)
                    .accessibilityIdentifier("remote-control-named-address")
                namedServiceURL(dashboard: false)
                HStack {
                    Button("Change…") { beginChangeNamed() }
                        .accessibilityIdentifier("remote-control-named-change")
                    Button("Remove") { confirmRemoveNamed = true }
                        .accessibilityIdentifier("remote-control-named-remove")
                        .confirmationDialog("Remove your own address?", isPresented: $confirmRemoveNamed, titleVisibility: .visible) {
                            Button("Remove", role: .destructive) { removeNamed() }
                                .accessibilityIdentifier("remote-control-named-remove-confirm")
                            Button("Cancel", role: .cancel) {}
                                .accessibilityIdentifier("remote-control-named-remove-cancel")
                        } message: {
                            Text("The tunnel and DNS record stay in the Cloudflare account. You can delete them in the dashboard. This only removes the saved address from this Mac.")
                        }
                }
            } else if named.hostname != nil {
                manualTunnelFields
            } else {
                setupControls
                DisclosureGroup("Use an Existing Tunnel", isExpanded: $editingNamed) {
                    manualTunnelFields
                }
                .accessibilityIdentifier("remote-control-named-manual")
            }
            if !namedError.isEmpty {
                Text(namedError).font(.caption).foregroundStyle(.red)
                    .accessibilityIdentifier("remote-control-named-error")
            }
            Text("The token is stored in your keychain. Changes apply to the next share. Do not run the dashboard's install command: AkiTTY runs cloudflared only while you share.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var setupControls: some View {
        switch setup.phase {
        case .running(let step):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                    .accessibilityIdentifier("remote-control-named-setup-progress")
                Text(setupStepText(step))
                    .accessibilityIdentifier("remote-control-named-setup-status")
                Button("Cancel") { setup.cancel() }
                    .accessibilityIdentifier("remote-control-named-setup-cancel")
            }
        case .cleaning:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Cleaning up…")
                    .accessibilityIdentifier("remote-control-named-setup-status")
                Button("Set Up with Cloudflare…") {}
                    .disabled(true)
                    .accessibilityIdentifier("remote-control-named-setup")
            }
        case .idle, .failed:
            Button("Set Up with Cloudflare…") { setup.start() }
                .disabled(cloudflaredMissing)
                .accessibilityIdentifier("remote-control-named-setup")
                .help(cloudflaredMissing ? "Install cloudflared to set this up automatically." : "Set up a tunnel on a domain you choose in the browser.")
            if cloudflaredMissing {
                Text("Install cloudflared to set this up automatically.")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote-control-named-setup-unavailable")
            }
            Text("Sign in to Cloudflare in your browser and choose a domain. AkiTTY creates the tunnel and address for you.")
                .font(.caption).foregroundStyle(.secondary)
            if case .failed(let message) = setup.phase {
                Text(message).font(.caption).foregroundStyle(.red)
                    .accessibilityIdentifier("remote-control-named-setup-error")
            }
        }
    }

    private func setupStepText(_ step: RemoteTunnelSetup.Step) -> String {
        switch step {
        case .login: return "Choose your domain in the browser…"
        case .creatingTunnel: return "Creating the tunnel…"
        case .creatingAddress: return "Creating the address…"
        }
    }

    private var manualTunnelFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Host name", text: $namedHostname, prompt: Text("terminal.example.com"))
                .accessibilityIdentifier("remote-control-named-host")
            SecureField("Tunnel token", text: $namedToken, prompt: Text(namedTokenPrompt))
                .accessibilityIdentifier("remote-control-named-token")
            namedServiceURL(dashboard: true)
            HStack {
                Button("Save") { saveNamed() }
                    .accessibilityIdentifier("remote-control-named-save")
                    .disabled(namedSaveDisabled)
                if named.hostname != nil {
                    Button("Cancel") { cancelNamed() }
                        .accessibilityIdentifier("remote-control-named-cancel")
                }
            }
        }
    }

    private func namedServiceURL(dashboard: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Service URL")
                Spacer(minLength: 12)
                Text(RemoteNamedTunnel.serviceURL)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .accessibilityIdentifier("remote-control-named-service")
                Button("Copy") { copyServiceURL() }
                    .accessibilityIdentifier("remote-control-named-service-copy")
            }
            Text(dashboard
                 ? "Enter this as the service URL in the Cloudflare dashboard."
                 : "Only a tunnel you set up in the Cloudflare dashboard needs this.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func reload() {
        shareActive = !manager.pathsInUse().isEmpty
        manager.refresh()
    }

    private func startDownload() {
        removalError = ""
        manager.install { _ in }
    }

    private func copyBrewCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("brew install cloudflared", forType: .string)
    }

    private func reveal() {
        let current = URL(fileURLWithPath: manager.managedPath)
        let target = FileManager.default.fileExists(atPath: current.path) ? current : manager.managedDirectoryURL
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    private func removeManagedCopy() {
        do {
            try manager.removeManagedCopy()
            removalError = ""
        } catch {
            removalError = error.localizedDescription
        }
    }

    private func copyServiceURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(RemoteNamedTunnel.serviceURL, forType: .string)
    }

    private func saveNamed() {
        do {
            try named.save(hostname: namedHostname, token: namedToken)
            namedToken = ""
            editingNamed = false
            namedError = ""
        } catch {
            namedError = error.localizedDescription
        }
    }

    private func beginChangeNamed() {
        namedHostname = named.hostname ?? ""
        namedToken = ""
        namedError = ""
        editingNamed = true
    }

    private func cancelNamed() {
        editingNamed = false
        namedHostname = named.hostname ?? ""
        namedToken = ""
        namedError = ""
    }

    private func removeNamed() {
        do {
            try named.remove()
            namedHostname = ""
            namedToken = ""
            namedError = ""
            editingNamed = false
        } catch {
            namedError = error.localizedDescription
        }
    }
}

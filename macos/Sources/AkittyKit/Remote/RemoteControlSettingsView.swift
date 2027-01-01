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

/// Settings → Remote Control: which address new shares use, then the cloudflared copy that serves it.
/// Changes apply at once; they do not use Settings' Apply button.
@MainActor struct RemoteControlSettingsView: View {
    @Observable final class TunnelDraft {
        var editing = false
        var hostname = ""
        var token = ""
        var error = ""
        var savedHostname: String?
    }

    @Bindable var draft: TunnelDraft
    @ObservedObject var manager: CloudflaredManager
    @ObservedObject var named: RemoteNamedTunnelSettings
    @ObservedObject var setup: RemoteTunnelSetup
    @State private var confirmRemove = false
    @State private var removalError = ""
    @State private var shareActive = false
    @State private var confirmRemoveNamed = false

    init(manager: CloudflaredManager? = nil, named: RemoteNamedTunnelSettings? = nil, setup: RemoteTunnelSetup? = nil,
         draft: TunnelDraft = TunnelDraft()) {
        self.draft = draft
        _manager = ObservedObject(wrappedValue: manager ?? .shared)
        _named = ObservedObject(wrappedValue: named ?? .shared)
        _setup = ObservedObject(wrappedValue: setup ?? .shared)
    }

    private var installation: CloudflaredManager.Installation? { manager.installation }

    private var installedText: String {
        guard let installation else { return "Not installed" }
        let source = switch installation.source {
        case .homebrew: "Homebrew"
        case .path: "PATH"
        case .managed: "Downloaded by AkiTTY"
        }
        return installation.version.map { "\($0) (\(source))" } ?? source
    }

    private var removeDisabled: Bool { manager.isDownloading || manager.isManagedCopyInUse }
    private var downloadMegabytes: Int { max(1, Int(CloudflaredRelease.pinned.size / 1_000_000)) }

    private var namedSaveDisabled: Bool {
        draft.hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (named.hostname == nil && draft.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    private var namedTokenPrompt: String {
        named.hostname == nil ? "Paste the token or the install command" : "Leave empty to keep the saved token"
    }

    var body: some View {
        Form {
            addressSection
            cloudflaredSection
            Section {
                HStack {
                    Text("Your screen, History text and typing are encrypted between this Mac and the phone. Cloudflare delivers the phone page and can see when data is sent.")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("remote-control-privacy")
                    Spacer()
                    Button("Remote Control Guide") { NSWorkspace.shared.open(HelpLinks.remoteControl) }
                        .accessibilityIdentifier("remote-control-guide")
                }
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
            // A different window may have changed the saved tunnel while this page was closed.
            .onChange(of: named.hostname, initial: true) { _, hostname in
                if hostname != draft.savedHostname {
                    cancelNamed()
                    draft.savedHostname = hostname
                }
            }
    }

    private var cloudflaredSection: some View {
        Section("cloudflared") {
            LabeledContent("Installed", value: installedText)
                .accessibilityIdentifier("remote-control-version")
            downloadControls
            if installation != nil || manager.hasManagedCopy {
                DisclosureGroup("Details") {
                    if let installation {
                        LabeledContent("Path") {
                            Text(installation.path)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .accessibilityLabel("Path: \(installation.path)")
                                .accessibilityIdentifier("remote-control-path")
                        }
                    }
                    if manager.hasManagedCopy { managedCopyControls }
                }
                .accessibilityIdentifier("remote-control-details")
            }
        }
    }

    @ViewBuilder private var downloadControls: some View {
        switch manager.download {
        case .idle:
            if installation == nil {
                Button("Download cloudflared") { startDownload() }
                    .accessibilityIdentifier("remote-control-download")
                Text("Remote Control needs Cloudflare's tunnel program: \(CloudflaredRelease.pinned.version), about \(downloadMegabytes) MB from GitHub, checked before use.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text("Or run \(Text("brew install cloudflared").monospaced())")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        .accessibilityIdentifier("remote-control-brew-command")
                    Spacer()
                    Button("Copy") { copyBrewCommand() }
                        .accessibilityLabel("Copy the Homebrew command")
                        .accessibilityIdentifier("remote-control-brew-copy")
                }
            }
        case .downloading(let progress):
            ProgressView("Downloading cloudflared…", value: min(max(progress, 0), 1))
                .accessibilityIdentifier("remote-control-download-progress")
        case .failed(let message):
            Text(message)
                .font(.caption).foregroundStyle(.red)
                .accessibilityIdentifier("remote-control-download-error")
            Button("Retry") { startDownload() }
                .accessibilityIdentifier("remote-control-download-retry")
        }
    }

    @ViewBuilder private var managedCopyControls: some View {
        HStack {
            Button("Reveal in Finder") { reveal() }
                .accessibilityIdentifier("remote-control-reveal")
            Button("Remove Downloaded Copy") { confirmRemove = true }
                .accessibilityIdentifier("remote-control-remove")
                .disabled(removeDisabled)
        }
        if shareActive && manager.isManagedCopyInUse {
            Text("Stop Remote Control before removing the downloaded copy.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if !removalError.isEmpty {
            Text(removalError).font(.caption).foregroundStyle(.red)
                .accessibilityIdentifier("remote-control-remove-error")
        }
    }

    private var cloudflaredMissing: Bool { manager.locate() == nil }

    private static let temporaryDetail = "Each share gets a new address, no account needed. Cloudflare can take several minutes to publish it."

    private var addressSection: some View {
        Section("Phone Address") {
            if let hostname = named.hostname, !draft.editing {
                Picker("New shares use", selection: $named.usesOwnAddress) {
                    Text(hostname).tag(true)
                    Text("Temporary address").tag(false)
                }
                .pickerStyle(.radioGroup)
                .accessibilityIdentifier("remote-control-named-address")
                Text(named.usesOwnAddress
                     ? "Ready in seconds. One phone at a time; other phones get a temporary address."
                     : Self.temporaryDetail)
                    .font(.caption).foregroundStyle(.secondary)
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
                LabeledContent("New shares use", value: "Temporary address")
                    .accessibilityIdentifier("remote-control-temporary-address")
                Text(Self.temporaryDetail).font(.caption).foregroundStyle(.secondary)
                setupControls
                DisclosureGroup("Use an Existing Tunnel", isExpanded: $draft.editing) {
                    manualTunnelFields
                }
                .accessibilityIdentifier("remote-control-named-manual")
            }
            if !draft.error.isEmpty {
                Text(draft.error).font(.caption).foregroundStyle(.red)
                    .accessibilityIdentifier("remote-control-named-error")
            }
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
                Button("Set Up Your Own Address…") {}
                    .disabled(true)
                    .accessibilityIdentifier("remote-control-named-setup")
            }
        case .idle, .failed:
            Button("Set Up Your Own Address…") { setup.start() }
                .disabled(cloudflaredMissing)
                .accessibilityIdentifier("remote-control-named-setup")
            Text(cloudflaredMissing
                 ? "Install cloudflared below to set up an address on your own domain."
                 : "Have a domain on Cloudflare? Sign in to Cloudflare in your browser and choose it. AkiTTY creates an address that is ready in seconds.")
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
            TextField("Host name", text: $draft.hostname, prompt: Text("terminal.example.com"))
                .accessibilityIdentifier("remote-control-named-host")
            SecureField("Tunnel token", text: $draft.token, prompt: Text(namedTokenPrompt))
                .accessibilityIdentifier("remote-control-named-token")
            namedServiceURL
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

    private var namedServiceURL: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Service URL")
                Spacer(minLength: 12)
                Text(RemoteNamedTunnel.serviceURL)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .accessibilityIdentifier("remote-control-named-service")
                Button("Copy") { copyServiceURL() }
                    .accessibilityLabel("Copy the service URL")
                    .accessibilityIdentifier("remote-control-named-service-copy")
            }
            Text("Enter this as the service URL in the Cloudflare dashboard. Do not run the dashboard's install command: AkiTTY runs cloudflared only while you share. The token is stored in your keychain.")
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
            try named.save(hostname: draft.hostname, token: draft.token)
            draft.token = ""
            draft.editing = false
            draft.error = ""
        } catch {
            draft.error = error.localizedDescription
        }
    }

    private func beginChangeNamed() {
        draft.hostname = named.hostname ?? ""
        draft.token = ""
        draft.error = ""
        draft.editing = true
    }

    private func cancelNamed() {
        draft.editing = false
        draft.hostname = named.hostname ?? ""
        draft.token = ""
        draft.error = ""
    }

    private func removeNamed() {
        do {
            try named.remove()
            draft.hostname = ""
            draft.token = ""
            draft.error = ""
            draft.editing = false
        } catch {
            draft.error = error.localizedDescription
        }
    }
}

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
    @State private var confirmRemove = false
    @State private var removalError = ""
    @State private var shareActive = false

    init(manager: CloudflaredManager? = nil) {
        _manager = ObservedObject(wrappedValue: manager ?? .shared)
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

            Section("Privacy") {
                Text("Cloudflare ends the encryption of the tunnel and can read the shared screen, History text and input.")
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
                shareActive = manager.pathInUse() != nil
            }
            // A copy can be installed from an AkiTTY terminal, without the app ever becoming active again.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                if (note.object as? NSWindow)?.windowController is PreferencesWindow { reload() }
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

    private func reload() {
        shareActive = manager.pathInUse() != nil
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
}

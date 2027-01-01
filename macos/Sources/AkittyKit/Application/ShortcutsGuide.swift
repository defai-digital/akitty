import AppKit
import AppIntents
import SwiftUI

/// Use the action picker's titles, even for actions with a shorter spoken name.
struct ShortcutGuideEntry: Identifiable {
    let id: String
    let title: LocalizedStringResource
    let example: String

    init<I: AppIntent>(_ intent: I.Type, _ example: String) {
        id = String(describing: intent)
        title = intent.title
        self.example = example
    }

    private static let newTerminal = ShortcutGuideEntry(NewTerminalIntent.self, "Open a new terminal in AkiTTY")
    private static let listTerminals = ShortcutGuideEntry(ListTerminalsIntent.self, "List terminals in AkiTTY")
    private static let terminalStatus = ShortcutGuideEntry(GetTerminalStatusIntent.self, "Get terminal status in AkiTTY")
    static let examples = [newTerminal, listTerminals, terminalStatus]
    static let terminals = [
        newTerminal,
        ShortcutGuideEntry(OpenFolderInTerminalIntent.self, "Open a folder in AkiTTY"),
        ShortcutGuideEntry(NewTerminalTabIntent.self, "New tab in AkiTTY"),
        ShortcutGuideEntry(SplitTerminalPaneIntent.self, "Split the terminal in AkiTTY"),
        ShortcutGuideEntry(ShowQuickTerminalIntent.self, "Show the quick terminal in AkiTTY"),
        ShortcutGuideEntry(ShowAgentOverviewIntent.self, "Show agents in AkiTTY"),
        listTerminals,
        terminalStatus,
        ShortcutGuideEntry(FocusTerminalIntent.self, "Focus a terminal in AkiTTY"),
        ShortcutGuideEntry(RequestCommandIntent.self, "Request a command in AkiTTY"),
    ]
    /// Without a fixed Siri phrase: an app can declare at most ten App Shortcuts.
    static let automation = [
        ShortcutGuideEntry(WaitForTerminalIdleIntent.self, "Wait up to 25 seconds for an idle prompt, then check Readiness."),
        ShortcutGuideEntry(ReclaimTerminalControlIntent.self, "Take input back from an agent without stopping its process."),
    ]
    static let workspaces = [
        ShortcutGuideEntry(AttachWorkspaceIntent.self, "Choose a Mac or SSH workspace in AkiTTY and get its panes."),
        ShortcutGuideEntry(ListWorkspacePanesIntent.self, "Get panes from all connected workspaces."),
        ShortcutGuideEntry(GetWorkspacePaneStatusIntent.self, "Read the last state AkiTTY observed for a pane."),
        ShortcutGuideEntry(FocusWorkspacePaneIntent.self, "Bring the selected pane and its tab forward."),
    ]
}

@MainActor final class ShortcutsLauncher: ObservableObject {
    @Published private(set) var opening = false
    @Published var openFailed = false

    func open(using launch: @MainActor () async throws -> Void = {
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: "com.apple.shortcuts") else {
            throw AkittyError.core("Shortcuts is unavailable.")
        }
        _ = try await workspace.openApplication(at: url, configuration: .init())
    }) async {
        guard !opening else { return }
        opening = true
        openFailed = false
        defer { opening = false }
        do { try await launch() }
        catch { openFailed = true }
    }
}

@MainActor struct SiriSettingsView: View {
    private var app: AkittyApplication? { NSApp.delegate as? AkittyApplication }
    @State private var otherCopies: [URL] = []

    /// macOS registers every copy it finds, and Siri may run a different one. Nil identifiers cover unbundled test hosts.
    static func otherCopies(identifier: String? = Bundle.main.bundleIdentifier, current: URL = Bundle.main.bundleURL,
                            registered: (String) -> [URL] = { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) }) -> [URL] {
        guard let identifier else { return [] }
        let own = current.resolvingSymlinksInPath().standardizedFileURL.path
        return registered(identifier).filter { $0.resolvingSymlinksInPath().standardizedFileURL.path != own }
    }
    var body: some View {
        Form {
            Section("Siri on this Mac") {
                Text("Turn on Siri in System Settings. You can also search for “Siri” in the System Settings sidebar.")
                Button("Open Siri in System Settings…") { app?.openSiriSettings(nil) }
                    .accessibilityIdentifier("open-siri-settings")
                Text("AkiTTY can’t check whether Siri is on or which language it uses.")
                    .font(.callout).foregroundStyle(.secondary)
                if !otherCopies.isEmpty {
                    HStack {
                        Label(otherCopies.count == 1 ? "macOS found another copy of AkiTTY. Siri may use that copy instead of this one."
                              : "macOS found \(otherCopies.count) other copies of AkiTTY. Siri may use one of them instead of this one.",
                              systemImage: "exclamationmark.triangle")
                        Spacer()
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(otherCopies) }
                            .accessibilityIdentifier("show-other-copies")
                    }
                }
            }
            Section("Say or type to Siri in English") {
                ForEach(ShortcutGuideEntry.examples) { entry in
                    HStack {
                        Text(entry.example).textSelection(.enabled)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(entry.example, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Copy “\(entry.example)”")
                        .help("Copy phrase")
                    }
                }
                Text("Use these words and include “AkiTTY”. Requests in your own words are not supported.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("If Siri doesn’t respond") {
                Text("1. In Shortcuts, run List AkiTTY Terminals. If it works, AkiTTY’s actions are available.")
                Text("2. In System Settings, check that Siri is on and its language is English.")
                Text("3. Type the phrase to Siri. If that works, Siri may not recognize the name “AkiTTY” when you say it.")
            }
            Section("Shortcuts") {
                Text("Create a shortcut and search for AkiTTY to find terminal and workspace actions.")
                HStack {
                    Button("Open Shortcuts") { app?.openShortcuts(nil) }
                    Button("Siri and Shortcuts Guide…") { app?.showShortcutsGuide(nil) }
                }
                Text("When Siri or Shortcuts requests a command, AkiTTY shows you the exact command and terminal for approval.")
                    .foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
            .onAppear { otherCopies = Self.otherCopies() }
    }
}

@MainActor struct ShortcutsGuide: View {
    @State private var workspaces = false
    @StateObject private var launcher = ShortcutsLauncher()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up.fill").font(.largeTitle).foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("AkiTTY actions").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text("Create a shortcut in Shortcuts and search for AkiTTY.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open Shortcuts") { Task { await launcher.open() } }.disabled(launcher.opening)
            }
            Picker("Action group", selection: $workspaces) {
                Text("Terminals").tag(false)
                Text("Workspaces").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(workspaces
                         ? "Use these actions in the Shortcuts editor with a local or SSH workspace."
                         : "Use these actions in Shortcuts or try the English phrases with Siri.")
                        .fixedSize(horizontal: false, vertical: true)
                    GroupBox {
                        Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
                            GridRow {
                                Text("Action")
                                Text(workspaces ? "How to use it" : "Say to Siri")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.font(.headline)
                            ForEach(workspaces ? ShortcutGuideEntry.workspaces : ShortcutGuideEntry.terminals) { entry in
                                Divider().gridCellUnsizedAxes(.horizontal)
                                GridRow {
                                    Text(entry.title)
                                    Text(entry.example)
                                }.accessibilityElement(children: .combine)
                            }
                            if !workspaces {
                                Divider().gridCellUnsizedAxes(.horizontal)
                                GridRow {
                                    Text("For shortcuts")
                                    Text("How to use it").frame(maxWidth: .infinity, alignment: .leading)
                                }.font(.headline)
                                ForEach(ShortcutGuideEntry.automation) { entry in
                                    Divider().gridCellUnsizedAxes(.horizontal)
                                    GridRow {
                                        Text(entry.title)
                                        Text(entry.example)
                                    }.accessibilityElement(children: .combine)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    }
                    if workspaces {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Build a shortcut to switch panes").font(.headline).accessibilityAddTraits(.isHeader)
                            Text("1. Add \(String(localized: ListWorkspacePanesIntent.title)) to find your connected panes.")
                            Text("2. Add Choose from List and use the returned panes as its input.")
                            Text("3. Pass the chosen item to \(String(localized: FocusWorkspacePaneIntent.title)).")
                        }.padding(.vertical, 4)
                    }
                    Label(workspaces
                          ? "Workspace actions cannot send a command or enable agent approvals. Choose the pane again after reattaching."
                          : "\(String(localized: RequestCommandIntent.title)) always asks you to review the exact command and terminal before sending it.",
                          systemImage: "hand.raised")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.textSelection(.enabled).padding(.horizontal, 2)
            }
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 360)
        .alert("Couldn’t open Shortcuts", isPresented: $launcher.openFailed) {
            Button("OK", role: .cancel) {}
        } message: { Text("Open Shortcuts from the Applications folder and search for AkiTTY.") }
    }
}

@MainActor final class ShortcutsGuideWindow: NSWindowController {
    init() {
        let size = NSSize(width: 620, height: 600)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Siri and Shortcuts"
        window.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: ShortcutsGuide())
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        window.setContentSize(size)
        window.center()
        super.init(window: window)
    }
    required init?(coder: NSCoder) { nil }
}

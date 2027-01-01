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

    static let newTerminal = ShortcutGuideEntry(NewTerminalIntent.self, "Open a new terminal in AkiTTY")
    static let listTerminals = ShortcutGuideEntry(ListTerminalsIntent.self, "List terminals in AkiTTY")
    static let alternateList = ShortcutGuideEntry(ListTerminalsIntent.self, "List AkiTTY terminals")
    static let terminalStatus = ShortcutGuideEntry(GetTerminalStatusIntent.self, "Get terminal status in AkiTTY")
    // The context menu offers only read-only queries. Neither phrase includes terminal data.
    static let paneQueries = [listTerminals, terminalStatus]

    @MainActor func copyPhrase(to board: NSPasteboard) -> Bool {
        board.clearContents()
        let copied = board.setString(example, forType: .string)
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: copied ? "Siri phrase copied" : "Couldn’t copy the Siri phrase",
            .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
        return copied
    }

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
    static let listWorkspacePanes = ShortcutGuideEntry(ListWorkspacePanesIntent.self, "Get panes from all connected workspaces.")
    static let workspaces = [
        ShortcutGuideEntry(AttachWorkspaceIntent.self, "Choose a Mac or SSH workspace in AkiTTY and get its panes."),
        listWorkspacePanes,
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

/// Count only completed list requests in this process. Siri and Shortcuts
/// share the same intent, so a run cannot identify which caller sent it.
@MainActor final class TerminalListRuns: ObservableObject {
    @Published private(set) var count = 0
    func record() { if count < Int.max { count += 1 } }
    func reset() { count = 0 }
}

@MainActor private struct TerminalListCheck: View {
    @ObservedObject var runs: TerminalListRuns
    var body: some View {
        HStack {
            Text("Runs of **List AkiTTY Terminals** in this app — \(runs.count)")
                .accessibilityIdentifier("terminal-list-runs")
            Spacer()
            Button("Reset Count") { runs.reset() }.disabled(runs.count == 0)
        }
        Text("Reset the count before each test. A change means this copy handled the action, whether from Siri, Shortcuts or another automation.")
            .foregroundStyle(.secondary)
    }
}

@MainActor struct SiriSettingsView: View {
    private var app: AkittyApplication? { NSApp.delegate as? AkittyApplication }
    @State private var otherCopies: [URL] = []
    @State private var copiedPhrase: String?
    @State private var copySequence = 0
    @State private var copyFailed = false

    /// macOS registers every copy it finds, and Siri may run a different one. Nil identifiers cover unbundled test hosts.
    static func otherCopies(identifier: String? = Bundle.main.bundleIdentifier, current: URL = Bundle.main.bundleURL,
                            registered: (String) -> [URL] = { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) }) -> [URL] {
        guard let identifier else { return [] }
        let own = current.resolvingSymlinksInPath().standardizedFileURL.path
        return registered(identifier).filter { $0.resolvingSymlinksInPath().standardizedFileURL.path != own }
    }

    private func phrase(_ entry: ShortcutGuideEntry) -> some View {
        HStack {
            Text(entry.example).textSelection(.enabled)
            Spacer()
            Button {
                if entry.copyPhrase(to: .general) {
                    copiedPhrase = entry.example
                    copySequence &+= 1
                } else {
                    copiedPhrase = nil
                    copyFailed = true
                }
            } label: {
                Label(copiedPhrase == entry.example ? "Copied" : "Copy", systemImage: copiedPhrase == entry.example ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Copy “\(entry.example)”")
            .accessibilityValue(copiedPhrase == entry.example ? "Copied" : "")
            .help("Copy phrase")
        }
    }

    var body: some View {
        Form {
            Section("1. Check Shortcuts") {
                if let app { TerminalListCheck(runs: app.terminalListRuns) }
                Text("In Shortcuts, create a shortcut named **Desk Check**. Add **\(String(localized: ShortcutGuideEntry.listTerminals.title))** and click Run. Look for one result per open terminal pane, including splits.")
                Button("Open Shortcuts") { app?.openShortcuts(nil) }
            }
            Section("2. Try Siri") {
                Button("Open Siri in System Settings…") { app?.openSiriSettings(nil) }
                    .accessibilityIdentifier("open-siri-settings")
                Text("Turn on Siri. For these phrases, use English. If the Siri pane is missing, search for “Siri” in the System Settings sidebar.")
                phrase(ShortcutGuideEntry.listTerminals)
                phrase(ShortcutGuideEntry.alternateList)
                Text("Try one phrase per new Siri request. If Siri describes your screen or searches the web and the count stays at zero, try the other phrase or say the saved shortcut name **Desk Check**.")
                    .foregroundStyle(.secondary)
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
                DisclosureGroup("If Siri can’t find an open terminal") {
                    Text("If Run showed your pane, start a new Siri request and say just **Desk Check**. You can also type the shortcut name.")
                    Text("For attached workspaces, run **\(String(localized: ShortcutGuideEntry.listWorkspacePanes.title))** in Shortcuts.")
                }
                DisclosureGroup("If SystemIntents can’t open “(null)”") {
                    Text("Open AkiTTY from Applications. In Shortcuts, try **\(String(localized: ShortcutGuideEntry.newTerminal.title))** by itself. If a window opens, try “\(ShortcutGuideEntry.newTerminal.example)” as a separate Siri request.")
                    Text("If Shortcuts shows the same alert, note the action and macOS version. On a managed Mac, ask your administrator whether app launches are restricted.")
                }
            }
            Section("More phrases") {
                Text("Right-click an ordinary terminal pane for **Copy Siri Phrase**. Hold Option as you click if a program handles mouse input.")
                phrase(ShortcutGuideEntry.terminalStatus)
                Text("Siri may ask which pane to check. Choose it by name or location.")
                    .font(.callout).foregroundStyle(.secondary)
                phrase(ShortcutGuideEntry.newTerminal)
                Button("Siri and Shortcuts Guide…") { app?.showShortcutsGuide(nil) }
                Text("For command requests, AkiTTY asks you to approve the command and the target pane before sending it.")
                    .foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
            .onAppear { otherCopies = Self.otherCopies() }
            .task(id: copySequence) {
                guard copiedPhrase != nil else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                copiedPhrase = nil
            }
            .alert("Couldn’t copy the phrase", isPresented: $copyFailed) {
                Button("OK", role: .cancel) {}
            } message: { Text("Select the phrase and press ⌘C to try again.") }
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

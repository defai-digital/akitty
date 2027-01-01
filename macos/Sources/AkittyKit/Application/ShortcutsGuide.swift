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

    static let terminals = [
        ShortcutGuideEntry(NewTerminalIntent.self, "Open a new terminal in AkiTTY"),
        ShortcutGuideEntry(OpenFolderInTerminalIntent.self, "Open a folder in AkiTTY"),
        ShortcutGuideEntry(NewTerminalTabIntent.self, "New tab in AkiTTY"),
        ShortcutGuideEntry(SplitTerminalPaneIntent.self, "Split the terminal in AkiTTY"),
        ShortcutGuideEntry(ShowQuickTerminalIntent.self, "Show the quick terminal in AkiTTY"),
        ShortcutGuideEntry(ShowAgentOverviewIntent.self, "Show agents in AkiTTY"),
        ShortcutGuideEntry(ListTerminalsIntent.self, "List terminals in AkiTTY"),
        ShortcutGuideEntry(GetTerminalStatusIntent.self, "Get terminal status in AkiTTY"),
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

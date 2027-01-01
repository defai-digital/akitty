import AgentIPC
import AppKit
import SwiftUI

/// A coding-agent CLI AkiTTY can integrate with: where it is installed, its version, and what AkiTTY offers for it.
struct AgentCLI: Identifiable, Equatable {
    let id: String
    let name: String
    let executable: String
    let installURL: URL
    /// The hook integration, or nil when this agent has none in this version.
    let hooks: HookAgent?
    /// The MCP and lifecycle installer, when this client does not use AkiTTY's permission hooks alone.
    let mcp: MCPIntegrationAgent?
    var usesMCP: Bool { mcp != nil }
    /// What this version cannot do for an agent, and why.
    let unavailableReason: String?

    static let all: [AgentCLI] = [
        AgentCLI(id: "claude-code", name: "Claude Code", executable: "claude",
                 installURL: URL(string: "https://code.claude.com/docs/en/setup")!, hooks: .claudeCode, mcp: nil, unavailableReason: nil),
        AgentCLI(id: "codex", name: "Codex", executable: "codex",
                 installURL: URL(string: "https://developers.openai.com/codex/cli")!, hooks: .codex, mcp: nil, unavailableReason: nil),
        AgentCLI(id: "ax-code", name: "AX Code", executable: "ax-code",
                 installURL: URL(string: "https://github.com/defai-digital/ax-code")!, hooks: nil, mcp: .axCode,
                 unavailableReason: "AX Code has no permission hook, so its own approval prompts stay in AX Code; commands it sends to AkiTTY wait in AkiTTY's queue."),
        AgentCLI(id: "grok", name: "Grok", executable: "grok",
                 installURL: URL(string: "https://x.ai/cli")!, hooks: nil, mcp: .grok,
                 unavailableReason: "Grok's own approval prompts stay in Grok; commands it sends through AkiTTY's MCP server wait in AkiTTY's queue."),
        AgentCLI(id: "muse", name: "Muse Code", executable: "muse",
                 installURL: URL(string: "https://dev.meta.ai/docs/muse-code")!, hooks: nil, mcp: .muse,
                 unavailableReason: "Muse Code's own approval prompts stay in Muse Code; commands it sends through AkiTTY's MCP server wait in AkiTTY's queue."),
        AgentCLI(id: "kimi", name: "Kimi Code", executable: "kimi",
                 installURL: URL(string: "https://www.kimi.com/code/docs/en/kimi-code-cli/guides/getting-started.html")!, hooks: nil, mcp: .kimi,
                 unavailableReason: "Kimi Code's PermissionRequest hook is observation-only, so its own approval prompts stay in Kimi Code."),
        AgentCLI(id: "agy", name: "AGY", executable: "agy",
                 installURL: URL(string: "https://antigravity.google/docs/cli/")!, hooks: nil, mcp: .agy,
                 unavailableReason: "AGY's own approval prompts stay in AGY. SessionStart is reported, but AGY documents no SessionEnd hook."),
    ]

    /// Agents whose integration reports turn activity (working, waiting for you, finished) for the tab marks.
    static let reportsTurns: Set<String> = ["claude-code", "codex", "ax-code", "grok", "kimi"]
    static let turnActivity = "Tab marks: working, waiting for you, finished"
    /// What AkiTTY offers once the integration is installed and Local Agent Requests are on.
    var capabilities: [(name: String, available: Bool)] {
        if usesMCP {
            return [("Command requests with approval (MCP)", true), ("Status and conversation reports", true),
                    (Self.turnActivity, Self.reportsTurns.contains(id)),
                    ("Resume a conversation by ID", AgentConversation.resumeCommands[id] != nil)]
        }
        let integrated = hooks != nil
        return [("Status and conversation reports", integrated), ("Bash command approval", integrated),
                (Self.turnActivity, integrated && Self.reportsTurns.contains(id)),
                ("Resume a conversation by ID", AgentConversation.resumeCommands[id] != nil)]
    }

    static var bundledCompanion: String? {
        let path = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("akitty-agent").path
        return path.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
    }

    @MainActor func connect(in app: AkittyApplication) throws {
        guard let companion = Self.bundledCompanion else { throw AkittyError.core("The bundled akitty-agent companion was not found next to AkiTTY.") }
        if let hooks {
            let settings = AgentHookSettings(agent: hooks, executable: companion)
            if try settings.state() != .installed { try settings.install() }
        } else if let mcp {
            let settings = mcp.settings(executable: companion)
            if try settings.state() != .installed { try settings.install() }
        }
        if !app.agentRequests.enabled { try app.setAgentRequests(true) }
    }

    /// Folders searched for agent CLIs. Apps opened from the Finder get a minimal PATH, so the usual install
    /// locations are added after the inherited PATH.
    static func searchPath(environment: [String: String] = ProcessInfo.processInfo.environment,
                           home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let inherited = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let usual = [".local/bin", ".claude/local", ".kimi-code/bin", ".grok/bin", ".npm-global/bin", ".bun/bin", ".volta/bin", ".cargo/bin"].map { home.appendingPathComponent($0).path }
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        var seen = Set<String>()
        return (inherited + usual).filter { $0.hasPrefix("/") && seen.insert($0).inserted }
    }
    /// The first executable named `executable` in `path`, symlinks kept as found. Nil when it is not installed.
    static func locate(_ executable: String, in path: [String] = searchPath()) -> String? {
        for directory in path {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent(executable).path
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue,
               FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
    /// Cache display text only while the same installation is present.
    /// Follow package-manager symlinks, keeping the user's path for display.
    struct Installation: Equatable {
        let path: String
        private let device: dev_t
        private let inode: ino_t
        private let size: off_t
        private let seconds: time_t
        private let nanoseconds: Int

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            self.path = path
            device = info.st_dev; inode = info.st_ino; size = info.st_size
            seconds = info.st_mtimespec.tv_sec; nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    /// A child can close stdout before a failing exit, or leave the pipe
    /// open in a descendant. Wait for the CLI itself and drain available bytes.
    static func readVersionOutput(_ fd: Int32, deadline: TimeInterval, isRunning: () -> Bool) async -> Data? {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 4096 {
            guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            // Observe exit before reading. A last write between EAGAIN and
            // exit must pass through the same bounded append as every other read.
            let running = isRunning()
            let count = read(fd, &buffer, min(buffer.count, 4096 - data.count))
            if count > 0 { data.append(contentsOf: buffer.prefix(count)); continue }
            if count < 0 && errno == EINTR { continue }
            guard count == 0 || errno == EAGAIN || errno == EWOULDBLOCK else { return nil }
            if !running { break }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return nil }
        }
        return data
    }

    /// Read the first version line off the UI thread. Cancelling the
    /// settings task also stops its probe and discards any partial result.
    @concurrent static func version(of executable: String, timeout: TimeInterval = 5) async -> String? {
        guard !Task.isCancelled, timeout.isFinite, timeout > 0 else { return nil }
        let process = Process.forBackgroundLaunch(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = ["--version"]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice; process.standardInput = FileHandle.nullDevice
        // A minimal environment: enough for a script-based CLI to find its interpreter, nothing else from AkiTTY.
        let inherited = ProcessInfo.processInfo.environment
        var environment = ["PATH": searchPath().joined(separator: ":")]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] { if let value = inherited[key] { environment[key] = value } }
        process.environment = environment
        let reader = output.fileHandleForReading
        defer { try? reader.close() }
        let fd = reader.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              !Task.isCancelled, (try? process.run()) != nil else { return nil }
        try? output.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let bytes = await readVersionOutput(fd, deadline: deadline) { process.isRunning }
        if process.isRunning {
            process.terminate()
            // Preserve the grace period even when the task is cancelled.
            await withCheckedContinuation { resume in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) { resume.resume() }
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            // Only a noisy CLI that hit the byte cap may supply a complete
            // line before exit. Discard even a full line on timeout.
            guard bytes?.contains(10) == true else { return nil }
        } else {
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        }
        guard !Task.isCancelled, let data = bytes else { return nil }
        // Drop ANSI escape sequences before the remaining control characters are filtered.
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\u{1b}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)
        return line.map { String(ProgramStatusRecord.displayText($0).prefix(80)) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension Notification.Name {
    /// Posted when Local Agent Requests are turned on or off.
    static let agentRequestsChanged = Notification.Name("AkittyAgentRequestsChanged")
    static let agentConversationReported = Notification.Name("AkittyAgentConversationReported")
}

/// Whether AkiTTY turns Local Agent Requests on when it starts. Off by default: requests stay an explicit choice.
enum AgentRequestsLaunchSetting {
    static let key = "enableAgentRequestsAtLaunch"
    static func isOn(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: key) }
}

/// Settings → Agents: each agent CLI's install state, version, capabilities and hooks, with one-click install and
/// removal. Changes apply at once; they do not wait for Settings' Apply button.
@MainActor struct AgentIntegrationsView: View {
    struct Row: Equatable {
        var installation: AgentCLI.Installation? { didSet { if installation != oldValue { version = nil } } }
        private(set) var version: String?
        mutating func acceptVersion(_ value: String?, from executable: AgentCLI.Installation) {
            if installation == executable { version = value }
        }
        var hooks: AgentHookSettings.State?
        var hooksPath: String?
        var lastReport: String?
    }
    // The sidebar rebuilds this form on each visit. Keep edits in the Settings window.
    @Observable final class Draft {
        var trustedName = ""
        var selectedCLI = "claude-code"
        var quickStartMessage = ""
    }

    let defaults: UserDefaults
    @Bindable var draft = Draft()
    @State private var rows: [String: Row] = [:]
    @State private var message = ""
    @State private var requestsAtLaunch = false
    @State private var requestsOn = false
    @State private var trustedClients: [TrustedAgents.Client] = []
    @State private var confirmTrust = false
    @State private var trustNotice = ""
    @State private var savedApprovalCount = 0
    @State private var confirmClearApprovals = false

    private var app: AkittyApplication? { NSApp.delegate as? AkittyApplication }
    private var companion: String? { AgentCLI.bundledCompanion }

    var body: some View {
        Form {
            quickStart
            Section("Local Agent Requests") {
                // A grouped Form shows the title beside the switch as separate text, so name the switch itself.
                Toggle("Turn on when AkiTTY starts", isOn: $requestsAtLaunch)
                    .accessibilityLabel("Turn on when AkiTTY starts")
                    .onChange(of: requestsAtLaunch) { _, value in defaults.set(value, forKey: AgentRequestsLaunchSetting.key) }
                HStack {
                    Text(requestsOn ? "On now." : "Off now.").foregroundStyle(.secondary)
                    Button(requestsOn ? "Turn Off" : "Turn On") {
                        do { try app?.setAgentRequests(!requestsOn) } catch { message = error.localizedDescription }
                        refresh()
                    }
                }
                Text("Local requests need your approval by default.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Trusted agents") {
                Text(trustedClients.isEmpty ? "Off. No clients are trusted." : "Trust expires when AkiTTY quits.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(trustedClients) { client in
                    HStack {
                        Text(client.name)
                        Spacer()
                        Button("Revoke") {
                            app?.agentRequests.revokeTrustedClient(client.id)
                            refreshTrustedClients()
                        }
                        .accessibilityLabel("Revoke trust for \(client.name)")
                    }
                }
                HStack {
                    TextField("Client name", text: $draft.trustedName)
                    Button("Trust Client…") { confirmTrust = true }
                        .disabled(draft.trustedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || app == nil)
                }
                .alert("Trust this client?", isPresented: $confirmTrust) {
                    Button("Cancel", role: .cancel) {}
                    Button("Trust and Copy Token", role: .destructive) { trustClient() }
                } message: {
                    Text("Anyone with this token can run commands in your AkiTTY panes without per-command approval while Local Agent Requests is on. Commands use your shell’s permissions. The token is copied once. Revoke cancels queued requests, and a command already dispatched can still run.")
                }
                if !trustNotice.isEmpty { Text(trustNotice).font(.caption).foregroundStyle(.secondary) }
            }
            Section("Saved Bash approvals") {
                Text("\(savedApprovalCount) of \(SavedAgentApprovals.limit) saved. Always Allow applies to the same agent, exact command, and reported directory.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Clear Saved Bash Approvals…") { confirmClearApprovals = true }
                    .disabled(savedApprovalCount == 0)
                    .confirmationDialog("Clear all saved Bash approvals?", isPresented: $confirmClearApprovals, titleVisibility: .visible) {
                        Button("Clear Saved Approvals", role: .destructive) { SavedAgentApprovals(defaults: defaults).clear() }
                    }
            }
            Section("Desktop Apps and Other Agents") {
                Text("Apps with a shell tool can use the bundled companion to list panes, request a new pane, and ask to run a command. Clients with stdio MCP support can configure the companion with the mcp argument.")
                    .font(.caption).foregroundStyle(.secondary)
                if let companion {
                    Text(companion).font(.caption.monospaced()).textSelection(.enabled)
                        .accessibilityLabel("Companion path: \(companion)")
                    Button("Copy Companion Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(companion, forType: .string)
                    }
                }
            }
            if companion == nil {
                Text("Install is unavailable: the akitty-agent companion was not found next to AkiTTY. Reinstall AkiTTY, or use its claude-hooks, codex-hooks, or client-specific MCP install command from a copy that has it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(AgentCLI.all) { cli in section(for: cli) }
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.red).accessibilityIdentifier("agents-message") }
        }.formStyle(.grouped)
            .onAppear {
                requestsAtLaunch = AgentRequestsLaunchSetting.isOn(defaults)
                refresh(); refreshTrustedClients(); refreshSavedApprovals()
            }
            // The Akitty menu can turn requests on or off while this tab is open.
            .onReceive(NotificationCenter.default.publisher(for: .agentRequestsChanged)) { _ in refresh() }
            .onReceive(NotificationCenter.default.publisher(for: .agentConversationReported)) { _ in
                for cli in AgentCLI.all { rows[cli.id]?.lastReport = app?.agentRequests.lastReport(agent: cli.id) }
            }
            .onReceive(NotificationCenter.default.publisher(for: SavedAgentApprovals.changed)) { _ in refreshSavedApprovals() }
    }

    private var quickStart: some View {
        let cli = AgentCLI.all.first { $0.id == draft.selectedCLI } ?? AgentCLI.all[0]
        let row = rows[cli.id] ?? Row()
        return Section("Quick Start") {
            Picker("Agent", selection: $draft.selectedCLI) {
                ForEach(AgentCLI.all) { agent in Text(agent.name).tag(agent.id) }
            }
            .accessibilityLabel("Agent")
            .onChange(of: draft.selectedCLI) { _, _ in draft.quickStartMessage = "" }
            if let path = row.installation?.path {
                let ready = row.hooks == .installed && requestsOn
                LabeledContent("Integration", value: describe(row.hooks))
                if let report = row.lastReport { LabeledContent("Last connection", value: report) }
                Button(ready ? "Open \(cli.name)" : requestsOn ? "Set Up and Open \(cli.name)" : "Enable Requests and Open \(cli.name)") {
                    open(cli, path: path)
                }
                .disabled(app == nil || companion == nil || row.hooks == .conflict)
                Button("New Worktree Task…") { app?.startAgentTask(preselect: cli.id) }
                    .disabled(app == nil)
                if !ready {
                    Text(requestsOn ? "Sets up AkiTTY's hooks or MCP configuration." :
                            "Sets up AkiTTY's hooks or MCP configuration and enables Local Agent Requests across all AkiTTY panes for this app launch. Requests need your approval by default.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if cli.hooks == .codex {
                    Text("If Codex asks you to trust new hooks, run /hooks inside Codex and review them.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Button("Install \(cli.name)…") { NSWorkspace.shared.open(cli.installURL) }
                Button("Check Again") { refresh() }
            }
            if !draft.quickStartMessage.isEmpty { Text(draft.quickStartMessage).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func open(_ cli: AgentCLI, path: String) {
        guard let app else { return }
        defer { refresh() }
        do {
            try cli.connect(in: app)
            let source = app.intentWindow()?.active
            let directory = source.flatMap { TerminalWindow.existingDirectory($0.startingDirectory) ? $0.startingDirectory : nil }
            let window = try app.createTerminalWindow(directory: directory, profile: source?.profileID)
            guard let terminal = window.active else { throw AkittyError.core("The agent terminal could not be opened.") }
            try app.launchAgentCLI(path, in: terminal)
            draft.quickStartMessage = "Complete any sign-in or setup prompts in the new terminal."
        } catch { draft.quickStartMessage = error.localizedDescription }
    }

    private func refreshTrustedClients() { trustedClients = app?.agentRequests.trustedClients ?? [] }
    private func refreshSavedApprovals() { savedApprovalCount = SavedAgentApprovals(defaults: defaults).count }

    private func trustClient() {
        guard let service = app?.agentRequests else { return }
        do {
            let enrollment = try service.enrollTrustedClient(name: draft.trustedName)
            let pasteboard = NSPasteboard.general
            let item = NSPasteboardItem()
            item.setString(enrollment.token, forType: .string)
            // Ask clipboard managers to treat the value as sensitive and temporary.
            for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
                item.setData(Data(), forType: .init(type))
            }
            pasteboard.clearContents()
            guard pasteboard.writeObjects([item]) else {
                service.revokeTrustedClient(enrollment.client.id)
                throw AkittyError.core("The token could not be copied. No trust was granted.")
            }
            let change = pasteboard.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
                if pasteboard.changeCount == change { pasteboard.clearContents() }
            }
            trustNotice = "Token copied. AkiTTY clears it from the clipboard after one minute."
            draft.trustedName = ""
            message = ""
        } catch {
            trustNotice = ""
            message = error.localizedDescription
        }
        refreshTrustedClients()
    }

    @ViewBuilder private func section(for cli: AgentCLI) -> some View {
        let row = rows[cli.id] ?? Row()
        Section(cli.name) {
            if let executable = row.installation {
                LabeledContent("Installed", value: row.version.map { "\($0) · \(executable.path)" } ?? executable.path)
                    .task(id: executable) {
                        guard row.version == nil else { return }
                        let version = await AgentCLI.version(of: executable.path)
                        guard !Task.isCancelled, AgentCLI.Installation(executable.path) == executable else { return }
                        rows[cli.id]?.acceptVersion(version, from: executable)
                    }
            } else {
                HStack {
                    Text("Not found in PATH or the usual install folders.").foregroundStyle(.secondary)
                    Button("Install Instructions…") { NSWorkspace.shared.open(cli.installURL) }
                }
            }
            ForEach(cli.capabilities, id: \.name) { capability in
                LabeledContent(capability.name, value: capability.available ? "Available" : "Not available")
            }
            if let hooks = cli.hooks {
                LabeledContent("Hooks", value: describe(row.hooks))
                if let file = row.hooksPath { Text(file).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                HStack {
                    Button(row.hooks == .installed ? "Reinstall" : "Install") { change(hooks) { try $0.install() } }
                        .disabled(companion == nil)
                    if row.hooks != nil && row.hooks != .notInstalled {
                        Button("Remove") { change(hooks) { try $0.uninstall() } }
                    }
                }
                Text(row.lastReport.map { "Connected: \($0)" }
                     ?? "Not connected yet. Start \(cli.name) in an AkiTTY pane with requests on; its conversation appears here.")
                    .font(.caption).foregroundStyle(.secondary)
                if hooks == .codex {
                    Text("After installing, run /hooks in Codex and trust the new hooks. \(hooks.codexHomeWarning ?? "")")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Restart running Claude Code sessions to load a change.").font(.caption).foregroundStyle(.secondary)
                }
            } else if let mcp = cli.mcp {
                LabeledContent(mcp.usesPlugin ? "MCP server and plugin" : "MCP server and session hooks", value: describe(row.hooks))
                if let file = row.hooksPath { Text(file).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                HStack {
                    Button(row.hooks == .installed ? "Reinstall" : "Install") { changeMCP(mcp) { try $0.install() } }
                        .disabled(companion == nil || row.hooks == .conflict)
                    // Remove takes out only AkiTTY's own parts, so it stays available beside a conflicting file.
                    if row.hooks == .installed || row.hooks == .partial || row.hooks == .conflict { Button("Remove") { changeMCP(mcp) { try $0.uninstall() } } }
                }
                Text(mcp.instructions).font(.caption).foregroundStyle(.secondary)
                Text(mcp.configHomeWarning).font(.caption).foregroundStyle(.secondary)
                Text(row.lastReport.map { "Connected: \($0)" } ?? "Not connected yet. Start \(cli.name) in an AkiTTY pane with requests on; its conversation appears here.")
                    .font(.caption).foregroundStyle(.secondary)
                if let reason = cli.unavailableReason { Text(reason).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    private func describe(_ state: AgentHookSettings.State?) -> String {
        switch state {
        case .installed?: return "Installed"
        case .partial?: return "Partly installed; Reinstall repairs it"
        case .notInstalled?: return "Not installed"
        case .conflict?: return "An akitty server, hook or plugin that AkiTTY did not add is there; AkiTTY leaves it alone"
        case nil: return companion == nil ? "Unknown (companion missing)" : "Unreadable settings file"
        }
    }
    private func change(_ agent: HookAgent, _ action: (AgentHookSettings) throws -> Void) {
        guard let companion else { message = "The bundled akitty-agent companion was not found next to AkiTTY."; return }
        do { try action(AgentHookSettings(agent: agent, executable: companion)); message = "" }
        catch { message = error.localizedDescription }
        refresh()
    }
    private func changeMCP(_ agent: MCPIntegrationAgent, _ action: (any AgentMCPSettings) throws -> Void) {
        guard let companion else { message = "The bundled akitty-agent companion was not found next to AkiTTY."; return }
        do { try action(agent.settings(executable: companion)); message = "" }
        catch { message = error.localizedDescription }
        refresh()
    }
    private func refresh() {
        requestsOn = app?.agentRequests.enabled == true
        for cli in AgentCLI.all {
            var row = rows[cli.id] ?? Row()
            row.installation = AgentCLI.locate(cli.executable).flatMap(AgentCLI.Installation.init)
            if let hooks = cli.hooks {
                // Without the companion there is no command to recognize as this copy's, so no state is claimed.
                row.hooksPath = hooks.defaultSettingsPath
                row.hooks = companion.flatMap { try? AgentHookSettings(agent: hooks, executable: $0).state() }
            } else if let mcp = cli.mcp {
                row.hooksPath = mcp.defaultPath
                row.hooks = companion.flatMap { try? mcp.settings(executable: $0).state() }
            }
            row.lastReport = app?.agentRequests.lastReport(agent: cli.id)
            rows[cli.id] = row
        }
    }
}

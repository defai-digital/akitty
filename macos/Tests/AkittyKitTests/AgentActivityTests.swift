import XCTest
import AppKit
@testable import AgentIPC
@testable import AkittyKit

/// Turn activity reported through each agent's hooks: what the hooks send, what the installers write, and how a pane
/// keeps, changes and clears the reported state.
final class AgentActivityTests: XCTestCase {
    private let companion = "/Applications/Akitty.app/Contents/MacOS/akitty-agent"

    private func directory() throws -> URL {
        let url = URL(fileURLWithPath: "/tmp/akitty-activity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func data(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
    /// What one hook run sends to AkiTTY; it must never print anything.
    private func sent(_ event: [String: Any], hook: (Data, (Data, String, TimeInterval) throws -> Data) -> Data?) throws -> [String: Any]? {
        var request: [String: Any]?
        let output = hook(try data(event)) { payload, _, timeout in
            XCTAssertLessThanOrEqual(timeout, 0.5, "a prompt-submit hook must not delay the prompt")
            request = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
            return Data("{}".utf8)
        }
        XCTAssertNil(output, "activity hooks print nothing, so nothing is added to the agent's conversation")
        return request
    }
    private func handlers(_ hooks: [String: Any], _ event: String) -> [[String: Any]] {
        (hooks[event] as? [[String: Any]] ?? []).flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
    }

    func testHookEventsMapToTurnActivityAndSubAgentsNeverReport() {
        XCTAssertEqual(AgentActivityHook.activity(of: ["hook_event_name": "UserPromptSubmit", "prompt": "hi"]), "working")
        XCTAssertEqual(AgentActivityHook.activity(of: ["hook_event_name": "Stop"]), "done")
        XCTAssertEqual(AgentActivityHook.activity(of: ["hook_event_name": "StopFailure", "error": "rate_limit"]), "error")
        XCTAssertEqual(AgentActivityHook.activity(of: ["hook_event_name": "StopCancelled"]), "idle")
        XCTAssertEqual(AgentActivityHook.activity(of: ["hook_event_name": "Notification", "notification_type": "permission_prompt"]), "waiting")
        XCTAssertEqual(AgentActivityHook.activity(of: ["hook_event_name": "Notification", "notification_type": "elicitation_dialog"]), "waiting")
        XCTAssertNil(AgentActivityHook.activity(of: ["hook_event_name": "Notification", "notification_type": "idle_prompt"]),
                     "an idle reminder follows a turn that already ended")
        XCTAssertNil(AgentActivityHook.activity(of: ["hook_event_name": "Notification", "notification_type": "task_complete"]))
        XCTAssertNil(AgentActivityHook.activity(of: ["hook_event_name": "PreToolUse"]))
        XCTAssertNil(AgentActivityHook.activity(of: ["hook_event_name": "StopFailure", "subagentType": "explore"]))
        XCTAssertNil(AgentActivityHook.activity(of: ["hook_event_name": "Stop", "agent_id": "a1"]))
        XCTAssertEqual(AgentActivityHook.activity(of: ["hook_event_name": "Stop", "subagentType": NSNull()]), "done")
    }

    func testEachAgentsHookSendsItsOwnActivityReport() throws {
        let claude = try sent(["hook_event_name": "UserPromptSubmit", "session_id": "c-1", "prompt": "fix it"]) { AgentHook.respond(to: $0, agent: .claudeCode, send: $1) }
        XCTAssertEqual(claude?["agent"] as? String, "claude-code"); XCTAssertEqual(claude?["event"] as? String, "working")
        XCTAssertEqual(claude?["session_id"] as? String, "c-1"); XCTAssertEqual(claude?["op"] as? String, "report")
        let codex = try sent(["hook_event_name": "Stop", "session_id": "x-1", "turn_id": "t"]) { AgentHook.respond(to: $0, agent: .codex, send: $1) }
        XCTAssertEqual(codex?["agent"] as? String, "codex"); XCTAssertEqual(codex?["event"] as? String, "done")
        // Grok runs Claude-compatible hooks too; its payload is reported as Grok's.
        let grokViaClaude = try sent(["hook_event_name": "Stop", "hookEventName": "stop", "session_id": "g-1", "sessionId": "g-1", "workspaceRoot": "/repo"]) {
            AgentHook.respond(to: $0, agent: .claudeCode, send: $1)
        }
        XCTAssertEqual(grokViaClaude?["agent"] as? String, "grok")
        let grok = try sent(["hook_event_name": "Notification", "hookEventName": "notification", "notification_type": "permission_prompt",
                             "notificationType": "permission_prompt", "sessionId": "g-2", "workspaceRoot": "/repo"]) { SessionHook.respond(to: $0, agent: .grok, send: $1) }
        XCTAssertEqual(grok?["agent"] as? String, "grok"); XCTAssertEqual(grok?["event"] as? String, "waiting"); XCTAssertEqual(grok?["session_id"] as? String, "g-2")
        let kimi = try sent(["hook_event_name": "StopFailure", "session_id": "k-1"]) { SessionHook.respond(to: $0, agent: .kimi, send: $1) }
        XCTAssertEqual(kimi?["agent"] as? String, "kimi"); XCTAssertEqual(kimi?["event"] as? String, "error")
        XCTAssertNil(try sent(["hook_event_name": "Stop", "session_id": "a", "sessionId": "b"]) { AgentHook.respond(to: $0, agent: .claudeCode, send: $1) },
                     "disagreeing session IDs are not reported")
        XCTAssertNil(try sent(["hook_event_name": "Notification", "notification_type": "idle_prompt", "session_id": "c-1"]) { AgentHook.respond(to: $0, send: $1) })
    }

    func testInstallersAddShortActivityHooksBesideTheSessionHooks() throws {
        let root = try directory()
        let claudePath = root.appendingPathComponent("settings.json").path
        let claude = AgentHookSettings(agent: .claudeCode, path: claudePath, executable: companion)
        // A file installed by an earlier version is partial, so Settings offers Reinstall.
        try JSONSerialization.data(withJSONObject: ["hooks": ["PermissionRequest": [["matcher": "Bash", "hooks": [["type": "command", "command": claude.command, "timeout": 150]]]],
                                                              "SessionStart": [["hooks": [["type": "command", "command": claude.command, "timeout": 10]]]],
                                                              "SessionEnd": [["hooks": [["type": "command", "command": claude.command, "timeout": 10]]]]]])
            .write(to: URL(fileURLWithPath: claudePath))
        XCTAssertEqual(try claude.state(), .partial)
        try claude.install()
        XCTAssertEqual(try claude.state(), .installed)
        let claudeHooks = try XCTUnwrap(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: claudePath))) as? [String: Any])["hooks"] as? [String: Any])
        for event in ["UserPromptSubmit", "Stop", "Notification"] {
            XCTAssertEqual(handlers(claudeHooks, event).map { $0["timeout"] as? Int }, [5], event)
        }

        let codexPath = root.appendingPathComponent("hooks.json").path
        let codex = AgentHookSettings(agent: .codex, path: codexPath, executable: companion)
        try codex.install()
        let codexHooks = try XCTUnwrap(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: codexPath))) as? [String: Any])["hooks"] as? [String: Any])
        XCTAssertEqual(codexHooks.keys.sorted(), ["PermissionRequest", "SessionEnd", "SessionStart", "Stop", "UserPromptSubmit"],
                       "Codex has no notification hook; its permission prompts reach AkiTTY's sheet")

        let grokHooks = root.appendingPathComponent("hooks/akitty.json")
        let grok = GrokMCPSettings(path: root.appendingPathComponent("config.toml").path, hooksPath: grokHooks.path, executable: companion)
        try grok.install()
        XCTAssertEqual(try grok.state(), .installed)
        let grokEvents = try XCTUnwrap(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: grokHooks)) as? [String: Any])["hooks"] as? [String: Any])
        XCTAssertEqual(grokEvents.keys.sorted(), ["Notification", "SessionEnd", "SessionStart", "Stop", "StopCancelled", "StopFailure", "UserPromptSubmit"])
        XCTAssertEqual((grokEvents["Notification"] as? [[String: Any]])?.first?["matcher"] as? String, "permission_prompt",
                       "only a waiting permission prompt marks the tab, not idle reminders")
        XCTAssertEqual(handlers(grokEvents, "Stop").first?["timeout"] as? Int, 5, "Grok's Stop default is 600 seconds")

        let kimiConfig = root.appendingPathComponent("config.toml.kimi")
        let kimi = KimiMCPSettings(path: root.appendingPathComponent("mcp.json").path, hooksPath: kimiConfig.path, executable: companion)
        try kimi.install()
        XCTAssertEqual(try kimi.state(), .installed)
        let kimiText = try String(contentsOf: kimiConfig, encoding: .utf8)
        for event in ["SessionStart", "SessionEnd", "UserPromptSubmit", "Notification", "Stop", "StopFailure", "Interrupt"] {
            XCTAssertEqual(kimiText.components(separatedBy: "event = \"\(event)\"").count - 1, 1, event)
        }
        try kimi.uninstall()
        XCTAssertFalse(try String(contentsOf: kimiConfig, encoding: .utf8).contains("kimi-hook"))
    }

    func testAXCodePluginReportsTheConversationsActivity() {
        let source = AXCodeMCPSettings(path: "/tmp/ax-code/ax-code.json", executable: companion).pluginSource
        for event in ["permission.asked", "question.asked", "permission.replied", "session.error", "session.idle"] {
            XCTAssertTrue(source.contains("\"\(event)\""), event)
        }
        for state in ["\"waiting\"", "\"working\"", "\"done\"", "\"error\""] { XCTAssertTrue(source.contains(state), state) }
    }

    @MainActor func testPaneKeepsChangesAndClearsReportedActivity() async throws {
        _ = NSApplication.shared
        let root = try directory()
        var preferences = TerminalPreferences()
        preferences.shell = "/bin/sh"
        preferences.shellIntegration = false
        let terminal = try TerminalView(headless: false, forceSoftware: true, forceShaderFailure: false, initial: preferences)
        let service = AgentRequests(source: { [terminal] }, store: AgentEventStore(directory: root.appendingPathComponent("events")), path: root.appendingPathComponent("s.sock").path)
        defer { service.stop(); terminal.shutdown() }
        var changes = 0
        terminal.onAgentActivity = { changes += 1 }

        service.reportActivity(agent: "grok", event: "working", sessionID: "g-1", in: terminal)
        XCTAssertEqual(terminal.agentActivity, AgentActivityReport(agent: "grok", sessionID: "g-1", state: .working))
        service.reportActivity(agent: "grok", event: "waiting", sessionID: "g-1", in: terminal)
        XCTAssertEqual(terminal.agentActivity?.state, .waiting)
        let waiting = try XCTUnwrap(terminal.lastAgentReport)
        terminal.send("\u{1b}", paste: true)
        for _ in 0..<100 where terminal.agentActivity?.state != .working { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(terminal.agentActivity?.state, .working, "answering the prompt resumes the turn")
        XCTAssertEqual(terminal.agentInputHint, .input)
        XCTAssertEqual(terminal.lastAgentReport, waiting)
        service.reportActivity(agent: "grok", event: "done", sessionID: "other", in: terminal)
        XCTAssertEqual(terminal.agentActivity?.state, .working, "an earlier conversation's end does not close this turn")
        terminal.send("\u{1b}")
        for _ in 0..<100 where terminal.agentActivity != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(terminal.agentActivity, "Escape clears the tab mark")
        XCTAssertEqual(terminal.agentInputHint, AgentInputHint.interrupt)
        XCTAssertEqual(terminal.lastAgentReport, waiting, "Local input cannot refresh an agent's report")
        service.reportActivity(agent: "grok", event: "error", sessionID: "g-1", in: terminal)
        terminal.send("x")
        XCTAssertEqual(terminal.agentActivity?.state, .error, "typing does not acknowledge a failed turn")
        XCTAssertNil(terminal.agentInputHint)
        service.reportActivity(agent: "grok", event: "working", sessionID: "g-1", in: terminal)
        service.report(agent: "grok", event: "session_start", sessionID: "g-1", in: terminal)
        XCTAssertEqual(service.describeConversation(for: terminal.session.id), "Grok · g-1")
        service.report(agent: "grok", event: "session_end", sessionID: "g-1", in: terminal)
        XCTAssertNil(terminal.agentActivity, "an ended conversation has no open turn")
        XCTAssertNil(terminal.lastAgentReport)
        XCTAssertEqual(changes, 7)

        // AX Code's companions finish in any order: an older report never replaces a newer one.
        let reporter = UUID().uuidString
        service.reportActivity(agent: "ax-code", event: "done", sessionID: "a-1", in: terminal, reporter: (reporter, 5, 1))
        service.reportActivity(agent: "ax-code", event: "working", sessionID: "a-1", in: terminal, reporter: (reporter, 4, 1))
        XCTAssertNil(terminal.agentActivity)
    }

    @MainActor func testOnlyAcceptedActivityAdvancesReportTime() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let start = ContinuousClock.now - .seconds(90)
        let reporter = UUID().uuidString
        var changes = 0
        terminal.onAgentActivity = { changes += 1 }
        service.report(agent: "ax-code", event: "session_start", sessionID: "a", in: terminal, reporter: (reporter, 1, 1))
        XCTAssertNil(terminal.lastAgentReport)
        service.reportActivity(agent: "ax-code", event: "working", sessionID: "a", in: terminal, reporter: (reporter, 2, 1), received: start)
        let repeatTime = start + .seconds(60)
        service.reportActivity(agent: "ax-code", event: "working", sessionID: "a", in: terminal, reporter: (reporter, 3, 1), received: repeatTime)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(terminal.lastAgentReport?.received, repeatTime)
        service.reportActivity(agent: "ax-code", event: "done", sessionID: "a", in: terminal, reporter: (reporter, 2, 1))
        service.report(agent: "ax-code", event: "session_start", sessionID: "a", in: terminal, reporter: (reporter, 4, 1))
        XCTAssertEqual(terminal.lastAgentReport?.received, repeatTime)
        XCTAssertEqual(terminal.lastAgentReport?.summary, "AX Code · working")
        service.report(agent: "ax-code", event: "session_start", sessionID: "a", in: terminal, reporter: (UUID().uuidString, 1, 2))
        service.reportActivity(agent: "ax-code", event: "done", sessionID: "a", in: terminal, reporter: (reporter, 5, 1))
        XCTAssertNil(terminal.lastAgentReport)
    }

    @MainActor func testShellIntegrationPromptDoesNotEndAnAgentTurn() throws {
        // Agents such as Kimi Code draw their own OSC 133 prompt zones, so a prompt mark never ends a turn.
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        service.reportActivity(agent: "kimi", event: "working", sessionID: "k-1", in: terminal)
        _ = try terminal.session.call("feed", ["text": "\u{1b}]7;file:///tmp\u{7}\u{1b}]133;A\u{7}"])
        terminal.applySnapshot(.success(try terminal.session.snapshot()))
        XCTAssertEqual(terminal.agentActivity?.state, .working)
    }

    @MainActor func testLateLifecycleAndUnrelatedTurnEndKeepTheNewWaitingTurn() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        service.report(agent: "grok", event: "session_start", sessionID: "previous", in: terminal)
        service.report(agent: "grok", event: "session_end", sessionID: "previous", in: terminal)
        service.reportActivity(agent: "grok", event: "waiting", sessionID: "next", in: terminal)
        service.reportActivity(agent: "grok", event: "done", sessionID: "unrelated", in: terminal)
        XCTAssertEqual(terminal.agentActivity?.sessionID, "next")
        XCTAssertEqual(terminal.agentAttention.kind, .waiting)

        service.reportActivity(agent: "grok", event: "waiting", sessionID: "next", in: terminal)
        service.report(agent: "grok", event: "session_start", sessionID: "next", in: terminal)
        XCTAssertEqual(terminal.agentActivity?.sessionID, "next")
        XCTAssertEqual(terminal.agentAttention.kind, .waiting)
    }

    @MainActor func testRetiredReporterCannotFinishANewTurnWithTheSameConversationID() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let old = UUID().uuidString, current = UUID().uuidString
        service.report(agent: "ax-code", event: "session_start", sessionID: "shared", in: terminal, reporter: (old, 1, 1))
        service.report(agent: "ax-code", event: "session_start", sessionID: "shared", in: terminal, reporter: (current, 1, 2))
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "shared", in: terminal, reporter: (current, 3, 2))
        service.reportActivity(agent: "ax-code", event: "done", sessionID: "shared", in: terminal, reporter: (old, 10, 1))
        XCTAssertEqual(terminal.agentAttention.kind, .waiting)
        service.reportActivity(agent: "ax-code", event: "done", sessionID: "shared", in: terminal, reporter: (current, 4, 2))
        XCTAssertEqual(terminal.agentAttention.kind, .completed)
    }

    @MainActor func testRetiredReporterCannotReplaceAConversationStartedWithoutAReporter() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let reporter = UUID().uuidString
        service.report(agent: "ax-code", event: "session_start", sessionID: "old", in: terminal, reporter: (reporter, 1, 1))
        service.report(agent: "grok", event: "session_start", sessionID: "current", in: terminal)
        service.report(agent: "ax-code", event: "session_end", sessionID: "old", in: terminal, reporter: (reporter, 2, 1))
        XCTAssertEqual(service.conversation(for: terminal)?.sessionID, "current")
        service.report(agent: "grok", event: "session_end", sessionID: "current", in: terminal)
        XCTAssertEqual(service.agentSession(for: terminal.session.id)?.ended, true)
    }

    @MainActor func testSequencedActivitySurvivesArrivingBeforeTheNewLifecycleReport() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let reporter = UUID().uuidString
        service.report(agent: "ax-code", event: "session_start", sessionID: "old", in: terminal, reporter: (reporter, 1, 1))
        service.reportActivity(agent: "ax-code", event: "working", sessionID: "old", in: terminal, reporter: (reporter, 2, 1))
        let arrived = ContinuousClock.now - .seconds(15)
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "new", in: terminal, reporter: (reporter, 4, 1), received: arrived)
        XCTAssertEqual(terminal.agentActivity?.sessionID, "old", "wait for the lifecycle report before switching conversations")

        service.report(agent: "ax-code", event: "session_start", sessionID: "new", in: terminal, reporter: (reporter, 3, 1))
        XCTAssertEqual(terminal.agentActivity?.sessionID, "new")
        XCTAssertEqual(terminal.lastAgentReport?.received, arrived, "Deferral must preserve arrival time")
        XCTAssertEqual(terminal.agentAttention.kind, .waiting)
        service.report(agent: "ax-code", event: "session_end", sessionID: "new", in: terminal, reporter: (reporter, 5, 1))
        XCTAssertNil(terminal.agentAttention.kind)
    }

    @MainActor func testNewestActivitySurvivesOlderLifecycleSwitchesWithinOneReporter() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let reporter = UUID().uuidString
        service.report(agent: "ax-code", event: "session_start", sessionID: "a", in: terminal, reporter: (reporter, 1, 1))
        service.reportActivity(agent: "ax-code", event: "working", sessionID: "a", in: terminal, reporter: (reporter, 2, 1))
        let arrived = ContinuousClock.now - .seconds(10)
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "a", in: terminal, reporter: (reporter, 6, 1), received: arrived)
        service.report(agent: "ax-code", event: "session_start", sessionID: "b", in: terminal, reporter: (reporter, 3, 1))
        service.report(agent: "ax-code", event: "session_start", sessionID: "a", in: terminal, reporter: (reporter, 4, 1))
        service.reportActivity(agent: "ax-code", event: "working", sessionID: "a", in: terminal, reporter: (reporter, 5, 1))
        XCTAssertEqual(terminal.agentActivity?.sessionID, "a")
        XCTAssertEqual(terminal.agentActivity?.state, .waiting)
        XCTAssertEqual(terminal.lastAgentReport?.received, arrived)
    }

    @MainActor func testNewestActivitySurvivesAnOlderSessionEnd() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let reporter = UUID().uuidString
        service.report(agent: "ax-code", event: "session_start", sessionID: "a", in: terminal, reporter: (reporter, 1, 1))
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "a", in: terminal, reporter: (reporter, 4, 1))
        service.report(agent: "ax-code", event: "session_end", sessionID: "a", in: terminal, reporter: (reporter, 2, 1))
        XCTAssertNil(terminal.agentActivity)
        service.report(agent: "ax-code", event: "session_start", sessionID: "a", in: terminal, reporter: (reporter, 3, 1))
        XCTAssertEqual(terminal.agentActivity?.state, .waiting)
        XCTAssertEqual(terminal.agentAttention.kind, .waiting)
    }

    @MainActor func testDelayedLifecycleDoesNotRestoreUserClearedActivity() async throws {
        _ = NSApplication.shared
        var preferences = TerminalPreferences()
        preferences.shell = "/bin/sh"
        preferences.shellIntegration = false
        let terminal = try TerminalView(headless: false, forceSoftware: true, forceShaderFailure: false, initial: preferences)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let reporter = UUID().uuidString
        service.report(agent: "ax-code", event: "session_start", sessionID: "a", in: terminal, reporter: (reporter, 1, 1))
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "a", in: terminal, reporter: (reporter, 4, 1))
        terminal.send("\u{1b}")
        for _ in 0..<100 where terminal.agentActivity != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(terminal.agentActivity)
        XCTAssertEqual(terminal.agentInputHint, AgentInputHint.interrupt)
        service.report(agent: "ax-code", event: "session_end", sessionID: "a", in: terminal, reporter: (reporter, 2, 1))
        service.report(agent: "ax-code", event: "session_start", sessionID: "a", in: terminal, reporter: (reporter, 3, 1))
        XCTAssertNil(terminal.agentActivity)
        XCTAssertNil(terminal.agentInputHint)
    }

    @MainActor func testReplacementReporterKeepsEarlyActivitySeparateForTheSameConversation() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let old = UUID().uuidString, replacement = UUID().uuidString
        service.report(agent: "ax-code", event: "session_start", sessionID: "shared", in: terminal, reporter: (old, 1, 1))
        service.reportActivity(agent: "ax-code", event: "working", sessionID: "shared", in: terminal, reporter: (old, 2, 1))
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "shared", in: terminal, reporter: (replacement, 2, 2))
        XCTAssertEqual(terminal.agentActivity?.state, .working)
        service.reportActivity(agent: "ax-code", event: "done", sessionID: "shared", in: terminal, reporter: (old, 3, 1))
        service.report(agent: "ax-code", event: "session_start", sessionID: "shared", in: terminal, reporter: (replacement, 1, 2))
        XCTAssertEqual(terminal.agentActivity?.state, .waiting)
        XCTAssertEqual(terminal.agentAttention.kind, .waiting)

        service.report(agent: "ax-code", event: "session_end", sessionID: "shared", in: terminal, reporter: (replacement, 3, 2))
        let resumed = UUID().uuidString
        service.reportActivity(agent: "ax-code", event: "working", sessionID: "shared", in: terminal, reporter: (resumed, 2, 3))
        XCTAssertNil(terminal.agentActivity)
        service.report(agent: "ax-code", event: "session_start", sessionID: "shared", in: terminal, reporter: (resumed, 1, 3))
        XCTAssertEqual(terminal.agentActivity?.state, .working)
        service.report(agent: "ax-code", event: "session_start", sessionID: "shared", in: terminal)
        service.report(agent: "ax-code", event: "session_end", sessionID: "shared", in: terminal, reporter: (resumed, 3, 3))
        XCTAssertEqual(service.agentSession(for: terminal.session.id)?.ended, false)
    }

    @MainActor func testFirstSequencedActivityWaitsForItsReporterAndKeepsArrivalTime() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let first = UUID().uuidString, second = UUID().uuidString
        let received = ContinuousClock.now - .seconds(15)
        service.reportActivity(agent: "ax-code", event: "working", sessionID: "same", in: terminal,
                               reporter: (second, 2, 2), received: received)
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "same", in: terminal, reporter: (first, 3, 1))
        XCTAssertNil(terminal.lastAgentReport)
        XCTAssertNil(terminal.agentAttention.kind)
        service.report(agent: "ax-code", event: "session_start", sessionID: "same", in: terminal, reporter: (second, 1, 2))
        XCTAssertEqual(terminal.lastAgentReport?.received, received)
        XCTAssertEqual(terminal.agentActivity?.state, .working)
    }

    @MainActor func testReporterChurnKeepsTheNewestDeferredActivity() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let reporters = (0..<33).map { _ in UUID().uuidString }
        for (i, id) in reporters.enumerated() {
            let epoch = UInt64(i + 1)
            XCTAssertEqual(try service.beginAXCodeReport(reporter: id, in: terminal), String(epoch))
            // The second reporter has the smallest sequence until the newest one arrives.
            let sequence: UInt64 = i == 1 ? 3 : i == 32 ? 2 : 10
            service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "same", in: terminal,
                                   reporter: (id, sequence, epoch))
        }
        service.reportActivity(agent: "ax-code", event: "done", sessionID: "same", in: terminal, reporter: (reporters[1], 4, 2))
        service.report(agent: "ax-code", event: "session_start", sessionID: "same", in: terminal, reporter: (reporters[32], 1, 33))
        XCTAssertEqual(terminal.lastAgentReport?.event, "waiting")
    }

    @MainActor func testSequencedEndOvertakingAnotherStartRetiresPriorActivity() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let reporter = UUID().uuidString
        service.report(agent: "ax-code", event: "session_start", sessionID: "a", in: terminal, reporter: (reporter, 1, 1))
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "a", in: terminal, reporter: (reporter, 2, 1))
        XCTAssertNotNil(terminal.lastAgentReport)
        service.report(agent: "ax-code", event: "session_end", sessionID: "b", in: terminal, reporter: (reporter, 5, 1))
        service.report(agent: "ax-code", event: "session_end", sessionID: "a", in: terminal, reporter: (reporter, 3, 1))
        service.report(agent: "ax-code", event: "session_start", sessionID: "b", in: terminal, reporter: (reporter, 4, 1))
        XCTAssertNil(terminal.agentAttention.kind)
        XCTAssertNil(terminal.agentActivity)
        XCTAssertNil(terminal.lastAgentReport)
        let received = ContinuousClock.now - .seconds(8)
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "c", in: terminal, reporter: (reporter, 7, 1), received: received)
        XCTAssertNil(terminal.lastAgentReport)
        service.report(agent: "ax-code", event: "session_start", sessionID: "c", in: terminal, reporter: (reporter, 6, 1))
        XCTAssertEqual(terminal.lastAgentReport?.received, received)
        XCTAssertEqual(terminal.agentAttention.kind, .waiting)
    }

    @MainActor func testLegacyTakeoverSeparatesActivityUntilANewerSequencedStart() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        let reporter = UUID().uuidString
        service.report(agent: "ax-code", event: "session_start", sessionID: "shared", in: terminal, reporter: (reporter, 1, 1))
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "shared", in: terminal, reporter: (reporter, 3, 1))
        XCTAssertEqual(terminal.agentAttention.kind, .waiting)
        service.report(agent: "ax-code", event: "session_start", sessionID: "shared", in: terminal)
        XCTAssertNil(terminal.agentAttention.kind)
        XCTAssertNil(terminal.agentActivity)
        XCTAssertNil(terminal.lastAgentReport)

        service.reportActivity(agent: "ax-code", event: "working", sessionID: "shared", in: terminal)
        let legacy = try XCTUnwrap(terminal.lastAgentReport)
        service.report(agent: "ax-code", event: "session_start", sessionID: "stale", in: terminal, reporter: (reporter, 2, 1))
        service.reportActivity(agent: "ax-code", event: "done", sessionID: "shared", in: terminal, reporter: (reporter, 4, 1))
        XCTAssertEqual(service.agentSession(for: terminal.session.id)?.sessionID, "shared")
        XCTAssertEqual(terminal.lastAgentReport, legacy)
        XCTAssertNil(terminal.agentAttention.kind)

        let arrived = ContinuousClock.now - .seconds(2)
        service.reportActivity(agent: "ax-code", event: "waiting", sessionID: "shared", in: terminal,
                               reporter: (reporter, 6, 1), received: arrived)
        XCTAssertEqual(terminal.lastAgentReport, legacy)
        service.report(agent: "ax-code", event: "session_start", sessionID: "shared", in: terminal, reporter: (reporter, 5, 1))
        XCTAssertEqual(terminal.lastAgentReport?.received, arrived)
        XCTAssertEqual(terminal.agentAttention.kind, .waiting)
        service.reportActivity(agent: "ax-code", event: "done", sessionID: "shared", in: terminal)
        XCTAssertEqual(terminal.agentAttention.kind, .waiting, "a late legacy event must not end the new turn")
    }

    @MainActor func testRejectedInputDoesNotAcknowledgeAnAgentPrompt() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        service.reportActivity(agent: "grok", event: "waiting", sessionID: "asking", in: terminal)
        _ = try terminal.session.acquireControl(actor: "agent")
        let failed = expectation(description: "the PTY write fails")
        terminal.onStatus = { value in
            if value.contains("reclaim control before typing") { failed.fulfill() }
        }
        terminal.send("1")
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertNil(terminal.agentInputHint)
        XCTAssertEqual(terminal.agentActivity?.state, .waiting)
        XCTAssertEqual(terminal.agentAttention.kind, .waiting)
    }

    @MainActor func testAcceptedInputDoesNotAcknowledgeANewerAgentPrompt() async throws {
        _ = NSApplication.shared
        let root = try directory()
        var preferences = TerminalPreferences()
        preferences.shell = "/bin/sh"
        preferences.directory = root.path
        preferences.shellIntegration = false
        let terminal = try TerminalView(headless: false, forceSoftware: true, forceShaderFailure: false, initial: preferences)
        defer { terminal.shutdown() }
        let service = AgentRequests(source: { [terminal] })
        service.reportActivity(agent: "grok", event: "waiting", sessionID: "asking", in: terminal)
        terminal.send(": > accepted\r")
        // The previous write's completion cannot run on the main actor before this repeated report.
        service.reportActivity(agent: "grok", event: "waiting", sessionID: "asking", in: terminal)
        let marker = root.appendingPathComponent("accepted").path
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: marker) { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
        XCTAssertNil(terminal.agentInputHint)
        XCTAssertEqual(terminal.agentActivity?.state, .waiting)
    }
}

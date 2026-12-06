import Foundation

/// Turn activity that coding agents report through their own hooks, so a tab can show that an agent is working,
/// is waiting for the person at a prompt, or finished its turn. Reports are unverified, like every program report,
/// and only change what AkiTTY displays.
public enum AgentActivityHook {
    /// A prompt-submit hook delays the person's prompt until it returns, so a report must give up quickly.
    static let reportTimeout: TimeInterval = 0.5
    /// Timeout (seconds) written for every activity hook. Grok's Stop hooks otherwise default to 600 seconds.
    static let hookTimeout = 5
    /// Notification types that mean the agent shows a prompt and waits for the person.
    static let waitingNotifications: Set<String> = ["permission_prompt", "elicitation_dialog"]

    /// The activity one hook event reports, or nil when it reports none.
    public static func activity(of event: [String: Any]) -> String? {
        guard let name = event["hook_event_name"] as? String else { return nil }
        // A sub-agent's turn runs while its parent works; its end or failure is not the parent's.
        for key in ["subagentType", "subagent_type", "agent_id"] where !(event[key] == nil || event[key] is NSNull) { return nil }
        switch name {
        case "UserPromptSubmit": return "working"
        case "Stop": return "done"
        case "StopFailure": return "error"
        case "StopCancelled", "Interrupt": return "idle"
        case "Notification":
            guard let type = event["notification_type"] as? String ?? event["notificationType"] as? String,
                  waitingNotifications.contains(type) else { return nil }
            return "waiting"
        default: return nil
        }
    }

    /// The conversation an event belongs to; the snake_case and camelCase spellings must agree when both are sent.
    static func sessionID(in event: [String: Any]) -> String? {
        let snakeID = event["session_id"] as? String, camelID = event["sessionId"] as? String
        guard let id = snakeID ?? camelID, snakeID == nil || camelID == nil || snakeID == camelID else { return nil }
        return id
    }

    /// Sends the activity report for `event`, if it carries one. Never prints anything: some agents add a
    /// prompt-submit hook's output to the conversation.
    static func report(_ event: [String: Any], agent: String, path: String, send: (Data, String, TimeInterval) throws -> Data) {
        guard let state = activity(of: event), let session = sessionID(in: event) else { return }
        let request: [String: Any] = ["version": 1, "op": "report", "agent": agent, "event": state, "session_id": session]
        if let payload = try? JSONSerialization.data(withJSONObject: request) { _ = try? send(payload, path, reportTimeout) }
    }
}

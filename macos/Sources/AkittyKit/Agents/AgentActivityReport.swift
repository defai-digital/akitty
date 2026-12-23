import Foundation

/// The turn state a coding agent reported for a pane through its hooks. A finished, cancelled or exited turn has
/// no report. Unverified: any program in the pane could send one.
struct AgentActivityReport: Equatable {
    enum State: String, Equatable {
        /// A prompt was submitted and the turn is running.
        case working
        /// The agent shows a permission prompt or question and waits for the person.
        case waiting
        /// The turn ended with an error (an API failure, for example).
        case error
        /// What the tab mark and Agent Overview say.
        var label: String {
            switch self {
            case .working: return "working"
            case .waiting: return "waiting for you"
            case .error: return "turn failed"
            }
        }
    }
    let agent: String
    let sessionID: String
    var state: State
}

/// Host receipt time for a turn report, independent of local input and session lifecycle.
struct AgentActivityReceipt: Equatable {
    let agent: String
    let sessionID: String
    let event: String
    let received: ContinuousClock.Instant

    var summary: String {
        let name = AgentRequests.agentNames[agent] ?? agent
        let label = AgentActivityReport.State(rawValue: event)?.label ?? (event == "done" ? "turn ended" : "idle")
        return "\(name) · \(label)"
    }

    func age(at now: ContinuousClock.Instant) -> String {
        let seconds = max(0, received.duration(to: now).components.seconds)
        if seconds < 60 { return "\(seconds)s ago" }
        if seconds < 3600 { return "\(seconds / 60)m ago" }
        if seconds < 86400 { return "\(seconds / 3600)h ago" }
        return "\(seconds / 86400)d ago"
    }
}

enum AgentInputHint: String {
    case input = "Input sent"
    case interrupt = "Interrupt sent"
}

struct AgentAttention: Equatable {
    enum Kind: String, CaseIterable {
        case approval = "Approval"
        case waiting = "Waiting for you"
        case failed = "Failed"
        case completed = "Completed"
    }
    struct Conversation: Equatable {
        let agent: String
        let id: String
    }
    private(set) var conversation: Conversation?
    private(set) var kind: Kind?
    private(set) var unread = false

    mutating func report(_ event: String, visible: Bool, conversation: Conversation? = nil) {
        if let conversation, self.conversation != conversation {
            self = AgentAttention()
            self.conversation = conversation
        }
        let next: Kind?
        switch event {
        case "waiting": next = .waiting
        case "error": next = .failed
        case "done": next = .completed
        case "idle": next = kind == .waiting ? nil : kind
        case "working": next = nil
        default: return
        }
        if next == kind {
            if !visible && (next == .waiting || next == .failed) { unread = true }
            return
        }
        kind = next
        unread = next != nil && !visible
    }

    mutating func acknowledge() { unread = false }
}

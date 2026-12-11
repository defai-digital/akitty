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

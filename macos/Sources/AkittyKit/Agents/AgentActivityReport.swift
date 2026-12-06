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

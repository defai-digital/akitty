import Foundation

/// A quiet shell can be current indefinitely. Only time a request that
/// actually left the UI. Reuse one timer across every poll of a live pane.
@MainActor final class WorkspaceScreenDeadline {
    private let source = DispatchSource.makeTimerSource(queue: .main)
    private var due: DispatchTime?
    private var scheduled = false

    init(expired: @escaping @MainActor () -> Void) {
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let due = self.due else { self.scheduled = false; return }
                // Bursts share the first scheduled wake. Only the request
                // still in flight can become stale, at its own deadline.
                guard DispatchTime.now() >= due else {
                    self.source.schedule(deadline: due)
                    return
                }
                self.scheduled = false
                self.due = nil
                expired()
            }
        }
        source.activate()
    }

    func begin() {
        let deadline = DispatchTime.now() + .seconds(2)
        due = deadline
        guard !scheduled else { return }
        scheduled = true
        source.schedule(deadline: deadline)
    }

    func finish() { due = nil }

    deinit { source.cancel() }
}

/// Presentation state belongs to a particular attachment. A screen can
/// remain readable after the data channel or a snapshot request failed.
enum WorkspaceDisplayState: String, Codable {
    case connecting, notifications, polling, stale, exited, failed, disconnected
    static let delayedInput = "Input may reach the shell late. Check the result before repeating a command."

    var label: String {
        switch self {
        case .connecting: "Connecting"
        case .notifications: "Live updates"
        case .polling: "Polling"
        case .stale: "Stale screen"
        case .exited: "Exited"
        case .failed: "Terminal error"
        case .disconnected: "Disconnected · Last screen"
        }
    }
}

/// Counts only. In particular, errors, command text and PTY data never enter
/// the counters that a person may choose to export.
struct WorkspaceCounters: Codable, Equatable {
    var notifications: UInt64 = 0
    var fallbackTransitions: UInt64 = 0
    var timerTicks: UInt64 = 0
    var snapshotReplies: UInt64 = 0
    var snapshotFailures: UInt64 = 0
    var queueRejections: UInt64 = 0

    mutating func include(_ other: WorkspaceCounters) {
        notifications &+= other.notifications
        fallbackTransitions &+= other.fallbackTransitions
        timerTicks &+= other.timerTicks
        snapshotReplies &+= other.snapshotReplies
        snapshotFailures &+= other.snapshotFailures
        queueRejections &+= other.queueRejections
    }
}

import Foundation

/// Presentation state belongs to a particular attachment. A screen can
/// remain readable after the data channel or a snapshot request failed.
enum WorkspaceDisplayState: String, Codable {
    case connecting, notifications, polling, stale, exited, failed, disconnected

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

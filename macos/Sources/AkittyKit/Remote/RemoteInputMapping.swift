import Foundation

/// Translates phone input for terminal modes that differ from the phone's default key bar.
enum RemoteInputMapping {
    static func translate(_ text: String, appCursor: Bool) -> String {
        guard appCursor else { return text }
        switch text {
        case "\u{1b}[A": return "\u{1b}OA"
        case "\u{1b}[B": return "\u{1b}OB"
        case "\u{1b}[C": return "\u{1b}OC"
        case "\u{1b}[D": return "\u{1b}OD"
        default: return text
        }
    }
}

import Foundation

/// Translates phone input for terminal modes that differ from the phone's default key bar.
enum RemoteInputMapping {
    static func translate(_ text: String, appCursor: Bool) -> String {
        guard appCursor else { return text }
        if text.hasPrefix("\u{1b}") {
            let remainder = String(text.dropFirst())
            let translated = translateCSI(remainder)
            if translated != remainder { return "\u{1b}" + translated }
        }
        return translateCSI(text)
    }

    private static func translateCSI(_ text: String) -> String {
        switch text {
        case "\u{1b}[A": return "\u{1b}OA"
        case "\u{1b}[B": return "\u{1b}OB"
        case "\u{1b}[C": return "\u{1b}OC"
        case "\u{1b}[D": return "\u{1b}OD"
        case "\u{1b}[H": return "\u{1b}OH"
        case "\u{1b}[F": return "\u{1b}OF"
        default: return text
        }
    }
}

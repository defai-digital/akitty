import AppKit

/// Search only the displayed metadata. A numbered host label must match a whole
/// component, even after a workspace has recycled its available pane slots.
struct AgentRowSearch {
    private let text: String
    private let label: Bool

    @MainActor init(_ field: NSSearchField) {
        let bounded = String(field.stringValue.unicodeScalars.prefix(128))
        if field.stringValue != bounded { field.stringValue = bounded }
        text = bounded.trimmingCharacters(in: .whitespacesAndNewlines)
        label = !text.isEmpty && text.range(of: #"(?:^| · )(?:Pane|Terminal) [0-9]+(?: · |$)"#,
                                             options: [.regularExpression, .caseInsensitive]) != nil
    }

    func matches(target: String, other: String...) -> Bool {
        if text.isEmpty { return true }
        if label { return " · \(target) · ".localizedCaseInsensitiveContains(" · \(text) · ") }
        return target.localizedCaseInsensitiveContains(text) || other.contains { $0.localizedCaseInsensitiveContains(text) }
    }
}

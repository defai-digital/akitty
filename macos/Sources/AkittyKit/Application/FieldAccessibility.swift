import AppKit

extension NSTextField {
    /// The AppKit accessibility tree can expose the field's cell in place
    /// of its control, including while the shared field editor has focus.
    func setSpokenName(_ name: String) {
        setAccessibilityLabel(name)
        cell?.setAccessibilityLabel(name)
    }
}

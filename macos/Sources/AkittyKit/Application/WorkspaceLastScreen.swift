import AppKit

/// A disconnected pane only has its last visible grid. Keep this selectable
/// view separate from the live terminal, whose selection belongs to the PTY.
@MainActor enum WorkspaceLastScreen {
    static let byteLimit = 256 * 1024

    static func visibleText(_ lines: [String]) -> (text: String, truncated: Bool) {
        var text = "", remaining = byteLimit
        for (index, row) in lines.enumerated() {
            if index > 0 {
                guard remaining > 0 else { return (text, true) }
                text.append("\n"); remaining -= 1
            }
            let size = row.utf8.count
            guard size <= remaining else {
                for character in row {
                    let bytes = character.utf8.count
                    if bytes > remaining { break }
                    text.append(character); remaining -= bytes
                }
                return (text, true)
            }
            text.append(row); remaining -= size
        }
        return (text, false)
    }

    static func present(in window: NSWindow, target: WorkspaceTarget, pane: UInt32,
                        lines: [String], pasteboard: NSPasteboard = .general) {
        guard window.attachedSheet == nil, !lines.isEmpty else { return }
        let content = visibleText(lines)
        let alert = NSAlert(), scope = target.host == nil ? "Local" : "SSH"
        alert.messageText = "Last Screen · \(scope) · \(target.title) · Pane \(pane)"
        alert.informativeText = "Disconnected. Only the last visible rows are available. Wrapped rows appear on separate lines."
            + (content.truncated ? " Text was shortened to fit 256 KiB." : "")
        alert.addButton(withTitle: "Done")
        let copy = alert.addButton(withTitle: content.truncated ? "Copy Shown Text" : "Copy All")
        copy.isEnabled = !content.text.isEmpty

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 440, height: 240))
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true; scroll.borderType = .bezelBorder
        let field = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        field.isEditable = false; field.isSelectable = true; field.isRichText = false
        field.importsGraphics = false; field.allowsUndo = false
        field.isAutomaticLinkDetectionEnabled = false; field.isAutomaticDataDetectionEnabled = false
        field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.isHorizontallyResizable = true; field.isVerticallyResizable = true
        field.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        field.textContainer?.widthTracksTextView = false
        field.textContainer?.containerSize = field.maxSize
        field.setAccessibilityIdentifier("workspace-last-screen-content")
        field.setAccessibilityLabel("Last visible rows, read only")
        field.string = content.text
        scroll.documentView = field
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { result in
            guard result == .alertSecondButtonReturn, !content.text.isEmpty else { return }
            pasteboard.clearContents()
            pasteboard.setString(content.text, forType: .string)
        }
    }
}

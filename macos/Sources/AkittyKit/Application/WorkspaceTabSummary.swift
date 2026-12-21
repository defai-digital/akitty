import AppKit

/// Only host state belongs here. Program reports have a separate activity mark.
struct WorkspaceTabSummary: Equatable {
    struct Pane {
        let number: UInt32
        let state: WorkspaceDisplayState
        let pending: Int
    }
    enum Mark: Equatable {
        case pending(Int)
        case disconnected, failed, stale, exited

        var symbol: String? {
            switch self {
            case .pending: nil
            case .disconnected: "bolt.slash.circle"
            case .failed: "exclamationmark.triangle"
            case .stale: "clock"
            case .exited: "stop.circle"
            }
        }
    }

    let mark: Mark
    let detail: String

    init?(_ panes: [Pane]) {
        // The writer is shared. No review count survives the loss of that writer.
        if panes.contains(where: { $0.state == .disconnected }) {
            mark = .disconnected
            detail = "Workspace disconnected. Input unavailable."
            return
        }
        let count = panes.reduce(0) { $0 + $1.pending }
        if count > 0 { mark = .pending(count) }
        else if panes.contains(where: { $0.state == .failed }) { mark = .failed }
        else if panes.contains(where: { $0.state == .stale }) { mark = .stale }
        else if panes.contains(where: { $0.state == .exited }) { mark = .exited }
        else { return nil }

        detail = panes.compactMap { pane in
            var notes = [String]()
            if pane.pending > 0 {
                notes.append(pane.pending == 1 ? "1 pending review" : "\(pane.pending) pending reviews")
            }
            switch pane.state {
            case .failed, .stale, .exited: notes.append(pane.state.label.lowercased())
            default: break
            }
            guard !notes.isEmpty else { return nil }
            return "Pane \(pane.number), " + notes.joined(separator: ", ")
        }.joined(separator: ". ")
    }
}

/// The tab itself owns the action, help text and accessibility label.
@MainActor final class WorkspaceTabMark: NSView {
    var mark: WorkspaceTabSummary.Mark? {
        didSet {
            guard oldValue != mark else { return }
            isHidden = mark == nil
            symbol = mark?.symbol.flatMap { TabStatusSymbol.image($0) }
            needsDisplay = true
        }
    }
    private var symbol: NSImage?
    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        if bounds.width < 16 {
            NSColor.labelColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - 3, y: bounds.midY - 3, width: 6, height: 6)).fill()
        } else if case let .pending(count) = mark {
            NSColor.labelColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
            let text = NSAttributedString(string: String(count), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor.textBackgroundColor
            ])
            let size = text.size()
            text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
        } else if let symbol {
            // A half-point offset blurs odd-sized symbols at 1×.
            let size = symbol.size
            let origin = NSPoint(x: (bounds.midX - size.width / 2).rounded(), y: (bounds.midY - size.height / 2).rounded())
            symbol.draw(in: NSRect(origin: origin, size: size))
        }
    }
}

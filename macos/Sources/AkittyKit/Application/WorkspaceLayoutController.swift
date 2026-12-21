import AppKit

/// Coalesce focus, tab order and divider changes. A structural edit first
/// sends the current layout on the same queue, so an older save can never
/// replace a newly committed set of panes.
@MainActor final class WorkspaceLayoutController {
    private weak var window: TerminalWindow?
    private let attachment: WorkspaceAttachment
    private var lastSaved: WorkspaceLayout
    private(set) var windowSize: WorkspaceLayout.WindowSize?
    private var pending = false
    private var saving = false
    private var finishing = false
    private(set) var editing = false

    init(window: TerminalWindow, attachment: WorkspaceAttachment, layout: WorkspaceLayout) {
        self.window = window
        self.attachment = attachment
        self.lastSaved = layout
        windowSize = layout.windowSize
    }

    func resized(to size: NSSize) {
        guard attachment.supportsWindowSize, !finishing,
              let width = Int(exactly: size.width.rounded()), let height = Int(exactly: size.height.rounded()) else { return }
        let next = WorkspaceLayout.WindowSize(width: width, height: height)
        guard next.isValid, next != windowSize else { return }
        windowSize = next
        changed()
    }

    func changed() {
        guard !pending, !finishing, !editing, !saving else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.save() }
    }

    private func save() {
        pending = false
        guard !finishing, !editing, !saving, let window,
              window.active?.session.workspaceDisconnected == false,
              let layout = window.workspaceLayout(), layout != lastSaved else { return }
        saving = true
        attachment.changes.async { [weak self, attachment] in
            let result = Result { try attachment.save(layout) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.saving = false
                if self.finishing { return }
                switch result {
                case .success:
                    self.lastSaved = layout
                    self.changed()
                case .failure(let error):
                    self.window?.active?.show(error)
                    // A resize or focus edit may have arrived while saving.
                    // Only schedule that newer geometry, never the refused save.
                    if let latest = self.window?.workspaceLayout(), latest != layout { self.changed() }
                }
            }
        }
    }

    func edit<Value: Sendable>(_ change: @escaping @Sendable (WorkspaceAttachment, WorkspaceLayout) throws -> Value,
                               apply: @escaping @MainActor (TerminalWindow, Value, WorkspaceLayout) throws -> Void) {
        guard let window, !editing, !finishing, let layout = window.workspaceLayout(),
              window.active?.session.workspaceDisconnected == false else { return }
        editing = true
        window.refreshWorkspaceBar()
        attachment.changes.async { [weak self, attachment] in
            let result = Result { try change(attachment, layout) }
            DispatchQueue.main.async {
                guard let self, let window = self.window, !self.finishing else { return }
                defer { self.editing = false; window.refreshWorkspaceBar(); self.changed() }
                do {
                    let value = try result.get()
                    do { try apply(window, value, layout) }
                    catch {
                        // The daemon has committed the edit. Do not create a
                        // replacement shell or allow input into a partial view.
                        attachment.disconnect()
                        throw error
                    }
                } catch { window.active?.show(error) }
            }
        }
    }

    func detach() {
        guard !finishing else { return }
        finishing = true
        // A just-created pane can be waiting on the main queue before it has
        // a view to release it. The daemon owns any committed structural edit.
        if editing { attachment.disconnect(); return }
        guard let layout = window?.workspaceLayout(), saving || layout != lastSaved else { return }
        attachment.finish(with: layout)
    }
}

import Foundation

/// Serialize user edits, confirmed End and expiry against the latest commit.
/// A detach retains the label. No file or directory is created on first launch.
@MainActor final class PaneLabelStorage {
    enum Change: Sendable {
        case load
        case set(WorkspacePaneLabels.Key, String)
        case end(WorkspacePaneLabels.Key, entireWorkspace: Bool)
        case clear

        var isEdit: Bool { if case .load = self { return false }; return true }
    }

    private let files: PrivateMetadataFiles
    private let writes = DispatchGroup()
    private var pending = 0
    private var writeFailures = 0
    private(set) var writing = false
    var busy: Bool { pending != 0 }
    private(set) var warning: String?

    init(files: PrivateMetadataFiles) { self.files = files }

    convenience init(directory: URL) {
        self.init(files: PrivateMetadataFiles(directory: directory, kind: .paneLabels, byteLimit: SavedPaneLabels.byteLimit))
    }

    func apply(_ change: Change, completion: @escaping @MainActor (Result<SavedPaneLabels, Error>) -> Void) {
        guard pending < 64 else {
            completion(.failure(AkittyError.core("Too many pending changes to saved pane labels. Try again.")))
            return
        }
        pending += 1
        if change.isEdit { writing = true }
        writes.enter()
        files.queue.async { [files, writes] in
            let result = Result { try Self.commit(change, files: files) }
            DispatchQueue.main.async { [self] in
                pending -= 1
                if pending == 0 { writing = false }
                if case .failure(let error) = result {
                    if change.isEdit { writeFailures += 1 }
                    warning = error.localizedDescription
                } else { warning = nil }
                writes.leave()
                completion(result)
            }
        }
    }

    /// Ordinary quit drains admitted edits without blocking the main actor.
    func finish(timeout: TimeInterval = 2, then completion: @escaping @MainActor (Bool) -> Void) {
        guard writing else { completion(true); return }
        let failures = writeFailures
        DispatchQueue.global(qos: .userInitiated).async { [writes] in
            let drained = writes.wait(timeout: .now() + timeout) == .success
            DispatchQueue.main.async { [self] in
                completion(drained && !writing && writeFailures == failures)
            }
        }
    }

    private nonisolated static func commit(_ change: Change, files: PrivateMetadataFiles) throws -> SavedPaneLabels {
        if case .clear = change {
            try files.deleteSnapshot()
            return SavedPaneLabels()
        }
        let data = try files.readSnapshot()
        let now = Date()
        let previous = try data.map { try SavedPaneLabels.decode($0, now: now) } ?? SavedPaneLabels()
        var updated = previous
        updated.prune(at: now)
        switch change {
        case .load, .clear: break
        case .set(let key, let value): try updated.set(value, for: key, now: now)
        case .end(let key, let entire):
            if entire { updated.removeWorkspace(key) }
            else { try updated.set("", for: key, now: now) }
        }
        if updated != previous {
            if updated.count == 0 { try files.deleteSnapshot() }
            else { try files.writeSnapshot(updated.encoded(), creating: data == nil) }
        }
        return updated
    }
}

import Foundation

/// Local preferences hold only fingerprints of explicitly approved hook requests.
@MainActor struct SavedAgentApprovals {
    static let changed = Notification.Name("AkittySavedAgentApprovalsChanged")
    static let limit = 256
    private static let key = "savedAgentApprovals.v1"
    let defaults: UserDefaults

    private var entries: [String] {
        guard let entries = defaults.stringArray(forKey: Self.key), entries.count <= Self.limit else { return [] }
        return entries
    }
    var count: Int { entries.count }
    func contains(_ fingerprint: String) -> Bool { entries.contains(fingerprint) }

    func save(_ fingerprint: String) throws {
        let entries = entries
        if entries.contains(fingerprint) { return }
        guard entries.count < Self.limit else {
            throw AkittyError.core("Saved Bash approvals are full. Clear them in Settings → Agents.")
        }
        defaults.set(entries + [fingerprint], forKey: Self.key)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func clear() {
        defaults.removeObject(forKey: Self.key)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
}

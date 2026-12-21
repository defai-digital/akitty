import CryptoKit
import Foundation

/// Only user-written labels survive quit. The digest is a lookup key, never an
/// identity assertion. Reusing a pane number on a new daemon cannot match it.
struct SavedPaneLabels: Sendable, Equatable {
    typealias Key = WorkspacePaneLabels.Key
    static let byteLimit = 128 * 1024
    static let retention: TimeInterval = 30 * 86_400

    private struct Address: Hashable, Codable {
        let group: Data
        let pane: UInt32

        init(_ key: Key) {
            // Validated hosts, workspace names and lifetime IDs cannot contain
            // NUL. Empty host is reserved for the local backend.
            let identity = [key.host ?? "", key.name, key.workspaceID].joined(separator: "\0")
            group = Data(SHA256.hash(data: Data(identity.utf8)))
            pane = key.pane
        }
    }
    private struct Entry: Codable, Equatable {
        let address: Address
        let label: String
        let expires: Date
    }
    private struct Snapshot: Codable {
        let version: Int
        let entries: [Entry]
    }

    private var entries: [Address: Entry] = [:]
    var count: Int { entries.count }
    var nextExpiry: Date? { entries.values.map(\.expires).min() }

    func label(for key: Key, now: Date = Date()) -> String? {
        guard !entries.isEmpty, let entry = entries[Address(key)], now < entry.expires else { return nil }
        return entry.label
    }

    mutating func prune(at now: Date) {
        entries = entries.filter { now < $0.value.expires }
    }

    mutating func set(_ text: String, for key: Key, now: Date) throws {
        prune(at: now)
        let address = Address(key)
        guard let label = try WorkspacePaneLabels.validated(text) else { entries[address] = nil; return }
        guard entries.count < WorkspacePaneLabels.limit || entries[address] != nil else {
            throw AkittyError.core("All saved labels are in use. Uncheck Remember or clear a saved label.")
        }
        entries[address] = Entry(address: address, label: label, expires: now.addingTimeInterval(Self.retention))
    }

    mutating func removeWorkspace(_ key: Key) {
        let group = Address(key).group
        entries = entries.filter { $0.key.group != group }
    }

    func encoded() throws -> Data {
        let ordered = entries.values.sorted { a, b in
            let x = a.address, y = b.address
            return x.group == y.group ? x.pane < y.pane : x.group.lexicographicallyPrecedes(y.group)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Snapshot(version: 1, entries: ordered))
    }

    static func decode(_ data: Data, now: Date) throws -> Self {
        let invalid = AkittyError.core("Cannot use the saved pane labels. Clear the saved labels to start again.")
        guard data.count <= byteLimit, let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.version == 1, snapshot.entries.count <= WorkspacePaneLabels.limit else { throw invalid }
        var result = Self()
        let latestExpiry = now.addingTimeInterval(retention + 300)
        for entry in snapshot.entries {
            guard entry.address.group.count == 32, entry.address.pane > 0,
                  entry.expires.timeIntervalSince(latestExpiry) <= 0,
                  (try? WorkspacePaneLabels.validated(entry.label)) == entry.label,
                  result.entries.updateValue(entry, forKey: entry.address) == nil else { throw invalid }
        }
        return result
    }
}

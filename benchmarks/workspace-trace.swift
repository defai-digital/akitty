import Foundation

/// Exactly one marker is in flight. Only the first observed revision with
/// that marker can provide a presentation. A later line cannot stand in for it.
struct WorkspaceTrace {
    let sequence: Int
    let base: UInt64
    let start: Double
    private(set) var target: UInt64?
    private(set) var produced: Double?
    private(set) var observed: Double?
    private(set) var presented: Double?
    private(set) var frame: UInt64?
    private(set) var invalidPresentations = 0
    private(set) var frameLimitExceeded = false

    // A cursor redraw can submit the same snapshot again. Match all stages
    // to the drawable we actually saw, regardless of callback order.
    private struct Stages {
        var draw: Double?
        var commit: Double?
        var gpu: Double?
        var presentationReceived = false
    }
    private var frames: [UInt64: Stages] = [:]
    private var selected: Stages? { frame.flatMap { frames[$0] } }
    var drawn: Double? { selected?.draw }
    var committed: Double? { selected?.commit }
    var gpu: Double? { selected?.gpu }
    var frameCount: Int { frames.count }
    var firstDrawFrame: UInt64? { first(\.draw) }
    var firstGPUFrame: UInt64? { first(\.gpu) }

    private func first(_ key: KeyPath<Stages, Double?>) -> UInt64? {
        frames.compactMap { id, stages in stages[keyPath: key].map { ($0, id) } }.min(by: <)?.1
    }

    var complete: Bool {
        // The completion callback can run after the display timestamp.
        guard !frameLimitExceeded, let drawn, let committed, let gpu, let presented else { return false }
        guard drawn <= committed && committed <= gpu && committed <= presented else { return false }
        // Submissions are synchronous on the main actor. Their callbacks
        // can arrive in a different order. An earlier display timestamp
        // is still possible for every frame submitted by this time.
        return frames.values.allSatisfy { stages in
            guard let submission = stages.commit, submission <= presented else { return true }
            return stages.presentationReceived && stages.gpu != nil
        }
    }

    init(sequence: Int, base: UInt64, start: Double) {
        self.sequence = sequence; self.base = base; self.start = start
    }

    mutating func snapshot(revision: UInt64, text: String, time: Double) {
        guard target == nil, revision > base, time.isFinite, start > 0 else { return }
        let prefix = String(format: "WS%03d:", sequence)
        guard text.hasPrefix(prefix) else { return }
        let stamp = text.utf8.dropFirst(prefix.utf8.count).prefix(21)
        guard stamp.count == 21, stamp.last == 33, stamp.dropLast().allSatisfy({ (48...57).contains($0) }),
              let ns = UInt64(String(decoding: stamp.dropLast(), as: UTF8.self)) else { return }
        let output = Double(ns) / 1e9
        guard output >= start, output <= time else { return }
        target = revision; produced = output; observed = time
    }

    private mutating func record(_ field: WritableKeyPath<Stages, Double?>, revision: UInt64, frame: UInt64, time: Double) {
        guard revision == target, let produced, time.isFinite, time >= produced else { return }
        guard frames[frame] != nil || frames.count < 32 else { frameLimitExceeded = true; return }
        let first = min(frames[frame]?[keyPath: field] ?? time, time)
        frames[frame, default: Stages()][keyPath: field] = first
    }

    mutating func draw(revision: UInt64, frame: UInt64, time: Double) {
        record(\.draw, revision: revision, frame: frame, time: time)
    }

    mutating func commit(revision: UInt64, frame: UInt64, time: Double) {
        record(\.commit, revision: revision, frame: frame, time: time)
    }

    mutating func completed(revision: UInt64, frame: UInt64, time: Double) {
        record(\.gpu, revision: revision, frame: frame, time: time)
    }

    mutating func presentation(revision: UInt64, frame: UInt64, time: Double) {
        guard revision == target, let produced else { return }
        frames[frame]?.presentationReceived = true
        guard time.isFinite, time >= produced else { invalidPresentations += 1; return }
        if presented == nil || time < presented! { presented = time; self.frame = frame }
    }

    var outputMS: Double? {
        guard let presented, let produced else { return nil }
        return (presented - produced) * 1000
    }
    var dispatchMS: Double? { presented.map { ($0 - start) * 1000 } }

    static func percentiles(_ values: [Double], expected: Int) -> [String: Double] {
        guard !values.isEmpty, values.count == expected, values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return [:] }
        let sorted = values.sorted()
        var result: [String: Double] = [:]
        for p in [50, 95, 99] {
            result["p\(p)"] = sorted[(sorted.count * p + 99) / 100 - 1]
        }
        return result
    }
}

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
    private(set) var gpu: Double?
    private(set) var presented: Double?
    private(set) var frame: UInt64?
    private(set) var invalidPresentations = 0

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

    mutating func completed(revision: UInt64, time: Double) {
        guard revision == target, let produced, time.isFinite, time >= produced else { return }
        gpu = min(gpu ?? time, time)
    }

    mutating func presentation(revision: UInt64, frame: UInt64, time: Double) {
        guard revision == target, let produced else { return }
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

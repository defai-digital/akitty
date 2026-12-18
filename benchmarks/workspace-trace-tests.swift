import Foundation

@main struct WorkspaceTraceTests {
    static func main() {
        var sample = WorkspaceTrace(sequence: 1, base: 7, start: 10)
        let text = "WS001:00000000010002000000!"
        for wrong in ["WS002:00000000010002000000!", "WS001:00000000010002000000", "prefix" + text,
                      "WS001:00000000000000000001!", "WS001:00000000100000000000!", "WS001:18446744073709551616!"] {
            sample.snapshot(revision: 8, text: wrong, time: 10.01)
            precondition(sample.target == nil)
        }
        sample.snapshot(revision: 7, text: text, time: 10.01)
        precondition(sample.target == nil)
        sample.snapshot(revision: 8, text: text + "\n", time: 10.01)
        precondition(sample.target == 8)
        sample.snapshot(revision: 9, text: text, time: 10.012)
        sample.completed(revision: 8, time: 10.014)
        precondition(sample.gpu != nil && sample.presented == nil)
        sample.presentation(revision: 8, frame: 1, time: 0)
        sample.presentation(revision: 8, frame: 2, time: .nan)
        sample.presentation(revision: 8, frame: 3, time: 10.001)
        sample.presentation(revision: 9, frame: 4, time: 10.016)
        precondition(sample.invalidPresentations == 3 && sample.outputMS == nil)
        sample.presentation(revision: 8, frame: 5, time: 10.04)
        sample.presentation(revision: 8, frame: 6, time: 10.025)
        precondition(sample.frame == 6 && abs(sample.outputMS! - 23) < 0.0001)
        precondition(abs(sample.dispatchMS! - 25) < 0.0001)
        precondition(WorkspaceTrace.percentiles([], expected: 0).isEmpty)
        precondition(WorkspaceTrace.percentiles([1, 2], expected: 3).isEmpty)
        precondition(WorkspaceTrace.percentiles([1, .nan], expected: 2).isEmpty)
        precondition(WorkspaceTrace.percentiles([1, 300], expected: 2)["p95"] == 300)
        precondition(WorkspaceTrace.percentiles((1...100).reversed().map(Double.init), expected: 100) == ["p50": 50, "p95": 95, "p99": 99])
        print("Workspace output and presentation correlation passed")
    }
}

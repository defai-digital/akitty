import Foundation

@main struct WorkspaceTraceTests {
    @MainActor static func main() async {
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
        precondition(sample.target == 8)

        sample.draw(revision: 8, frame: 5, time: 10.003)
        sample.draw(revision: 8, frame: 6, time: 10.004)
        sample.commit(revision: 8, frame: 5, time: 10.005)
        sample.commit(revision: 8, frame: 6, time: 10.006)
        sample.completed(revision: 8, frame: 5, time: 10.014)
        precondition(sample.gpu == nil && sample.drawn == nil && sample.committed == nil && sample.presented == nil)
        sample.completed(revision: 9, frame: 6, time: 10.015)
        sample.completed(revision: 8, frame: 6, time: .nan)
        sample.presentation(revision: 8, frame: 1, time: 0)
        sample.presentation(revision: 8, frame: 2, time: .nan)
        sample.presentation(revision: 8, frame: 3, time: 10.001)
        sample.presentation(revision: 9, frame: 4, time: 10.016)
        precondition(sample.invalidPresentations == 3 && sample.outputMS == nil && sample.dispatchMS == nil)
        precondition(sample.gpu == nil && sample.drawn == nil && sample.committed == nil)

        sample.presentation(revision: 8, frame: 5, time: 10.04)
        precondition(sample.frame == 5 && sample.gpu == 10.014 && sample.drawn == 10.003 && sample.committed == 10.005)
        // Frame 6 was submitted before this timestamp. A late callback
        // can still put it on the display before frame 5.
        precondition(!sample.complete && sample.frameCount == 2)
        var dropped = sample
        dropped.completed(revision: 8, frame: 6, time: 10.02)
        precondition(!dropped.complete)
        dropped.presentation(revision: 8, frame: 6, time: 0)
        precondition(dropped.complete && dropped.frame == 5 && dropped.invalidPresentations == 4)
        sample.presentation(revision: 8, frame: 6, time: 10.025)
        precondition(!sample.complete)
        precondition(sample.frame == 6 && sample.gpu == nil && sample.drawn == 10.004 && sample.committed == 10.006)
        precondition(abs(sample.outputMS! - 23) < 0.0001)
        precondition(abs(sample.dispatchMS! - 25) < 0.0001)
        sample.presentation(revision: 8, frame: 7, time: 10.05)
        precondition(sample.frame == 6 && sample.drawn == 10.004)

        sample.completed(revision: 8, frame: 6, time: 10.03)
        precondition(sample.complete && sample.firstGPUFrame == 5 && sample.firstDrawFrame == 5)
        precondition(sample.gpu == 10.03 && sample.drawn == 10.004 && sample.committed == 10.006)
        precondition(abs(sample.outputMS! - 23) < 0.0001 && abs(sample.dispatchMS! - 25) < 0.0001)

        var overflow = sample
        for id in 7...36 { overflow.draw(revision: 8, frame: UInt64(id), time: 10.05) }
        precondition(overflow.complete && overflow.frameCount == 32)
        overflow.draw(revision: 8, frame: 37, time: 10.06)
        precondition(!overflow.complete && overflow.frameLimitExceeded && overflow.frameCount == 32)
        var reordered = sample
        reordered.commit(revision: 8, frame: 6, time: 10.003)
        precondition(!reordered.complete)
        var later = sample
        later.draw(revision: 8, frame: 7, time: 10.021)
        later.commit(revision: 8, frame: 7, time: 10.033)
        precondition(later.complete)
        precondition(WorkspaceTrace.percentiles([], expected: 0).isEmpty)
        precondition(WorkspaceTrace.percentiles([1, 2], expected: 3).isEmpty)
        precondition(WorkspaceTrace.percentiles([1, .nan], expected: 2).isEmpty)
        precondition(WorkspaceTrace.percentiles([1, 300], expected: 2)["p95"] == 300)
        precondition(WorkspaceTrace.percentiles((1...100).reversed().map(Double.init), expected: 100) == ["p50": 50, "p95": 95, "p99": 99])
        await checkDelayedExit()
        print("Workspace output and presentation correlation passed")
    }

    @MainActor private static func checkDelayedExit() async {
        let original = "producer 2 of 8: proc_pidinfo returned 0 of 96 bytes (errno 3)"
        var checks = 0
        let delayed = await workspaceProducerFailure(original) {
            checks += 1
            return checks < 3 ? nil : (7, "client exited with status 28")
        }
        precondition(checks == 3)
        precondition(delayed == original + ". Separate observation in pane 7: client exited with status 28")
        let late = "WS_LATE 97 500000 215000000"
        let detail = workspaceClientFailure(code: 28, lines: [late])
        precondition(detail == "client exited with status 28 (late finish at tick 97, wake +500000 ns, finish +215000000 ns)")
        let generic = "client exited with status 28 (late finish)"
        for newer in ["WS_LATE unrelated text", "WS_LATE 0 20 123456789", "WS_LATE 97 200 99999999",
                      "WS_LATE 97 110000000 210000000", "WS_LATE 97 50 220000000 extra"] {
            precondition(workspaceClientFailure(code: 28, lines: [late, newer]) == generic)
        }
        let wake = "WS_LATE 1400 100000000 100000000"
        precondition(workspaceClientFailure(code: 27, lines: [wake]) ==
                     "client exited with status 27 (late wake at tick 1400, wake +100000000 ns, finish +100000000 ns)")
        for invalid in ["WS_LATE", "WS_LATE 1401 100000000 150000000", "WS_LATE 97 200000000 100000000", late] {
            precondition(workspaceClientFailure(code: 27, lines: [wake, invalid]) == "client exited with status 27 (late wake)")
        }
        let final = await workspaceProducerFailure(original, until: .now) { (3, "client exited with status 42") }
        precondition(final == original + ". Separate observation in pane 3: client exited with status 42")
        precondition(workspaceClientFailure(code: 42, lines: [late]) == "client exited with status 42")
        let noStatus = await workspaceProducerFailure(original) {
            (1, workspaceClientFailure(code: nil, lines: [late]))
        }
        precondition(noStatus == original + ". Separate observation in pane 1: client exited without a status")
        let unknown = await workspaceProducerFailure(original) { nil }
        precondition(unknown == original)
        let cancelled = Task { @MainActor in
            await workspaceProducerFailure(original) { preconditionFailure("cancelled probe read a view") }
        }
        cancelled.cancel()
        let result = await cancelled.value
        precondition(result == original)
        let interrupted = Task { @MainActor in
            var reads = 0
            let text = await workspaceProducerFailure(original) {
                reads += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return nil
            }
            precondition(reads == 1 && text == original)
        }
        await interrupted.value
    }
}

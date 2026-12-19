import Foundation

extension Process {
    static func forBackgroundLaunch() -> Process {
        let process = Process()
        // A worker may never run its launch thread's run loop. Foundation
        // can then retain the process and its streams for a pending exit
        // notification. Callers already handle EOF, status and cancellation.
        process.terminationHandler = { _ in }
        return process
    }
}

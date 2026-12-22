import AppKit
import CryptoKit
import Darwin
@testable import AkittyKit

/// Measure hidden, fully attached terminal views without taking keyboard
/// focus or keeping a display link alive in a never-shown window.
@MainActor final class WorkspaceResourceProbe {
    private typealias Resources = WorkspacePipelineProbe.Resources
    private let env = ProcessInfo.processInfo.environment
    private let warmup = 10
    private var snapshots = 0
    private var processes: [Int32: (start: UInt64, cpu: Double)] = [:]

    // The producer and host have separate clocks. Report only its own
    // numeric offsets, never forward arbitrary screen contents to the log.
    private func clientFailure(_ snapshot: Snapshot) -> String {
        guard let code = snapshot.exit_code else { return "client exited without a status" }
        let status = "client exited with status \(code)"
        guard code == 27 || code == 28 else { return status }
        let reason = code == 27 ? "late wake" : "late finish"
        for line in snapshot.lines.reversed() where line.hasPrefix("WS_LATE ") {
            let fields = line.split(separator: " ")
            if fields.count == 4, let tick = UInt32(fields[1]), (1...1400).contains(tick),
               let wake = UInt64(fields[2]), let finish = UInt64(fields[3]),
               finish >= wake, finish >= 100_000_000, (wake >= 100_000_000) == (code == 27) {
                return "\(status) (\(reason) at tick \(tick), wake +\(wake) ns, finish +\(finish) ns)"
            }
        }
        return "\(status) (\(reason))"
    }

    /// Attribute the probe's direct children and the daemon's synthetic
    /// terminal clients separately. Neither can silently change the workload.
    private func children(of parent: Int32, executable: URL, expected: Int) throws -> [Int32] {
        var pids = [Int32](repeating: 0, count: 96)
        let count = pids.withUnsafeMutableBytes { proc_listchildpids(parent, $0.baseAddress, Int32($0.count)) }
        guard count == expected, count > 0, count < pids.count else {
            throw AkittyError.core("expected \(expected) \(executable.lastPathComponent) children, found \(count)")
        }
        let expectedPath = executable.resolvingSymlinksInPath()
        let result = pids.prefix(Int(count)).sorted()
        for pid in result {
            var path = [CChar](repeating: 0, count: 4096)
            let used = path.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
            guard used > 0, used < path.count, path[Int(used)] == 0,
                  URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath() == expectedPath else {
                throw AkittyError.core("unexpected child process in the workspace measurement")
            }
        }
        return result
    }

    private func totals(_ role: String, _ pids: [Int32]) throws -> [String: Any] {
        var cpu = 0.0, rss: UInt64 = 0, footprint: UInt64 = 0
        for (index, pid) in pids.enumerated() {
            // Child PIDs are sorted independently of the pane order.
            func failure(_ reason: String) -> AkittyError {
                .core("\(role) \(index + 1) of \(pids.count): \(reason)")
            }
            let sample: Resources
            do { sample = try Resources(pid: pid) }
            catch { throw failure(error.localizedDescription) }
            // The kernel writes the structure selected by the flavor.
            var usage = rusage_info_v2()
            let status = withUnsafeMutablePointer(to: &usage) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            guard status == 0 else { throw failure("proc_pid_rusage failed (errno \(errno))") }
            guard usage.ri_phys_footprint > 0 else { throw failure("missing physical footprint") }
            guard usage.ri_proc_start_abstime > 0 else { throw failure("missing process start time") }
            if let previous = processes[pid] {
                guard previous.start == usage.ri_proc_start_abstime else { throw failure("process start time changed") }
                guard previous.cpu <= sample.cpu else { throw failure("CPU counter decreased") }
            }
            processes[pid] = (usage.ri_proc_start_abstime, sample.cpu)
            footprint += usage.ri_phys_footprint
            cpu += sample.cpu
            rss += sample.rss
        }
        return ["cpu_seconds": cpu, "rss_bytes": rss, "footprint_bytes": footprint]
    }

    private func measure(_ views: [TerminalView], daemon: Int32, relays: [Int32], producers: [Int32],
                         seconds: Int, active: Bool, rows: inout [[String: Any]]) async throws {
        var last = views.map { $0.snapshot?.revision ?? 0 }
        let start = ContinuousClock.now
        // N intervals need N+1 cumulative endpoints, including time zero.
        for i in 0...seconds {
            if i > 0 { try await Task.sleep(until: start + .seconds(i), clock: .continuous) }
            let span = start.duration(to: .now).components
            let elapsed = Double(span.seconds) + Double(span.attoseconds) * 1e-18
            func failure(_ reason: String, pane: Int? = nil) -> AkittyError {
                let phase = active ? "active" : "idle"
                let location = pane.map { ", pane \($0 + 1)" } ?? ""
                return .core("\(phase) sample \(i) at \(String(format: "%.3f", elapsed)) s\(location): \(reason)")
            }
            guard abs(elapsed - Double(i)) <= 0.5 else { throw failure("missed sampling interval by over 0.5 s") }
            for (index, view) in views.enumerated() {
                guard view.isHidden else { throw failure("pane is visible", pane: index) }
                guard let window = view.window else { throw failure("missing window", pane: index) }
                guard !window.isVisible else { throw failure("window is visible", pane: index) }
                guard !view.pollsAtDisplayRate else { throw failure("display timer running", pane: index) }
                guard !view.session.workspaceDisconnected else { throw failure("disconnected", pane: index) }
                guard let snapshot = view.snapshot else { throw failure("missing snapshot", pane: index) }
                guard !snapshot.exited else { throw failure(clientFailure(snapshot), pane: index) }
            }
            let current = views.map { $0.snapshot?.revision ?? 0 }
            let advancing = zip(last, current).count { $0 < $1 }
            if !active || i == 0, let index = current.indices.first(where: { current[$0] != last[$0] }) {
                throw failure("unexpected output", pane: index)
            }
            if active, i > 0, advancing != views.count {
                throw failure("no fresh output", pane: current.indices.first { current[$0] <= last[$0] })
            }
            do {
                rows.append(["seconds": elapsed, "advancing": advancing, "snapshots": snapshots,
                             "host": try totals("host", [getpid()]), "daemon": try totals("daemon", [daemon]),
                             "relays": try totals("relay", relays), "producers": try totals("producer", producers)])
            } catch { throw failure(error.localizedDescription) }
            last = current
        }
    }

    func run() async throws {
        guard let bin = Bundle.main.executableURL?.deletingLastPathComponent(),
              let daemon = Int32(env["AKITTY_NATIVE_PROBE_DAEMON"] ?? ""), daemon > 1,
              let root = env["AKITTY_WORKSPACE_DIR"], let output = env["AKITTY_NATIVE_PROBE_OUTPUT"],
              let seconds = Int(env["AKITTY_NATIVE_PROBE_SAMPLES"] ?? ""), (3...100).contains(seconds),
              let panes = Int(env["AKITTY_NATIVE_PROBE_PANES"] ?? ""), [1, 8, 32].contains(panes),
              let group = Int(env["AKITTY_NATIVE_PROBE_GROUP"] ?? ""), [1, 8].contains(group), group <= panes else {
            throw AkittyError.core("invalid background workspace workload")
        }
        let suite = "akitty.workspace-resources.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw AkittyError.core("cannot isolate settings") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let frame = NSRect(x: 0, y: 0, width: 800, height: 420)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.isRestorable = false
        var views: [TerminalView] = [], writers: [TerminalSession] = []
        defer { views.forEach { $0.onNativeFrameEvent = nil; $0.shutdown() }; window.close() }
        var preferences = TerminalPreferences()
        preferences.shellIntegration = false; preferences.folderHistory = false
        preferences.fontName = "Menlo"; preferences.fontSize = 13; preferences.scrollback = 512
        preferences.audibleBell = false; preferences.errorSound = false
        for index in 0..<(panes / group) {
            let sessions = try await Task.detached {
                try WorkspacePipelineProbe.createGroup(index, count: group, root: root, bin: bin)
            }.value
            guard sessions.count == group else { throw AkittyError.core("incorrect pane count in hidden workspace") }
            writers.append(sessions[0])
            for session in sessions {
                let view = try TerminalView(headless: false, forceSoftware: false, forceShaderFailure: false,
                                            initial: preferences, defaults: defaults, workspaceSession: session)
                view.onNativeFrameEvent = { [weak self] event in
                    if case .snapshotStarted = event { self?.snapshots += 1 }
                }
                view.isHidden = true; view.frame = frame
                views.append(view); window.contentView?.addSubview(view)
            }
        }
        func wait(_ text: String) async throws {
            let deadline = ContinuousClock.now + .seconds(12)
            while true {
                for (index, view) in views.enumerated() {
                    if let snapshot = view.snapshot, snapshot.exited {
                        throw AkittyError.core("waiting for \(text), pane \(index + 1): \(clientFailure(snapshot))")
                    }
                }
                if views.allSatisfy({ $0.snapshot?.text.contains(text) == true }) { return }
                guard ContinuousClock.now < deadline else { throw AkittyError.core("missing background marker \(text)") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await wait("WS_READY")
        try await Task.sleep(for: .seconds(3))
        #if PROBE_HAS_UPDATES
        let streams = panes
        #else
        let streams = 0
        #endif
        #if PROBE_DIRECT_HINTS
        let direct = views.count { $0.hasDirectWorkspaceUpdates }
        guard direct == streams else { throw AkittyError.core("a local notification channel needed a relay") }
        #else
        let direct = 0
        #endif
        let expected = writers.count + streams - direct
        let helper = bin.appendingPathComponent("akitty-workspace")
        let producer = bin.appendingPathComponent("WorkspaceProducer")
        let relays = try children(of: getpid(), executable: helper, expected: expected)
        let producers = try children(of: daemon, executable: producer, expected: panes)
        var idle: [[String: Any]] = [], active: [[String: Any]] = []
        var complete = false
        defer {
            // Preserve collected endpoints on failure in a different file
            // and schema. Never admit an incomplete phase into a comparison.
            if !complete && (!idle.isEmpty || !active.isEmpty) {
                let partial: [String: Any] = ["scope": "incomplete-hidden-workspace-resources", "seconds": seconds,
                                              "panes": views.count, "idle": idle, "active": active]
                do {
                    try JSONSerialization.data(withJSONObject: partial, options: [.sortedKeys])
                        .write(to: URL(fileURLWithPath: output + ".incomplete"), options: .withoutOverwriting)
                } catch {
                    fputs("Could not save incomplete resource samples.\n", stderr)
                }
            }
        }
        try await measure(views, daemon: daemon, relays: relays, producers: producers, seconds: seconds, active: false, rows: &idle)
        // Fill the 512-line history before measuring steady output. Allow
        // a further two seconds after the measured interval for scheduling.
        let total = warmup + seconds + 2
        for view in views { view.send(String(format: "r%03d", total)) }
        try await Task.sleep(for: .seconds(warmup))
        try await wait("BG")
        guard views.allSatisfy({ $0.snapshot?.history == preferences.scrollback }) else {
            throw AkittyError.core("background workload did not fill scrollback during warmup")
        }
        try await measure(views, daemon: daemon, relays: relays, producers: producers, seconds: seconds, active: true, rows: &active)
        try await wait(String(format: "WS_DONE:%06d!", total * 80))
        guard try children(of: getpid(), executable: helper, expected: expected) == relays,
              try children(of: daemon, executable: producer, expected: panes) == producers,
              let first = views.first?.snapshot, first.cols > 32, first.rows > 2,
              views.allSatisfy({ $0.snapshot?.cols == first.cols && $0.snapshot?.rows == first.rows }) else {
            throw AkittyError.core("relay or grid changed during the background workload")
        }
        #if PROBE_HAS_UPDATES
        guard views.allSatisfy({ view in
            let counters = view.workspaceCounters
            return view.hasWorkspaceUpdateSource && counters.notifications > 0 && counters.snapshotReplies > 0 &&
                counters.snapshotFailures == 0 && counters.fallbackTransitions == 0 && counters.queueRejections == 0
        }) else { throw AkittyError.core("incomplete workspace notifications during background measurement") }
        #endif
        // Ask the synthetic clients to finish after measuring. Closing the
        // workspace first could conceal a nonzero producer exit.
        for view in views { view.send("!") }
        let deadline = ContinuousClock.now + .seconds(12)
        while let index = views.firstIndex(where: { $0.snapshot?.exited != true }) {
            guard ContinuousClock.now < deadline else {
                throw AkittyError.core("missing final client status for pane \(index + 1)")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        for (index, view) in views.enumerated() {
            guard let snapshot = view.snapshot else { throw AkittyError.core("missing final snapshot") }
            guard snapshot.exit_code == 0 else {
                throw AkittyError.core("stopping pane \(index + 1): \(clientFailure(snapshot))")
            }
        }
        for writer in writers {
            if let warning = try await Task.detached(operation: { try writer.endWorkspace() }).value {
                throw AkittyError.core(warning)
            }
        }
        func digest(_ name: String) throws -> String {
            SHA256.hash(data: try Data(contentsOf: bin.appendingPathComponent(name))).map { String(format: "%02x", $0) }.joined()
        }
        let report: [String: Any] = [
            "schema": 2, "scope": "hidden-workspace-resources", "seconds": seconds, "panes": views.count,
            "panes_per_workspace": group, "relays": relays.count, "notification_streams": streams,
            "direct_notifications": direct,
            "warmup_seconds": warmup, "lines_per_pane": total * 80, "grid": [first.cols, first.rows],
            "os": ProcessInfo.processInfo.operatingSystemVersionString, "probe_sha256": try digest("NativePipelineProbe"),
            "helper_sha256": try digest("akitty-workspace"), "producer_sha256": try digest("WorkspaceProducer"),
            "idle": idle, "active": active,
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
        complete = true
    }
}

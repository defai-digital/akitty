import AppKit
import CryptoKit
import Darwin
import QuartzCore
@testable import AkittyKit

/// Measure unsolicited output alone, then Return with eight other visible PTYs.
/// No terminal metadata, prompts or terminal contents are included in the report.
@MainActor final class WorkspacePipelineProbe {
    private let env = ProcessInfo.processInfo.environment
    private var trace: WorkspaceTrace?
    private var snapshots = 0
    private var foregroundChanges = 0

    struct Resources {
        let rss: UInt64, cpu: Double
        init(pid: Int32) throws {
            var info = proc_taskinfo(), clock = mach_timebase_info_data_t()
            let size = Int32(MemoryLayout<proc_taskinfo>.size)
            guard pid > 0 else { throw AkittyError.core("invalid workspace process identifier") }
            let bytes = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
            guard bytes == size else {
                let detail = bytes <= 0 ? " (errno \(errno))" : ""
                throw AkittyError.core("proc_pidinfo returned \(bytes) of \(size) bytes\(detail)")
            }
            let status = mach_timebase_info(&clock)
            guard status == KERN_SUCCESS, clock.denom > 0 else {
                throw AkittyError.core("invalid Mach timebase (status \(status), denominator \(clock.denom))")
            }
            rss = info.pti_resident_size
            cpu = Double(info.pti_total_user + info.pti_total_system) * Double(clock.numer) / Double(clock.denom) / 1e9
        }
    }

    func run() async throws {
        guard let output = env["AKITTY_NATIVE_PROBE_OUTPUT"], let root = env["AKITTY_WORKSPACE_DIR"],
              let count = Int(env["AKITTY_NATIVE_PROBE_SAMPLES"] ?? ""), (3...100).contains(count),
              let bin = Bundle.main.executableURL?.deletingLastPathComponent() else {
            throw AkittyError.core("workspace probe needs its private daemon directory, output and 3...100 samples")
        }
        let suite = "akitty.workspace-probe.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw AkittyError.core("cannot isolate probe settings") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let ticks = open(root + "/ticks", O_RDWR | O_NONBLOCK | O_NOFOLLOW)
        var info = stat()
        guard ticks >= 0, fstat(ticks, &info) == 0, (info.st_mode & S_IFMT) == S_IFIFO else {
            throw AkittyError.core("workspace probe needs a private FIFO")
        }
        defer { close(ticks) }
        var scenes: [[String: Any]] = []
        for background in [0, 8] {
            scenes.append(try await scene(background: background, count: count, bin: bin, root: root,
                                          ticks: ticks, defaults: defaults))
        }
        func digest(_ name: String) throws -> String {
            SHA256.hash(data: try Data(contentsOf: bin.appendingPathComponent(name))).map { String(format: "%02x", $0) }.joined()
        }
        let report: [String: Any] = [
            "schema": 2, "scope": "local-workspace-metal-presentation", "results": scenes,
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "probe_sha256": try digest("NativePipelineProbe"), "helper_sha256": try digest("akitty-workspace"),
            "producer_sha256": try digest("WorkspaceProducer"),
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
        guard scenes.allSatisfy({ $0["incomplete_frames"] as? Int == 0 }) else {
            throw AkittyError.core("incomplete workspace frames, raw samples saved without percentiles for affected scenes")
        }
    }

    nonisolated static func createGroup(_ index: Int, count: Int, root: String, bin: URL) throws -> [TerminalSession] {
        let target = WorkspaceTarget(host: nil, name: "probe-\(index)")
        let connection = try WorkspaceConnection(host: nil, helper: bin.appendingPathComponent("akitty-workspace"))
        try connection.hello()
        var request: [String: Any] = ["name": target.name, "scrollback": 512, "cwd": root,
                                     "shell": bin.appendingPathComponent("WorkspaceProducer").path]
        #if PROBE_GROUPED
        request["op"] = "create_layout"
        let first = try WorkspaceAttachment.open(target, data: connection, response: connection.payload(request))
        guard var layout = first.layout, let pane = first.sessions.first?.workspacePane else {
            throw AkittyError.core("workspace did not provide its first pane")
        }
        var group = first.sessions
        while group.count < count {
            #if PROBE_PLACEMENT
            let addition = try pane.attachment.add(relativeTo: layout.selected, placement: .split, layout: layout)
            #else
            let addition = try pane.attachment.add(relativeTo: layout.selected, split: true, layout: layout)
            #endif
            layout = addition.layout
            group.append(addition.session)
        }
        return group
        #else
        request["op"] = "create"
        _ = try connection.payload(request)
        return [TerminalSession(workspace: target, connection: connection)]
        #endif
    }

    private func wait(_ reason: String, until ready: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 5
        while !ready(), CACurrentMediaTime() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        if !ready() { throw AkittyError.core("workspace probe timed out waiting for " + reason) }
    }

    private func observe(_ event: NativeFrameEvent, view: TerminalView) {
        switch event {
        case .snapshotStarted: snapshots += 1
        case .snapshotFinished(.some(let revision)):
            foregroundChanges += 1
            if trace?.target == nil, let snapshot = view.snapshot, snapshot.revision == revision {
                trace?.snapshot(revision: revision, text: snapshot.text, time: CACurrentMediaTime())
            }
        case .drawStarted(let revision, let frame, let time): trace?.draw(revision: revision, frame: frame, time: time)
        case .commandCommitted(let revision, let frame, let time): trace?.commit(revision: revision, frame: frame, time: time)
        case .gpuCompleted(let revision, let frame, let time): trace?.completed(revision: revision, frame: frame, time: time)
        case .presented(let revision, let frame, let time): trace?.presentation(revision: revision, frame: frame, time: time)
        default: break
        }
    }

    private func scene(background: Int, count: Int, bin: URL, root: String, ticks: Int32,
                       defaults: UserDefaults) async throws -> [String: Any] {
        let input = background > 0
        let scene = input ? "input-under-output" : "output"
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "AkiTTY workspace timing"; window.isReleasedWhenClosed = false; window.isRestorable = false
        guard let index = Int(env["AKITTY_NATIVE_PROBE_SCREEN"] ?? "0"), NSScreen.screens.indices.contains(index) else {
            throw AkittyError.core("workspace probe requires a connected screen index")
        }
        let displayScreen = NSScreen.screens[index], bounds = displayScreen.visibleFrame
        guard bounds.width >= window.frame.width && bounds.height >= window.frame.height else {
            throw AkittyError.core("workspace timing window does not fit this screen")
        }
        window.setFrameOrigin(NSPoint(x: bounds.midX - window.frame.width / 2, y: bounds.midY - window.frame.height / 2))
        var views: [TerminalView] = [], writers: [TerminalSession] = []
        defer {
            for view in views { view.onNativeFrameEvent = nil; view.shutdown() }
            window.close()
        }
        var preferences = TerminalPreferences()
        preferences.shellIntegration = false; preferences.folderHistory = false
        preferences.fontName = "Menlo"; preferences.fontSize = 13; preferences.scrollback = 512
        preferences.audibleBell = false; preferences.errorSound = false
        #if PROBE_GROUPED
        let sizes = input ? [8, 1] : [1]
        #else
        let sizes = Array(repeating: 1, count: background + 1)
        #endif
        for (index, size) in sizes.enumerated() {
            let group = try await Task.detached {
                try Self.createGroup(index, count: size, root: root, bin: bin)
            }.value
            writers.append(group[0])
            for session in group {
                let view = try TerminalView(headless: false, forceSoftware: false, forceShaderFailure: false,
                                            initial: preferences, defaults: defaults, workspaceSession: session)
                let i = views.count - 1
                view.frame = i < 0 ? NSRect(x: 0, y: 320, width: 1200, height: 480)
                    : NSRect(x: i % 4 * 300, y: (i / 4) * 160, width: 300, height: 160)
                views.append(view); window.contentView?.addSubview(view)
            }
        }
        let foreground = views[0]
        foreground.onNativeFrameEvent = { [weak self, weak foreground] event in
            if let foreground { self?.observe(event, view: foreground) }
        }
        window.makeKeyAndOrderFront(nil); NSApp.activate(); window.makeFirstResponder(foreground)
        try await wait("PTY startup") { views.allSatisfy { $0.snapshot?.text.hasPrefix("WS_READY") == true } }
        foreground.send(input ? "i" : "o")
        for view in views.dropFirst() { view.send("b") }
        try await wait("output and focus") {
            foreground.snapshot?.text.hasPrefix("WS_ARMED") == true && window.isKeyWindow &&
                views.dropFirst().allSatisfy { $0.snapshot?.text.contains("BG") == true }
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        guard let screen = window.screen, screen == displayScreen,
              let display = screen.deviceDescription[.init("NSScreenNumber")] as? UInt32,
              let pid = Int32(env["AKITTY_NATIVE_PROBE_DAEMON"] ?? "") else {
            throw AkittyError.core("missing display or private daemon")
        }
        func checkVisible() throws {
            guard window.isKeyWindow, window.firstResponder === foreground, window.occlusionState.contains(.visible),
                  window.screen == screen,
                  views.allSatisfy({ !$0.health.usesSoftware && $0.snapshot?.exited == false && !$0.session.workspaceDisconnected }) else {
                throw AkittyError.core("workspace probe needs visible, focused Metal output and live PTYs")
            }
        }
        func backgroundRevisions() -> [UInt64] { views.dropFirst().map { $0.snapshot?.revision ?? 0 } }
        func cpuSeconds() throws -> Double {
            var usage = rusage()
            guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw AkittyError.core("host CPU accounting failed") }
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) +
                Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        }
        func key(_ type: NSEvent.EventType) throws -> NSEvent {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: CACurrentMediaTime(),
                    windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                    isARepeat: false, keyCode: 36) else { throw AkittyError.core("cannot create synthetic Return event") }
            return event
        }
        var start = 0.0, cpuStart = 0.0
        var host = try Resources(pid: getpid()), daemon = try Resources(pid: pid)
        var before: [UInt64] = [], samples: [WorkspaceTrace] = []
        #if PROBE_HAS_UPDATES
        var counters: [WorkspaceCounters] = []
        var initialUpdates: [Bool] = []
        #endif
        let gaps = [83, 97, 113, 91, 109, 101]
        var next = CACurrentMediaTime()
        for i in 0..<(count + 3) {
            let delay = next - CACurrentMediaTime()
            if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            try checkVisible()
            if i == 3 {
                host = try Resources(pid: getpid()); daemon = try Resources(pid: pid)
                cpuStart = try cpuSeconds()
                start = CACurrentMediaTime()
                before = backgroundRevisions(); snapshots = 0; foregroundChanges = 0
                #if PROBE_HAS_UPDATES
                counters = views.map(\.workspaceCounters)
                initialUpdates = views.map(\.hasWorkspaceUpdateSource)
                #endif
            }
            let down = try key(.keyDown), up = try key(.keyUp)
            trace = WorkspaceTrace(sequence: i + 1, base: foreground.snapshot?.revision ?? 0, start: CACurrentMediaTime())
            if input {
                window.sendEvent(down); window.sendEvent(up)
            } else {
                var byte: UInt8 = 13
                guard write(ticks, &byte, 1) == 1 else { throw AkittyError.core("cannot signal the output producer") }
            }
            try await wait("the marker in \(scene) sample \(i + 1)") { self.trace?.target != nil }
            let deadline = CACurrentMediaTime() + 1
            while trace?.complete != true, CACurrentMediaTime() < deadline {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            if let trace { samples.append(trace) }
            trace = nil
            next = max(next + Double(gaps[i % gaps.count]) / 1000, CACurrentMediaTime())
        }
        let wall = CACurrentMediaTime() - start
        let elapsedCPU = try cpuSeconds() - cpuStart
        let hostEnd = try Resources(pid: getpid()), daemonEnd = try Resources(pid: pid)
        // Validate the task timebase used for the daemon against an independent host reading.
        guard abs(hostEnd.cpu - host.cpu - elapsedCPU) < max(0.005, elapsedCPU * 0.02) else {
            throw AkittyError.core("host and task CPU clocks disagree")
        }
        try checkVisible()
        let after = backgroundRevisions()
        guard after.count == background, zip(before, after).allSatisfy({ $0 < $1 }) else {
            throw AkittyError.core("a background producer did not advance")
        }
        let measured = samples.dropFirst(3)
        let values = measured.compactMap { input ? $0.dispatchMS : $0.outputMS }
        func value<T>(_ number: T?) -> Any { number.map { $0 as Any } ?? NSNull() }
        let rows: [[String: Any]] = samples.enumerated().map { index, sample in
            ["sequence": sample.sequence, "warmup": sample.sequence <= 3, "revision": value(sample.target),
             "gap_ms": index == 0 ? NSNull() as Any : (sample.start - samples[index - 1].start) * 1000,
             "frame": value(sample.frame), "invalid_presentations": sample.invalidPresentations,
             "first_draw_frame": value(sample.firstDrawFrame), "first_gpu_frame": value(sample.firstGPUFrame),
             "frame_count": sample.frameCount, "frame_limit_exceeded": sample.frameLimitExceeded,
             "producer_ms": value(sample.produced.map { ($0 - sample.start) * 1000 }),
             "snapshot_ms": value(sample.observed.map { ($0 - sample.start) * 1000 }),
             "draw_ms": value(sample.drawn.map { ($0 - sample.start) * 1000 }),
             "commit_ms": value(sample.committed.map { ($0 - sample.start) * 1000 }),
             "gpu_ms": value(sample.gpu.map { ($0 - sample.start) * 1000 }),
             "output_to_presentation_ms": value(sample.outputMS), "dispatch_to_presentation_ms": value(sample.dispatchMS)]
        }
        let incomplete = samples.filter { !$0.complete }.count
        let percentiles = incomplete == 0 ? WorkspaceTrace.percentiles(values, expected: count) : [:]
        var result: [String: Any] = [
            "scene": scene, "group_sizes": sizes, "background_lines_per_tick": input ? 8 : 0, "background_interval_ms": input ? 8 : 0,
            "background_revision_start": before, "background_revision_end": after,
            "target_intervals_ms": gaps, "samples": rows, "measured": count, "missing_presentations": count - values.count,
            "incomplete_frames": incomplete,
            "latency_field": input ? "dispatch_to_presentation_ms" : "output_to_presentation_ms",
            "latency_ms": percentiles, "window_points": [1200, 800], "backing_scale": window.backingScaleFactor,
            "builtin": CGDisplayIsBuiltin(display) != 0, "screen_max_fps": screen.maximumFramesPerSecond,
            "mode_hz": CGDisplayCopyDisplayMode(display)?.refreshRate ?? 0, "display_count": NSScreen.screens.count,
            "grids": views.map { [$0.snapshot?.cols ?? 0, $0.snapshot?.rows ?? 0] },
            "wall_seconds": wall, "host_cpu_seconds": elapsedCPU, "host_cpu_percent": elapsedCPU * 100 / wall,
            "host_task_cpu_seconds": hostEnd.cpu - host.cpu,
            "daemon_cpu_seconds": daemonEnd.cpu - daemon.cpu, "daemon_cpu_percent": (daemonEnd.cpu - daemon.cpu) * 100 / wall,
            "host_rss_bytes": [host.rss, hostEnd.rss], "daemon_rss_bytes": [daemon.rss, daemonEnd.rss],
            "foreground_snapshots": snapshots, "foreground_changes": foregroundChanges,
        ]
        #if PROBE_HAS_UPDATES
        result["notifications_at_start"] = initialUpdates
        result["notifications_at_end"] = views.map(\.hasWorkspaceUpdateSource)
        result["updates"] = zip(counters, views.map(\.workspaceCounters)).map { a, b in
            ["notifications": b.notifications &- a.notifications, "fallbacks": b.fallbackTransitions &- a.fallbackTransitions,
             "ticks": b.timerTicks &- a.timerTicks, "replies": b.snapshotReplies &- a.snapshotReplies,
             "failures": b.snapshotFailures &- a.snapshotFailures, "rejections": b.queueRejections &- a.queueRejections]
        }
        #else
        result["notifications_at_start"] = Array(repeating: false, count: views.count)
        result["notifications_at_end"] = Array(repeating: false, count: views.count)
        #endif
        print("WORKSPACE \(scene) ms=\(percentiles) presentations=\(values.count)/\(count) cpu=\(elapsedCPU * 100 / wall)")
        foreground.onNativeFrameEvent = nil
        for writer in writers {
            let warning = try await Task.detached { try writer.endWorkspace() }.value
            if let warning { throw AkittyError.core(warning) }
        }
        return result
    }
}

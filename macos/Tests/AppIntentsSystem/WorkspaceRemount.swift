import Darwin
import AppKit
@testable import AkittyKit

/// Collect counts only. The driver supplies the PID of the private helper it
/// started. A saturated descriptor buffer invalidates the sample.
private struct WorkspaceSample: Encodable {
    let rss_kib: UInt64
    let cpu_seconds: Double
    let threads: Int
    let descriptors: Int

    init(pid: Int32) throws {
        var info = proc_taskinfo(), clock = mach_timebase_info_data_t()
        let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, taskSize) == taskSize,
              mach_timebase_info(&clock) == KERN_SUCCESS, clock.numer > 0, clock.denom > 0,
              info.pti_threadnum > 0 else {
            throw AkittyError.core("workspace sample task accounting unavailable")
        }
        let (ticks, tickOverflow) = info.pti_total_user.addingReportingOverflow(info.pti_total_system)
        let cpu = Double(ticks) * Double(clock.numer) / Double(clock.denom) / 1e9
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
        let stride = MemoryLayout<proc_fdinfo>.stride
        let byteCount = fds.count * stride
        guard !tickOverflow, cpu.isFinite, cpu > 0, info.pti_resident_size > 0 else {
            throw AkittyError.core("workspace sample accounting overflow")
        }
        let used = fds.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(byteCount))
        }
        guard used > 0, used < Int32(byteCount), Int(used) % stride == 0 else {
            throw AkittyError.core("workspace sample descriptor table invalid or truncated")
        }
        rss_kib = info.pti_resident_size / 1024
        cpu_seconds = cpu
        threads = Int(info.pti_threadnum)
        descriptors = Int(used) / stride
    }
}

/// The same native host must let go of every group after a normal detach.
/// A series of fresh host processes cannot detect a leak across attachments.
@MainActor final class WorkspaceRemount {
    private struct Point: Encodable {
        let uptime: TimeInterval
        let host, helper: WorkspaceSample
        let host_memory: HostMemory?

        init(daemon: Int32) throws {
            uptime = ProcessInfo.processInfo.systemUptime
            // Sample before creating temporary buffers for descriptor counts.
            host_memory = try HostMemory.enabled ? HostMemory() : nil
            host = try WorkspaceSample(pid: getpid())
            helper = try WorkspaceSample(pid: daemon)
        }
    }

    /// These allocator statistics describe only this test host. Keep the
    /// optional sampling out of the daemon and all packaged executables.
    private struct HostMemory: Encodable {
        static let enabled = ProcessInfo.processInfo.environment["AKITTY_REMOUNT_MEMORY"] == "1"
        let footprint_bytes: UInt64
        let malloc_in_use_bytes, malloc_allocated_bytes: Int
        let malloc_blocks_in_use: UInt32

        init() throws {
            var usage = rusage_info_v0()
            // libproc takes an opaque buffer. The flavor and its backing
            // struct must match, and the pointer is valid for this call only.
            let slots = MemoryLayout<rusage_info_v0>.stride / MemoryLayout<rusage_info_t?>.stride
            let result = withUnsafeMutablePointer(to: &usage) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: slots) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V0, $0)
                }
            }
            var stats = malloc_statistics_t()
            malloc_zone_statistics(nil, &stats) // Sum all zones in the current process.
            guard result == 0, usage.ri_phys_footprint > 0, stats.size_in_use > 0,
                  stats.size_allocated > 0, stats.blocks_in_use > 0 else {
                throw AkittyError.core("workspace host memory counters unavailable")
            }
            footprint_bytes = usage.ri_phys_footprint
            malloc_in_use_bytes = stats.size_in_use
            malloc_allocated_bytes = stats.size_allocated
            malloc_blocks_in_use = stats.blocks_in_use
        }
    }

    private struct Record: Encodable {
        let round: Int
        let ready, mounted, detached: Point
        let updates: WorkspaceCounters
        let released_windows, released_views: Int
        let pane_moves: Int?
        let stack_frames: [[TabFrames]]?
    }

    /// Points from the tab's upper left, with a column divider and a
    /// divider per row stack. No screen positions or terminal contents.
    struct TabFrames: Encodable {
        let focused: UInt32
        let selected: Bool
        let size: [CGFloat]
        let dividers: [CGFloat]
        let panes: [[CGFloat]]
    }

    private let controllers = NSHashTable<TerminalWindow>.weakObjects()
    private let views = NSHashTable<TerminalView>.weakObjects()
    private let windows = NSHashTable<NSWindow>.weakObjects()
    private let daemon: Int32
    private var ready: Point?
    private var mounted: Point?
    private var updates = WorkspaceCounters()
    private var mountedWindows = 0, mountedViews = 0
    private var moves = 0
    private var frames: [[TabFrames]] = []

    private init(daemon: Int32) { self.daemon = daemon }

    func start() throws { ready = try Point(daemon: daemon) }
    func didMovePane() { moves += 1 }
    func didCheckColumns(_ tabs: [TabFrames]) { frames.append(tabs) }

    func observe(_ owners: [TerminalWindow]) throws {
        for owner in owners {
            controllers.add(owner)
            if let window = owner.window { windows.add(window) }
            for pane in owner.panes {
                let view = pane.terminal, counters = view.workspaceCounters
                guard !view.session.workspaceDisconnected, view.workspaceDisplayState == .notifications,
                      counters.snapshotReplies > 0, counters.notifications > 0, counters.snapshotFailures == 0,
                      counters.queueRejections == 0, counters.fallbackTransitions == 0 else {
                    throw AkittyError.core("Unhealthy reattached pane. \(counters)")
                }
                updates.include(counters)
                views.add(view)
            }
        }
        mountedWindows = windows.allObjects.count
        mountedViews = views.allObjects.count
        guard controllers.allObjects.count == owners.count, mountedWindows == owners.count,
              mountedViews == owners.reduce(0, { $0 + $1.panes.count }) else {
            throw AkittyError.core("Incomplete native attachment.")
        }
        mounted = try Point(daemon: daemon)
    }

    private func afterDetach(round: Int) async throws -> Record {
        guard let ready, let mounted else { throw AkittyError.core("Missing mounted sample.") }
        let deadline = ContinuousClock.now + .seconds(5)
        // Run the main loop so AppKit can drain deferred window teardown and
        // pending update callbacks before testing the weak references.
        repeat {
            try await Task.sleep(for: .milliseconds(50))
            if controllers.allObjects.isEmpty && windows.allObjects.isEmpty && views.allObjects.isEmpty {
                return try Record(round: round, ready: ready, mounted: mounted, detached: Point(daemon: daemon), updates: updates,
                                  released_windows: mountedWindows, released_views: mountedViews,
                                  pane_moves: moves == 0 ? nil : moves, stack_frames: frames.isEmpty ? nil : frames)
            }
        } while ContinuousClock.now < deadline
        throw AkittyError.core("Detach \(round) retained \(controllers.allObjects.count) controllers, \(windows.allObjects.count) windows and \(views.allObjects.count) panes.")
    }

    static func run(_ app: AkittyApplication, root: URL, daemon: Int32, rounds: Int, hold: Int) async throws {
        func waitFor(_ name: String) async throws {
            let marker = root.appendingPathComponent(name)
            let deadline = ContinuousClock.now + .seconds(45)
            while !FileManager.default.fileExists(atPath: marker.path) {
                guard ContinuousClock.now < deadline else { throw AkittyError.core("No \(name) marker from the fixture.") }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        for round in 1...rounds {
            try await waitFor("attach-\(round)")
            let tracker = WorkspaceRemount(daemon: daemon)
            try await WorkspaceRecovery.run(app, root: root, round: round, finish: true, hold: hold, tracker: tracker)
            guard app.windows.isEmpty, app.workspaceEntities().isEmpty else {
                throw AkittyError.core("The application still lists a detached window or pane.")
            }
            // The driver independently checks every helper listing. Local
            // object lifetime alone cannot establish daemon-side detach.
            try Data().write(to: root.appendingPathComponent("closed-\(round)"), options: .withoutOverwriting)
            try await waitFor("detached-\(round)")
            let record = try await tracker.afterDetach(round: round)
            try JSONEncoder().encode(record).write(to: root.appendingPathComponent("sample-\(round)"), options: .atomic)
        }
    }
}

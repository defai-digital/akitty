import Darwin
import Foundation

/// Cleans up `cloudflared` processes left running when AkiTTY was killed before it could stop
/// them. Each tunnel records its child's pid and start time in a directory under Application Support.
enum CloudflaredOrphans {
    private static let killGrace: TimeInterval = 3

    /// Default location for pid records; tests use a temporary directory. This must stay outside
    /// the managed cloudflared folder, which "Remove Downloaded Copy" empties.
    static var directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Akitty/run/cloudflared", isDirectory: true)
    }()

    static func record(pid: pid_t, in directory: URL = CloudflaredOrphans.directory,
                       startTime: (pid_t) -> String? = { CloudflaredOrphans.startTime($0) }) {
        ensureDirectory(directory)
        let file = directory.appendingPathComponent(String(pid), isDirectory: false)
        let recorded = startTime(pid) ?? ""
        FileManager.default.createFile(atPath: file.path, contents: Data(recorded.utf8))
    }

    static func forget(pid: pid_t, in directory: URL = CloudflaredOrphans.directory) {
        let file = directory.appendingPathComponent(String(pid), isDirectory: false)
        try? FileManager.default.removeItem(at: file)
    }

    /// Sends SIGTERM to orphaned cloudflared processes and drops records that no longer belong to
    /// one. A record whose process still has a live parent belongs to another running AkiTTY.
    /// Only a process whose start time matches the record is signalled, and one still alive after
    /// the grace period gets SIGKILL.
    static func sweep(in directory: URL = CloudflaredOrphans.directory,
                      processExists: @escaping (pid_t) -> Bool = { CloudflaredOrphans.processExists($0) },
                      executableName: @escaping (pid_t) -> String? = { CloudflaredOrphans.executableName($0) },
                      parentPID: @escaping (pid_t) -> pid_t? = { CloudflaredOrphans.parentPID($0) },
                      startTime: @escaping (pid_t) -> String? = { CloudflaredOrphans.startTime($0) },
                      signal: @escaping (pid_t, Int32) -> Void = { pid, number in _ = kill(pid, number) },
                      after: @escaping (TimeInterval, @escaping @Sendable () -> Void) -> Void = { delay, work in
                          DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { work() }
                      }) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names {
            guard let pid = recordPID(name) else { continue }
            let file = directory.appendingPathComponent(name, isDirectory: false)
            guard processExists(pid) else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            guard let recorded = recordedStartTime(at: file),
                  let live = startTime(pid), live == recorded else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            guard let parent = parentPID(pid) else { continue }
            if parent != 1 { continue }
            guard executableName(pid) == "cloudflared" else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            signal(pid, SIGTERM)
            after(Self.killGrace) {
                if processExists(pid), startTime(pid) == recorded {
                    signal(pid, SIGKILL)
                }
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    static func processExists(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    static func executableName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer)).lastPathComponent
    }

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let result = sysctl(&mib, u_int(mib.count), &info, &size, nil, 0)
        guard result == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    static func startTime(_ pid: pid_t) -> String? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let result = sysctl(&mib, u_int(mib.count), &info, &size, nil, 0)
        guard result == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return "\(start.tv_sec).\(String(format: "%06d", Int32(start.tv_usec)))"
    }

    private static func recordPID(_ name: String) -> pid_t? {
        guard let value = Int32(name), value > 0 else { return nil }
        return value
    }

    private static func recordedStartTime(at file: URL) -> String? {
        guard let data = try? Data(contentsOf: file),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func ensureDirectory(_ directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
}

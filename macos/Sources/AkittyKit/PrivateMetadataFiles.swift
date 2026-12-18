import Foundation
import Darwin

/// Ordered off the main actor. Each directory has one independent writer lock.
/// Snapshot access stays on this same queue as any other files in that directory.
final class PrivateMetadataFiles: @unchecked Sendable {
    enum Kind: String {
        case requests = "request-summaries"
        case paneLabels = "pane-labels"
        var title: String { self == .requests ? "request summaries" : "pane labels" }
    }

    let directory: URL
    let queue: DispatchQueue
    private let kind: Kind
    private let byteLimit: Int
    private var writerLock: FileHandle?
    private var file: URL { directory.appendingPathComponent(kind.rawValue + ".json") }
    private var pending: URL { directory.appendingPathComponent(kind.rawValue + ".pending") }

    init(directory: URL, kind: Kind, byteLimit: Int) {
        self.directory = directory
        self.kind = kind
        self.byteLimit = byteLimit
        queue = DispatchQueue(label: "com.defai.akitty." + kind.rawValue)
    }
    func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o777 == 0o700 else { throw AkittyError.core("Private directory must be owned by you with mode 0700 and cannot be a symlink.") }
    }
    func openFile(_ url: URL, writing: Bool, limit: Int) throws -> (Int32, Int) {
        // Reject FIFOs at fstat without first blocking in open waiting for a peer.
        let fd = Darwin.open(url.path, (writing ? O_RDWR | O_CREAT | O_APPEND : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw AkittyError.core("Cannot open private metadata file.") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o777 == 0o600, info.st_nlink == 1, info.st_size <= limit else {
            Darwin.close(fd); throw AkittyError.core("Unsafe or oversized private metadata file.")
        }
        return (fd, Int(info.st_size))
    }
    func claimWriter() throws {
        dispatchPrecondition(condition: .onQueue(queue))
        try prepare()
        if writerLock == nil {
            let (lock, _) = try openFile(directory.appendingPathComponent("writer.lock"), writing: true, limit: 4096)
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(lock); throw AkittyError.core("Another AkiTTY instance owns this private directory.") }
            writerLock = FileHandle(fileDescriptor: lock, closeOnDealloc: true)
        }
    }
    func synchronizeDirectory() throws {
        let directoryFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { throw AkittyError.core("Cannot open private directory for synchronization.") }
        defer { Darwin.close(directoryFD) }
        guard fsync(directoryFD) == 0 else { throw AkittyError.core("Cannot synchronize private directory.") }
    }
    private func exists(_ file: URL) throws -> Bool {
        var info = stat()
        if lstat(file.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw AkittyError.core("Cannot inspect saved \(kind.title).") }
        return false
    }
    private func removeFile(_ file: URL) throws {
        guard try exists(file) else { return }
        // Allow explicit deletion of a corrupt, oversized file without reading it.
        let (fd, _) = try openFile(file, writing: false, limit: Int.max)
        Darwin.close(fd)
        guard unlink(file.path) == 0 else { throw AkittyError.core("Cannot remove saved \(kind.title).") }
    }

    func readSnapshot() throws -> Data? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard try exists(file) || exists(pending) else { return nil }
        try claimWriter()
        try removeFile(pending)
        guard try exists(file) else { return nil }
        let (fd, size) = try openFile(file, writing: false, limit: byteLimit)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let data = try handle.read(upToCount: size + 1) ?? Data()
        try handle.close()
        guard data.count == size else { throw AkittyError.core("Cannot read saved \(kind.title).") }
        return data
    }
    func writeSnapshot(_ data: Data, creating: Bool) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        guard data.count <= byteLimit else { throw AkittyError.core("Saved \(kind.title) are too large.") }
        try claimWriter()
        if !creating {
            // A missing snapshot means saving has been switched off. Never recreate it on an update.
            let (fd, _) = try openFile(file, writing: false, limit: byteLimit)
            Darwin.close(fd)
        }
        try removeFile(pending)
        let fd = Darwin.open(pending.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AkittyError.core("Cannot create private \(kind.title).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            let flags = creating ? UInt32(RENAME_EXCL) : 0
            guard renamex_np(pending.path, file.path, flags) == 0 else {
                throw AkittyError.core("Cannot replace saved \(kind.title).")
            }
        } catch {
            try removeFile(pending)
            throw error
        }
        try synchronizeDirectory()
    }
    func deleteSnapshot() throws {
        dispatchPrecondition(condition: .onQueue(queue))
        try claimWriter()
        try removeFile(pending)
        try removeFile(file)
        try synchronizeDirectory()
    }
}

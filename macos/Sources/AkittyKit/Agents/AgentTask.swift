import Foundation

struct AgentTask: Codable, Equatable, Sendable {
    struct CheckoutIdentity: Codable, Equatable, Sendable {
        let device: Int64
        let inode: UInt64
        let birthSeconds: Int64
        let birthNanoseconds: Int64

        init?(_ directory: URL) {
            var info = stat()
            guard stat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            device = Int64(info.st_dev)
            inode = UInt64(info.st_ino)
            birthSeconds = Int64(info.st_birthtimespec.tv_sec)
            birthNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
        }
    }

    let id: UUID
    let name: String
    let worktree: String
    let repository: String
    let baseCommit: String
    let agentID: String?
    // Layouts saved before a checkout identity was recorded still carry the repository path.
    var checkoutIdentity: CheckoutIdentity?

    var isValid: Bool {
        !name.isEmpty && name.utf8.count <= 255 && Self.safe(name)
            && worktree.hasPrefix("/") && worktree.utf8.count <= 4096 && Self.safe(worktree)
            && repository.hasPrefix("/") && repository.utf8.count <= 4096 && Self.safe(repository)
            && Self.isObjectID(baseCommit)
    }

    static func isObjectID(_ value: String) -> Bool {
        (value.utf8.count == 40 || value.utf8.count == 64)
            && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func safe(_ text: String) -> Bool { !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }

    func containsDirectory(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let directory = AgentTaskGit.canonical(path)
        return directory == worktree || directory.hasPrefix(worktree + "/")
    }

    /// Resolves Git's local checkout metadata without spawning Git during workspace restoration or resume.
    var hasOriginalCheckout: Bool {
        guard let directory = checkoutMetadataDirectory else { return false }
        return checkoutIdentity.map { $0 == CheckoutIdentity(directory) } ?? true
    }

    func recordingCheckoutIdentity() throws -> Self {
        guard let directory = checkoutMetadataDirectory, let identity = CheckoutIdentity(directory) else {
            throw AkittyError.core("The task's Git checkout is unavailable.")
        }
        var task = self
        task.checkoutIdentity = identity
        return task
    }

    private var checkoutMetadataDirectory: URL? {
        let root = URL(fileURLWithPath: worktree, isDirectory: true)
        let marker = root.appendingPathComponent(".git")
        if Self.isDirectory(marker) { return AgentTaskGit.canonical(marker.path) == repository ? marker : nil }
        guard let pointer = Self.gitPathFile(marker), pointer.hasPrefix("gitdir: ") else { return nil }
        let path = String(pointer.dropFirst("gitdir: ".count))
        guard !path.isEmpty else { return nil }
        let gitDirectory = URL(fileURLWithPath: path, isDirectory: true, relativeTo: root)
        guard Self.isDirectory(gitDirectory) else { return nil }
        let commonFile = gitDirectory.appendingPathComponent("commondir")
        if let common = Self.gitPathFile(commonFile) {
            let directory = URL(fileURLWithPath: common, isDirectory: true, relativeTo: gitDirectory)
            guard Self.isDirectory(directory), AgentTaskGit.canonical(directory.path) == repository,
                  let link = Self.gitPathFile(gitDirectory.appendingPathComponent("gitdir")) else { return nil }
            // A copied .git file can still point to a real administrative directory after Git moved the worktree.
            let checkoutMarker = URL(fileURLWithPath: link, relativeTo: gitDirectory)
            return AgentTaskGit.canonical(checkoutMarker.path) == AgentTaskGit.canonical(marker.path) ? gitDirectory : nil
        }
        guard !FileManager.default.fileExists(atPath: commonFile.path), AgentTaskGit.canonical(gitDirectory.path) == repository else { return nil }
        return gitDirectory
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    private static func gitPathFile(_ url: URL) -> String? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let limit = 8192
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, (1...limit).contains(Int(info.st_size)),
              let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              var path = String(data: data, encoding: .utf8) else { return nil }
        if path.last?.isNewline == true { path.removeLast() }
        return !path.isEmpty && safe(path) ? path : nil
    }
}

struct AgentTaskPane: Codable, Equatable, Sendable {
    enum Role: String, CaseIterable, Codable, Sendable {
        case agent = "Agent"
        case tests = "Tests"
        case logs = "Logs"
    }
    let task: AgentTask
    let role: Role
    var label: String {
        let roleName = role == .agent ? task.agentID.flatMap { AgentRequests.agentNames[$0] } ?? role.rawValue : role.rawValue
        return "\(task.name) · \(roleName)"
    }
}

/// Local Git operations are invoked directly, off the main actor. Review bounds both output and wait time.
enum AgentTaskGit {
    struct Repository: Equatable, Sendable {
        let root: String
        let commonDirectory: String
        let identity: AgentTask.CheckoutIdentity
    }

    struct Review: Equatable, Sendable {
        let diff: String
        let indexDiff: String
        let untracked: [String]
        let truncated: Bool
        let filtersDisabled: Bool
    }

    static func repository(at directory: String) throws -> Repository {
        let root = try path(["rev-parse", "--path-format=absolute", "--show-toplevel"], in: directory)
        let common = try path(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: directory)
        guard let identity = AgentTask.CheckoutIdentity(URL(fileURLWithPath: common, isDirectory: true)) else {
            throw AkittyError.core("The Git repository's metadata directory is unavailable.")
        }
        return Repository(root: root, commonDirectory: common, identity: identity)
    }

    static func makeTask(in source: Repository, branch: String, base: String, existing: String?,
                         storage: URL, agentID: String?) throws -> AgentTask {
        guard !base.isEmpty, AgentTask.safe(base), base.utf8.count <= 1024 else {
            throw AkittyError.core("Enter a valid Git base ref.")
        }
        guard try repository(at: source.root) == source else {
            throw AkittyError.core("The source Git repository changed. Start a new task from the current checkout.")
        }
        let baseCommit = try run(["rev-parse", "--verify", "--end-of-options", base + "^{commit}"], in: source.root).line
        guard AgentTask.isObjectID(baseCommit) else { throw AkittyError.core("Git did not return a commit for that base.") }
        let id = UUID()
        if let existing {
            let checkout = try repository(at: existing)
            guard checkout.commonDirectory == source.commonDirectory, checkout.identity == source.identity, checkout.root == canonical(existing) else {
                throw AkittyError.core("Choose the root folder of a worktree in this Git repository.")
            }
            let result = try run(["rev-parse", "--abbrev-ref", "HEAD"], in: checkout.root).line
            let name = result == "HEAD" ? URL(fileURLWithPath: checkout.root).lastPathComponent : result
            let task = AgentTask(id: id, name: name, worktree: checkout.root, repository: checkout.commonDirectory,
                                 baseCommit: baseCommit, agentID: agentID)
            guard task.isValid else { throw AkittyError.core("The worktree has an unsupported name or path.") }
            return try task.recordingCheckoutIdentity()
        }
        guard !branch.isEmpty, !branch.hasPrefix("-"), branch.utf8.count <= 255, AgentTask.safe(branch) else {
            throw AkittyError.core("Enter a valid name for the new branch.")
        }
        _ = try run(["check-ref-format", "refs/heads/" + branch], in: source.root)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let worktree = canonical(storage.appendingPathComponent(id.uuidString).path)
        let task = AgentTask(id: id, name: branch, worktree: worktree, repository: source.commonDirectory,
                             baseCommit: baseCommit, agentID: agentID)
        guard task.isValid else { throw AkittyError.core("The worktree path is unsupported.") }
        guard AgentTask.CheckoutIdentity(URL(fileURLWithPath: source.commonDirectory, isDirectory: true)) == source.identity else {
            throw AkittyError.core("The source Git repository changed. Start a new task from the current checkout.")
        }
        _ = try run(["-c", "core.hooksPath=/dev/null", "worktree", "add", "--quiet", "-b", branch, "--", worktree, baseCommit],
                    in: source.root, timeout: 60)
        return try task.recordingCheckoutIdentity()
    }

    static func review(_ task: AgentTask) throws -> Review {
        guard task.isValid, task.hasOriginalCheckout else {
            throw AkittyError.core("The original Git worktree is unavailable.")
        }
        let checkout = try repository(at: task.worktree)
        guard checkout.root == task.worktree, checkout.commonDirectory == task.repository else {
            throw AkittyError.core("The original Git worktree is unavailable.")
        }
        let filters = try run(["config", "--null", "--name-only", "--get-regexp", "^filter\\..*\\.(clean|process|required)$"],
                              in: task.worktree, review: true, acceptsNoMatch: true)
        guard !filters.truncated else { throw AkittyError.core("Git filter configuration exceeds the review limit.") }
        let settings = Set(filters.data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
        let options = settings.sorted().flatMap { key in ["-c", key + (key.hasSuffix(".required") ? "=false" : "=")] }
        let diffOptions = options + ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty", "--submodule=short"]
        let diff = try run(diffOptions + [task.baseCommit, "--"], in: task.worktree, limit: 512 * 1024, review: true)
        let index = try run(diffOptions + ["--cached", task.baseCommit, "--"], in: task.worktree, limit: 512 * 1024, review: true)
        let files = try run(["-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard", "--"],
                            in: task.worktree, limit: 32 * 1024, review: true)
        let untracked = files.data.split(separator: 10).dropLast(files.truncated && files.data.last != 10 ? 1 : 0)
            .map { display(String(decoding: $0, as: UTF8.self)) }
        // When the working tree and index diff are identical, present the diff once.
        let indexDiff = diff.data == index.data && !diff.truncated && !index.truncated ? "" : display(String(decoding: index.data, as: UTF8.self))
        return Review(diff: display(String(decoding: diff.data, as: UTF8.self)), indexDiff: indexDiff, untracked: untracked,
                      truncated: diff.truncated || index.truncated || files.truncated, filtersDisabled: !settings.isEmpty)
    }

    static func canonical(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }

    static func display(_ text: String) -> String {
        let plain = text.replacingOccurrences(of: "\u{1b}\\[[0-9;:?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        return String(String.UnicodeScalarView(plain.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }))
    }

    private static func path(_ arguments: [String], in directory: String) throws -> String {
        let result = try run(arguments, in: directory)
        let path = result.line
        guard !result.truncated, path.hasPrefix("/"), AgentTask.safe(path) else {
            throw AkittyError.core("Git returned an unsupported path.")
        }
        return canonical(path)
    }

    private struct Output {
        var data = Data()
        var truncated = false
        var line: String {
            // Git appends one LF. Do not trim spaces or remove embedded newlines from paths.
            String(decoding: data.last == 10 ? data.dropLast() : data[...], as: UTF8.self)
        }
        mutating func drain(_ fd: Int32, limit: Int) -> Bool {
            var bytes = [UInt8](repeating: 0, count: 8192)
            let count = read(fd, &bytes, bytes.count)
            guard count > 0 else { return false }
            let retained = min(count, limit - data.count)
            data.append(contentsOf: bytes.prefix(retained))
            truncated = truncated || retained < count
            return true
        }
    }

    static func checkExit(reason: Process.TerminationReason, status: Int32, diagnostics: Data,
                          acceptsNoMatch: Bool) throws {
        guard reason == .exit else { throw AkittyError.core("Git was interrupted by signal \(status).") }
        guard status == 0 || (acceptsNoMatch && status == 1 && diagnostics.isEmpty) else {
            let detail = display(Output(data: diagnostics).line)
            throw AkittyError.core(detail.isEmpty ? "Git exited with status \(status)." : detail)
        }
    }

    private static func run(_ arguments: [String], in directory: String, limit: Int = 8192, timeout: TimeInterval = 12,
                            review: Bool = false, acceptsNoMatch: Bool = false) throws -> Output {
        let process = Process.forBackgroundLaunch(), out = Pipe(), err = Pipe()
        let pipes = [out, err]
        defer { for pipe in pipes { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() } }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        process.arguments = ["--no-pager", "--no-optional-locks", "-c", "core.fsmonitor=false"] + arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        if review { environment["GIT_NO_LAZY_FETCH"] = "1" }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        try process.run()
        for pipe in pipes {
            try pipe.fileHandleForWriting.close()
            let fd = pipe.fileHandleForReading.fileDescriptor
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        }
        let outFD = out.fileHandleForReading.fileDescriptor, errFD = err.fileHandleForReading.fileDescriptor
        var output = Output(), diagnostics = Output()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            let didRead = output.drain(outFD, limit: limit)
            let didReadError = diagnostics.drain(errFD, limit: 4096)
            if didRead || didReadError { continue }
            if !process.isRunning {
                // The process may have exited between the first read and the status check.
                if output.drain(outFD, limit: limit) { continue }
                if diagnostics.drain(errFD, limit: 4096) { continue }
                try checkExit(reason: process.terminationReason, status: process.terminationStatus,
                              diagnostics: diagnostics.data, acceptsNoMatch: acceptsNoMatch)
                return output
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            process.terminate()
            Thread.sleep(forTimeInterval: 0.1)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        throw AkittyError.core("Git did not finish in time. Check the repository before retrying.")
    }
}

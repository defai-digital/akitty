import Darwin
import Foundation
import AgentIPC
import LightweightCodeRequirements
import Security

struct WorkspaceTarget: Equatable, Sendable {
    let host: String?
    let name: String

    var title: String { host.map { "\(name) @ \($0)" } ?? name }

    static func validName(_ name: String) -> Bool {
        validToken(name, limit: 64, extra: "._-")
    }

    static func validID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validHost(_ host: String) -> Bool {
        let parts = host.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count <= 2 && parts.last.map { validToken(String($0), limit: 253, extra: "._-") } == true
            && (parts.count == 1 || validToken(String(parts[0]), limit: 64, extra: "._-"))
    }

    private static func validToken(_ text: String, limit: Int, extra: String) -> Bool {
        let bytes = text.utf8
        guard let first = bytes.first, alphaNumeric(first), bytes.count <= limit else { return false }
        return bytes.allSatisfy { alphaNumeric($0) || extra.utf8.contains($0) }
    }

    private static func alphaNumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    static func sshArguments(host: String) throws -> [String] {
        guard validHost(host) else { throw AkittyError.core("Enter an SSH host alias or user@host. Put ports and IPv6 addresses in your SSH configuration.") }
        return ["-T", "-e", "none", "-a", "-x", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no",
                "-o", "ControlMaster=no", "-o", "ControlPath=none",
                "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
                "--", host, "akitty-workspace relay"]
    }
}

struct WorkspaceListing: Decodable, Sendable {
    let name: String
    let attached: Bool
    let exited: Bool
    let approval_instance: String?
    let pane_count: Int?
    let workspace_id: String?
    let idle_seconds: UInt64?
    let unavailable: Bool?

    var pickerTitle: String { pickerTitle(attachedLabel: "Attached") }

    func pickerTitle(attachedLabel: String) -> String {
        let count = pane_count ?? 1
        var parts = [name, count == 1 ? "1 pane" : "\(count) panes"]
        if unavailable == true { parts.append("Unavailable") }
        else {
            if exited { parts.append("Exited") }
            parts.append(attached ? attachedLabel : "Detached")
        }
        if let seconds = idle_seconds, unavailable != true {
            let age: String
            switch seconds {
            case 0..<60: age = "just now"
            case 60..<3600: age = "\(seconds / 60)m ago"
            case 3600..<86400: age = "\(seconds / 3600)h ago"
            default: age = "\(seconds / 86400)d ago"
            }
            parts.append("Activity \(age)")
        }
        return parts.joined(separator: " · ")
    }
}

/// A single request/response transport. Every exchange runs off the main thread
/// and has an absolute deadline. Shutdown interrupts a blocked exchange.
final class WorkspaceConnection: @unchecked Sendable {
    private let io = NSLock()
    private let state = NSLock()
    private var socket: FileHandle?
    // One writer can have several views. Notify all of them when any one
    // observes a transport failure, including hidden tabs with quiet PTYs.
    final class WriterLifetime: NSObject, @unchecked Sendable {}
    static let writerEnded = Notification.Name("AkittyWorkspaceWriterEnded")
    private var lifetime: WriterLifetime?
    var writerLifetime: WriterLifetime {
        state.withLock {
            if let lifetime { return lifetime }
            let token = WriterLifetime()
            lifetime = token
            return token
        }
    }
    private let process: Process?
    let sshHost: String?
    private var isRemote: Bool { sshHost != nil }
    private enum Transport { case relay, reviewed, updates, catalog }
    private let transport: Transport
    private let localRelay: (path: String, helper: URL)?
    let openSibling: @Sendable () throws -> WorkspaceConnection
    private static let requestLimit = 1_048_576
    private static let snapshotLimit = 8 * 1_048_576

    static func localSocketPath(environment: [String: String]) -> String? {
        guard let root = environment["AKITTY_WORKSPACE_DIR"] ?? environment["HOME"].map({ $0 + "/.akitty-workspaces-v1" }),
              root.hasPrefix("/") else { return nil }
        return root + "/session.sock"
    }

    /// Protocol 2 goes directly to the private daemon. No shell, relay,
    /// forwarded socket or remote host can stand in for the app or helper.
    init(localSocket: String, helper: URL) throws {
        transport = .reviewed
        localRelay = nil
        openSibling = { try WorkspaceConnection(localSocket: localSocket, helper: helper) }
        let handle = try LocalSocket.workspaceChannel(path: localSocket)
        guard (try? Self.verifyDaemon(handle.fileDescriptor, helper: helper)) == true else {
            throw AkittyError.core("Cannot verify the local workspace daemon against the bundled helper.")
        }
        process = nil
        sshHost = nil
        socket = handle
    }

    private static func codePair(_ fd: Int32, helper: URL) -> (SecTask, SecStaticCode)? {
        // After an in-place update the daemon's original executable can be
        // unlinked. Verify the running task by the socket's kernel audit token
        // and validate the replacement on disk independently.
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        var bundled: SecStaticCode?
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout.size(ofValue: token),
              let task = SecTaskCreateWithAuditToken(nil, token),
              SecStaticCodeCreateWithPath(helper as CFURL, SecCSFlags(), &bundled) == errSecSuccess,
              let bundled else { return nil }
        return (task, bundled)
    }

    private static func sameBuild(_ task: SecTask, _ bundled: SecStaticCode) throws -> Bool {
        let flags = SecCSFlags()
        var info: CFDictionary?
        guard SecStaticCodeCheckValidity(bundled, flags, nil) == errSecSuccess,
              SecCodeCopySigningInformation(bundled, flags, &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return false }
        let live = try ProcessCodeRequirement.allOf {
            CodeDirectoryHash(hash)
            ProcessCodeSigningFlags.isSuperset(of: [.isSigned, .isDynamicallyValid])
        }
        return try SecTaskValidateForRequirement(task: task, requirement: live)
    }

    private static func verifyDaemon(_ fd: Int32, helper: URL) throws -> Bool {
        guard let (task, bundled) = codePair(fd, helper: helper) else { return false }
        #if DEBUG
        // Ad hoc fixtures have no Developer ID. Only accept the exact build.
        return try sameBuild(task, bundled)
        #else
        // Pin both identities in the app. Older signed helpers can serve
        // their live PTYs, subject to the normal protocol negotiation.
        let identifier = SigningIdentifier("akitty-workspace")
        let team = TeamIdentifier("N5ZUZDUJS6")
        let category = ValidationCategory(.developerID)
        let disk = try OnDiskCodeRequirement.allOf {
            identifier
            team
            category
            OnDiskCodeSigningFlags.isSuperset(of: .isHardenedRuntimeEnforced)
        }
        let result = SecStaticCodeCheckValidityWithOnDiskRequirement(code: bundled, flags: SecCSFlags(), requirement: disk)
        guard result.signatureIsValid, result.requirementMatched else { return false }
        let live = try ProcessCodeRequirement.allOf {
            identifier
            team
            category
            ProcessCodeSigningFlags.isSuperset(of: [.isSigned, .isDynamicallyValid, .isHardenedRuntimeEnforced])
        }
        return try SecTaskValidateForRequirement(task: task, requirement: live)
        #endif
    }

    /// A watcher receives only a readiness bit. Never hand its transport
    /// to a session, an approval binding or a remote caller.
    struct UpdateChannel: Sendable {
        fileprivate let connection: WorkspaceConnection
        var isDirectTerminalWatcher: Bool { connection.transport == .updates }
        func subscribe(name: String, key: String) throws {
            _ = try connection.payload(["op": "subscribe_updates", "name": name, "key": key], limit: 1024)
        }
        func wait() throws -> Data { try connection.payload(["op": "wait_update"], limit: 1024) }
        func disconnect() { connection.disconnect() }
    }

    /// Listing from Overview must never start a replacement daemon. Verify
    /// the running helper before sending even the first read-only request.
    static func existingLocalCatalog(helper: URL?, environment: [String: String]?) throws -> WorkspaceConnection {
        guard let path = localSocketPath(environment: environment ?? ProcessInfo.processInfo.environment),
              let binary = helper ?? Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("akitty-workspace") else {
            throw AkittyError.core("Cannot locate the local workspace helper. Use the bundled AkiTTY app.")
        }
        var info = stat()
        if lstat(path, &info) != 0, errno == ENOENT {
            throw AkittyError.core("No workspaces found on this Mac. Choose Shell → New Workspace… to start one.")
        }
        let stream: FileHandle
        do { stream = try LocalSocket.workspaceChannel(path: path) }
        catch { throw AkittyError.core("Cannot reach the workspace daemon on this Mac. If it stopped, its shells are no longer available.") }
        let fd = stream.fileDescriptor
        // A locally packaged build can also list its own exact helper,
        // as for notifications. It cannot use this channel for approvals.
        if (try? verifyDaemon(fd, helper: binary)) != true {
            guard let (task, bundled) = codePair(fd, helper: binary), (try? sameBuild(task, bundled)) == true else {
                throw AkittyError.core("Cannot verify the running helper for this list. Use Shell → Attach Workspace… to check an older helper.")
            }
        }
        return WorkspaceConnection(readOnly: stream, transport: .catalog)
    }

    private init(readOnly: FileHandle, transport: Transport) {
        self.transport = transport
        process = nil
        localRelay = nil
        sshHost = nil
        socket = readOnly
        openSibling = { throw AkittyError.core("A read-only workspace connection cannot open another channel.") }
    }

    func openUpdateChannel() throws -> UpdateChannel {
        // Only replace a terminal-only local relay, and only for the exact
        // helper build. An older daemon can keep its existing relay path.
        // Reviewed workspaces always use their original verified sibling.
        if let localRelay, let stream = try? LocalSocket.workspaceChannel(path: localRelay.path),
           let (task, bundled) = Self.codePair(stream.fileDescriptor, helper: localRelay.helper),
           (try? Self.sameBuild(task, bundled)) == true {
            return UpdateChannel(connection: WorkspaceConnection(readOnly: stream, transport: .updates))
        }
        return UpdateChannel(connection: try openSibling())
    }

    init(host: String?, helper: URL? = nil, environment: [String: String]? = nil) throws {
        transport = .relay
        openSibling = { try WorkspaceConnection(host: host, helper: helper, environment: environment) }
        let command = Process.forBackgroundLaunch()
        sshHost = host
        if let host {
            command.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            command.arguments = try WorkspaceTarget.sshArguments(host: host)
            #if DEBUG && AKITTY_SSH_FIXTURE
            // Only the isolated XCTest build routes the system SSH client
            // through Docker. Never consult the developer's SSH settings.
            guard host == "akittycheck@127.0.0.1", let config = environment?["AKITTY_TEST_SSH_CONFIG"] else {
                throw AkittyError.core("Missing offline SSH fixture.")
            }
            command.arguments?.insert(contentsOf: ["-F", config], at: 0)
            #endif
        } else {
            let binary = helper ?? Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("akitty-workspace")
            guard let binary, FileManager.default.isExecutableFile(atPath: binary.path) else {
                throw AkittyError.core("The AkiTTY workspace helper is missing. Use the bundled AkiTTY app.")
            }
            command.executableURL = binary
            command.arguments = ["relay"]
        }
        var variables = environment ?? ProcessInfo.processInfo.environment
        variables.removeValue(forKey: LocalSocket.trustTokenEnvironmentKey)
        if host == nil, let binary = command.executableURL, let path = Self.localSocketPath(environment: variables) {
            localRelay = (path, binary)
        } else { localRelay = nil }
        command.environment = variables
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw AkittyError.core("Could not open the workspace transport.")
        }
        let client = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let relay = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        guard fcntl(descriptors[0], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(descriptors[1], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(descriptors[0], F_SETFL, O_NONBLOCK) == 0,
              fcntl(descriptors[0], F_SETNOSIGPIPE, 1) == 0 else {
            throw AkittyError.core("Could not configure the workspace transport.")
        }
        command.standardInput = relay
        command.standardOutput = relay
        command.standardError = FileHandle.nullDevice
        try command.run()
        try? relay.close()
        self.process = command
        self.socket = client
    }

    deinit { disconnect() }

    var isConnected: Bool { connectedSocket != nil }
    private var connectedSocket: FileHandle? {
        state.withLock {
            guard let socket else { return nil }
            if let process, !process.isRunning {
                closeSocketLocked()
                return nil
            }
            // A relay can close its streams before the child actually exits.
            // Check for EOF without consuming an in-flight response.
            var byte: UInt8 = 0
            for _ in 0..<4 {
                let count = recv(socket.fileDescriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
                if count > 0 { return socket }
                if count < 0 && errno == EINTR { continue }
                if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return socket }
                closeSocketLocked()
                return nil
            }
            return nil
        }
    }

    func disconnect() { state.withLock { closeSocketLocked() } }

    private func closeSocketLocked() {
        guard let socket else { return }
        // On Darwin shutdown alone can leave a daemon writing a snapshot blocked
        // in poll until its deadline. Drop ownership even if the pane stays alive.
        _ = Darwin.shutdown(socket.fileDescriptor, SHUT_RDWR)
        self.socket = nil
        if let process, process.isRunning { process.terminate() }
        if let lifetime {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.writerEnded, object: lifetime)
            }
        }
    }

    struct Features: Decodable, Sendable {
        let `protocol`: Int
        let workspace_layouts: Bool?
        let workspace_starters: Bool?
        let workspace_stacks: Bool?
        let workspace_ids: Bool?
        let pane_limit, pty_limit: Int?
        let local_approval: Bool?
        let ssh_permission_protocol: Int?
    }

    func features() throws -> Features {
        let data = try payload(["op": "hello"])
        guard let hello = try? JSONDecoder().decode(Features.self, from: data), hello.protocol == 1 else {
            throw AkittyError.core("Incompatible workspace protocol. Install a matching AkiTTY workspace helper.")
        }
        return hello
    }

    @discardableResult func hello() throws -> Bool {
        let response = try features()
        return !isRemote && response.local_approval == true
    }

    func localRequest(_ request: [String: Any]) throws -> Data {
        guard transport == .reviewed else { throw AkittyError.core("Workspace approval requires a direct local connection.") }
        return try exchange(["local": request], limit: 1_048_576, version: 2)
    }

    func preparePermissionReview(pane: UInt32) throws -> Data {
        guard isRemote, try features().ssh_permission_protocol == 3 else {
            throw AkittyError.core("SSH permission reviews require a matching Linux workspace helper.")
        }
        return try exchange(["op": "prepare_permission_review", "pane": pane], limit: 1024)
    }

    func permissionRequest(_ request: [String: Any]) throws -> Data {
        guard isRemote else { throw AkittyError.core("SSH permission reviews require an SSH transport.") }
        return try exchange(["permission": request], limit: 32_768, version: 3)
    }

    func payload(_ request: [String: Any], limit: Int = snapshotLimit) throws -> Data {
        try CoreBridge.payload(exchange(request, limit: limit))
    }

    func starterReply(_ starter: WorkspaceStarter, settings: [String: Any], reviewed: Bool) throws -> Data {
        var command = settings
        command["op"] = "create_starter"
        command["starter"] = starter.rawValue
        if reviewed { return try localRequest(command) }
        return try exchange(command, limit: 32_768)
    }

    /// Keep the envelope so the writer can distinguish a definite refusal
    /// from an unreadable response to a potentially committed creation.
    func addPaneReply(relativeTo source: UInt32, placement: WorkspacePlacement, limit: Int) throws -> Data {
        try exchange(["op": "add_pane", "relative_to": source, "placement": placement.rawValue], limit: limit)
    }

    func coreRequest(_ request: [String: Any], pane: UInt32? = nil) throws -> Data {
        if let pane { return try exchange(["op": "pane_call", "pane": pane, "request": request]) }
        return try exchange(["op": "call", "request": request])
    }

    func pixels(_ image: UInt32, count: Int, pane: UInt32? = nil) -> Data? {
        var request: [String: Any] = ["op": "image", "image": image, "bytes": count]
        if let pane { request["op"] = "pane_image"; request["pane"] = pane }
        guard (1...(32 * 1_048_576)).contains(count),
              let data = try? exchange(request, limit: count + 1),
              data.first == 0, data.count == count + 1 else { return nil }
        return Data(data.dropFirst())
    }

    private func exchange(_ request: [String: Any], limit: Int = snapshotLimit, version: Int = 1) throws -> Data {
        guard !Thread.isMainThread else { throw AkittyError.core("Workspace transport requires an asynchronous request.") }
        if transport == .catalog {
            guard version == 1, request.count == 1, let op = request["op"] as? String, op == "hello" || op == "list" else {
                throw AkittyError.core("This connection can only list local workspaces.")
            }
        }
        if transport == .updates {
            guard version == 1, let op = request["op"] as? String, op == "subscribe_updates" || op == "wait_update" else {
                throw AkittyError.core("Only workspace change notifications are available on this channel.")
            }
        }
        var request = request
        request["version"] = version
        let payload = try JSONSerialization.data(withJSONObject: request)
        guard payload.count <= (version == 1 ? Self.requestLimit : 32_768) else { throw AkittyError.core("Workspace request is too large.") }
        return try io.withLock {
            guard let socket = connectedSocket else { throw disconnectedError }
            // Disconnect can interrupt this exchange, but the descriptor must not
            // be recycled while a read or write still holds its integer value.
            defer { withExtendedLifetime(socket) {} }
            do {
                let fd = socket.fileDescriptor
                // Give the relay time to return a bounded frame or report its
                // own 20-second write deadline, including large image replies.
                let deadline = ProcessInfo.processInfo.systemUptime + (version == 2 ? 3 : version == 3 ? 12 : 25)
                var length = UInt32(payload.count).bigEndian
                try withUnsafeBytes(of: &length) { try Self.send(fd, $0, deadline: deadline) }
                try payload.withUnsafeBytes { try Self.send(fd, $0, deadline: deadline) }
                let header = try Self.receive(fd, count: 4, deadline: deadline)
                let count = header.reduce(0) { ($0 << 8) | Int($1) }
                // Small image requests may receive a normal JSON error envelope.
                guard count > 0, count <= max(limit, 1024) else {
                    throw AkittyError.core("Invalid workspace response size.")
                }
                return try Self.receive(fd, count: count, deadline: deadline)
            } catch {
                disconnect()
                throw AkittyError.core("\(error.localizedDescription) \(disconnectedError.localizedDescription)")
            }
        }
    }

    private var disconnectedError: AkittyError {
        AkittyError.core(isRemote
            ? "SSH workspace disconnected. Verify SSH access and the workspace helper, then attach again."
            : "Workspace disconnected. Choose Shell → Attach Workspace… to reconnect.")
    }

    private static func wait(_ fd: Int32, events: Int16, until deadline: TimeInterval) throws {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw AkittyError.core("Workspace request timed out.") }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let ready = Darwin.poll(&descriptor, 1, Int32(ceil(remaining * 1000)))
            if ready > 0 { return }
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { throw AkittyError.core("Workspace request timed out.") }
            throw AkittyError.core("Workspace transport closed.")
        }
    }

    private static func send(_ fd: Int32, _ bytes: UnsafeRawBufferPointer, deadline: TimeInterval) throws {
        var sent = 0
        while sent < bytes.count {
            try wait(fd, events: Int16(POLLOUT), until: deadline)
            let count = Darwin.write(fd, bytes.baseAddress?.advanced(by: sent), bytes.count - sent)
            if count > 0 { sent += count; continue }
            if count < 0, [EINTR, EAGAIN, EWOULDBLOCK].contains(errno) { continue }
            throw AkittyError.core("Workspace transport closed.")
        }
    }

    private static func receive(_ fd: Int32, count: Int, deadline: TimeInterval) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            var received = 0
            while received < count {
                try wait(fd, events: Int16(POLLIN), until: deadline)
                let n = Darwin.read(fd, bytes.baseAddress?.advanced(by: received), count - received)
                if n > 0 { received += n; continue }
                if n < 0, [EINTR, EAGAIN, EWOULDBLOCK].contains(errno) { continue }
                throw AkittyError.core("Workspace transport closed.")
            }
        }
        return data
    }
}

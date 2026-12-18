import Foundation

/// Carries readiness hints without holding the data or approval transport's I/O lock.
final class WorkspaceUpdates: @unchecked Sendable {
    private let name: String
    private let pane: UInt32?
    private let data: WorkspaceConnection
    private let lock = NSCondition()
    private let pending = DispatchSource.makeUserDataOrSource(queue: .main)
    private var started = false
    private var stopped = false
    private var parked = false
    private var retryAvailable = true
    private var active = false
    private var awaitingSnapshot = false
    private var watcher: WorkspaceConnection.UpdateChannel?
    var isDirectTerminalWatcher: Bool { lock.withLock { active && watcher?.isDirectTerminalWatcher == true } }

    init(workspaceName: String, data: WorkspaceConnection, pane: UInt32? = nil) {
        self.pane = pane
        name = workspaceName
        self.data = data
        // A view may be discarded before start. Even an unused dispatch
        // source must be active before its last reference can be released.
        pending.activate()
    }

    func start(_ receive: @escaping @MainActor (Bool) -> Void) {
        guard lock.withLock({
            guard !started, !stopped else { return false }
            started = true
            return true
        }) else { return }
        pending.setEventHandler { [weak self] in
            guard let self, let active = lock.withLock({ self.stopped ? nil : self.active }) else { return }
            MainActor.assumeIsolated { receive(active) }
        }
        DispatchQueue.global(qos: .utility).async { [self] in
            guard !lock.withLock({ stopped }),
                  let hello = try? JSONDecoder().decode(Hello.self, from: data.payload(["op": "hello"])),
                  hello.output_updates == true else { return }
            watch()
        }
    }

    /// A wake replenishes one retry on a working watcher, or unparks a
    /// compatible watcher that already fell back to polling. Never restart
    /// the writer, retry a failed hello or duplicate a running subscription.
    func resumeAfterWake() {
        let resume = lock.withLock {
            guard !stopped else { return false }
            retryAvailable = true
            guard parked else { return false }
            parked = false
            return true
        }
        if resume { DispatchQueue.global(qos: .utility).async { [self] in watch() } }
    }

    private func watch() {
        while true {
            let subscribed = receiveUpdates()
            let retry = lock.withLock {
                guard !stopped else { return false }
                guard subscribed, retryAvailable else { parked = true; return false }
                retryAvailable = false
                let deadline = Date(timeIntervalSinceNow: 0.25)
                while !stopped && lock.wait(until: deadline) {}
                return !stopped
            }
            if !retry { return }
        }
    }

    /// Returns whether the subscription was established before disconnecting.
    private func receiveUpdates() -> Bool {
        guard !lock.withLock({ stopped }) else { return false }
        var subscribed = false
        defer {
            let connection = lock.withLock {
                active = false
                let current = watcher
                watcher = nil
                return current
            }
            connection?.disconnect()
            pending.or(data: 1)
        }
        do {
            var request: [String: Any] = ["op": "prepare_updates"]
            if let pane { request = ["op": "prepare_pane_updates", "pane": pane] }
            let offer = try JSONDecoder().decode(Offer.self, from: data.payload(request, limit: 1024))
            guard offer.key.utf8.count == 64, offer.key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  !lock.withLock({ stopped }) else { return false }
            let connection = try data.openUpdateChannel()
            let installed = lock.withLock {
                guard !stopped else { return false }
                watcher = connection
                return true
            }
            guard installed else { connection.disconnect(); return false }
            try connection.subscribe(name: name, key: offer.key)
            subscribed = true
            lock.withLock { active = !stopped }
            // Fetch after subscription, including output between the first
            // draw and the handshake.
            pending.or(data: 1)
            while !lock.withLock({ stopped }) {
                let changed = try Self.waitForChange { try connection.wait() }
                if changed { autoreleasepool { notifyAndWaitForSnapshot() } }
            }
        } catch {
            // A failed watcher leaves the data and approval channels in use.
        }
        return subscribed
    }

    /// Leave further changes coalesced in the daemon's pipe until the
    /// view can use them. Only the read-only watcher ever waits here.
    private func notifyAndWaitForSnapshot() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        awaitingSnapshot = true
        pending.or(data: 1)
        let deadline = Date(timeIntervalSinceNow: 1)
        while awaitingSnapshot && !stopped {
            if !lock.wait(until: deadline) { break }
        }
        awaitingSnapshot = false
    }

    func willSnapshot() {
        lock.withLock {
            guard awaitingSnapshot else { return }
            awaitingSnapshot = false
            lock.signal()
        }
    }

    static func waitForChange(_ receive: () throws -> Data) throws -> Bool {
        // A single dispatch block can watch a pane for days. Drain Foundation
        // temporaries from both the transport and decoder on every reply.
        try autoreleasepool {
            try JSONDecoder().decode(Update.self, from: receive()).changed
        }
    }

    func cancel() {
        let connection = lock.withLock {
            stopped = true
            lock.signal()
            active = false
            let current = watcher
            watcher = nil
            return current
        }
        connection?.disconnect()
    }

    deinit { pending.cancel() }

    private struct Hello: Decodable { let output_updates: Bool? }
    private struct Offer: Decodable { let key: String }
    private struct Update: Decodable { let changed: Bool }
}

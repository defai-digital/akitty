import Foundation
import Network

struct ConnectionID: Hashable, Sendable {
    let rawValue: UInt64
}

/// Routes parsed requests and WebSocket messages. Every method runs on the server's serial queue.
protocol RemoteLoopbackServerDelegate: AnyObject {
    func handle(request: RemoteHTTPRequest) -> Data
    func shouldUpgrade(request: RemoteHTTPRequest) -> Bool
    func didOpenWebSocket(id: ConnectionID)
    func didReceiveText(id: ConnectionID, _ text: String)
    func didReceiveBinary(id: ConnectionID, _ data: Data)
    func didCloseWebSocket(id: ConnectionID)
}

/// Loopback-only HTTP/WebSocket listener for one Remote Control share. All socket state lives on
/// `queue`; `send` and `close` hop onto it so outbound frames stay ordered per connection.
final class RemoteLoopbackServer: @unchecked Sendable {
    static let maxConnections = 16
    static let maxRequestBytes = 16 * 1024
    static let httpTimeout: TimeInterval = 10
    static let drainTimeout: TimeInterval = 2
    private static let portRetryDelay: TimeInterval = 0.1
    private static let maxPortAttempts = 10

    private let queue = DispatchQueue(label: "com.defai.akitty.remote.loopback")
    private weak var delegate: RemoteLoopbackServerDelegate?
    private var listener: NWListener?
    private var requestedPort: UInt16?
    private var portAttempts = 0
    private var retryGeneration = 0
    private var retryItem: DispatchWorkItem?
    private var connections: [ConnectionID: Connection] = [:]
    private var nextID: UInt64 = 1
    private var started = false
    private var readyHandler: ((Result<UInt16, Error>) -> Void)?
    private var readyCalled = false

    private final class Connection {
        let id: ConnectionID
        let network: NWConnection
        var buffer = Data()
        var isWebSocket = false
        var finished = false
        var stopping = false
        var closeAfterSend = false
        var outbound: [Data] = []
        var sending = false
        var httpTimer: DispatchWorkItem?
        var closeNotified = false

        init(id: ConnectionID, network: NWConnection) {
            self.id = id
            self.network = network
        }
    }

    init(delegate: RemoteLoopbackServerDelegate? = nil) {
        self.delegate = delegate
    }

    func setDelegate(_ delegate: RemoteLoopbackServerDelegate?) {
        queue.async { [weak self] in self?.delegate = delegate }
    }

    func start(port: UInt16? = nil, ready: @escaping (Result<UInt16, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.readyHandler = ready
            self.readyCalled = false
            self.requestedPort = port
            self.portAttempts = 1
            self.retryGeneration &+= 1
            self.makeListener()
        }
    }

    private func makeListener() {
        do {
            let parameters = NWParameters.tcp
            let endpointPort: NWEndpoint.Port
            if let port = requestedPort {
                endpointPort = NWEndpoint.Port(rawValue: port) ?? .any
            } else {
                endpointPort = .any
            }
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
            parameters.acceptLocalOnly = true
            parameters.allowLocalEndpointReuse = false
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener else { return }
                self.listenerStateChanged(state, for: listener)
            }
            listener.newConnectionHandler = { [weak self] network in
                self?.accept(network)
            }
            listener.start(queue: self.queue)
        } catch {
            started = false
            finishReady(.failure(error))
        }
    }

    /// Queued frames still go out. The owner usually releases the server right after this call, so
    /// the queue holds it until they are written, or until `drainTimeout` for a peer that stopped reading.
    func stop() {
        queue.async { [self] in
            stopOnQueue()
            queue.asyncAfter(deadline: .now() + Self.drainTimeout) { [self] in
                for connection in Array(connections.values) { connectionClosed(connection) }
            }
        }
    }

    /// Send one WebSocket frame. Ignored after close or shutdown was requested.
    func send(_ data: Data, as opcode: RemoteWebSocket.Opcode, on id: ConnectionID) {
        queue.async { [weak self] in
            guard let self, let connection = self.connections[id], connection.isWebSocket, !connection.finished else { return }
            self.enqueue(RemoteWebSocket.encode(opcode, data), on: connection)
        }
    }

    /// Send a WebSocket close frame and cancel the connection once the frame is written.
    func close(_ id: ConnectionID, code: UInt16, reason: String) {
        queue.async { [weak self] in
            guard let self, let connection = self.connections[id], connection.isWebSocket, !connection.finished else { return }
            self.closeWebSocket(connection, code: code, reason: reason)
        }
    }

    private func listenerStateChanged(_ state: NWListener.State, for listener: NWListener) {
        guard self.listener === listener else { return }
        switch state {
        case .ready:
            guard let port = listener.port?.rawValue else { return }
            finishReady(.success(port))
        case .waiting(let error):
            // A fixed port in use arrives as `.waiting` (EADDRINUSE); retry briefly before failing.
            guard requestedPort != nil, !readyCalled else { break }
            handleStartFailure(error, listener: listener)
        case .failed(let error):
            handleStartFailure(error, listener: listener)
        case .cancelled:
            break
        default:
            break
        }
    }

    private func handleStartFailure(_ error: Error, listener: NWListener) {
        if requestedPort != nil, !readyCalled, Self.isAddressInUse(error), portAttempts < Self.maxPortAttempts {
            // A listener cancelled just before can leave a fixed port busy for a few milliseconds.
            self.listener = nil
            listener.cancel()
            portAttempts += 1
            retryGeneration &+= 1
            let generation = retryGeneration
            let item = DispatchWorkItem { [weak self] in self?.retryListenerStart(generation: generation) }
            retryItem?.cancel()
            retryItem = item
            queue.asyncAfter(deadline: .now() + Self.portRetryDelay, execute: item)
            return
        }
        finishReady(.failure(error))
        stopOnQueue()
    }

    private func retryListenerStart(generation: Int) {
        guard generation == retryGeneration else { return }
        retryItem = nil
        guard started, !readyCalled, requestedPort != nil else { return }
        makeListener()
    }

    static func isAddressInUse(_ error: Error) -> Bool {
        if let networkError = error as? NWError, case let .posix(code) = networkError {
            return code == .EADDRINUSE
        }
        let nsError = error as NSError
        return nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(POSIXErrorCode.EADDRINUSE.rawValue)
    }

    private func finishReady(_ result: Result<UInt16, Error>) {
        guard !readyCalled else { return }
        readyCalled = true
        let handler = readyHandler
        readyHandler = nil
        handler?(result)
    }

    private func accept(_ network: NWConnection) {
        guard started, connections.count < Self.maxConnections else {
            network.cancel()
            return
        }
        let id = ConnectionID(rawValue: nextID)
        nextID += 1
        let connection = Connection(id: id, network: network)
        connections[id] = connection
        network.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled:
                self.queue.async { self.connectionClosed(connection) }
            default:
                break
            }
        }
        network.start(queue: queue)
        scheduleHTTPTimeout(connection)
        receive(connection)
    }

    private func scheduleHTTPTimeout(_ connection: Connection) {
        let item = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection, !connection.isWebSocket, !connection.finished else { return }
            self.connectionClosed(connection)
        }
        connection.httpTimer = item
        queue.asyncAfter(deadline: .now() + Self.httpTimeout, execute: item)
    }

    private func stopOnQueue() {
        retryItem?.cancel()
        retryItem = nil
        retryGeneration &+= 1
        portAttempts = 0
        listener?.cancel()
        listener = nil
        requestedPort = nil
        started = false
        readyHandler = nil
        for connection in connections.values {
            connection.stopping = true
            connection.httpTimer?.cancel()
            connection.httpTimer = nil
            if connection.outbound.isEmpty && !connection.sending {
                connectionClosed(connection)
            } else {
                pump(connection)
            }
        }
    }

    private func receive(_ connection: Connection) {
        guard !connection.finished, !connection.closeAfterSend else { return }
        connection.network.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestBytes) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection else { return }
            self.queue.async {
                guard !connection.finished else { return }
                if let data, !data.isEmpty { connection.buffer.append(data) }
                if connection.isWebSocket {
                    self.processWebSocket(connection)
                } else if !connection.buffer.isEmpty {
                    self.processHTTP(connection)
                }
                if connection.finished { return }
                if error != nil {
                    self.connectionClosed(connection)
                    return
                }
                if isComplete {
                    // A queued response, close frame or drain still flushes before cancel.
                    if !connection.closeAfterSend { self.connectionClosed(connection) }
                    return
                }
                if !connection.closeAfterSend { self.receive(connection) }
            }
        }
    }

    private func processHTTP(_ connection: Connection) {
        switch RemoteHTTP.parse(connection.buffer) {
        case .incomplete:
            if connection.buffer.count > Self.maxRequestBytes {
                connectionClosed(connection)
            }
        case .invalid:
            connection.httpTimer?.cancel()
            connection.httpTimer = nil
            enqueue(badRequest(), on: connection, closeAfter: true)
        case let .request(request, consumed):
            connection.httpTimer?.cancel()
            connection.httpTimer = nil
            if RemoteWebSocket.isUpgrade(request) {
                guard delegate?.shouldUpgrade(request: request) == true else {
                    let response = delegate?.handle(request: request) ?? Self.errorResponse(400, "Bad Request")
                    enqueue(response, on: connection, closeAfter: true)
                    return
                }
                guard let key = request.headers["sec-websocket-key"], let accept = RemoteWebSocket.acceptValue(forKey: key) else {
                    enqueue(badRequest(), on: connection, closeAfter: true)
                    return
                }
                connection.isWebSocket = true
                connection.buffer = Data(connection.buffer.dropFirst(consumed))
                enqueue(RemoteWebSocket.upgradeResponse(acceptValue: accept), on: connection)
                delegate?.didOpenWebSocket(id: connection.id)
                if !connection.buffer.isEmpty { processWebSocket(connection) }
            } else {
                let response = delegate?.handle(request: request) ?? Self.errorResponse(500, "Internal Server Error")
                enqueue(response, on: connection, closeAfter: true)
            }
        }
    }

    private func processWebSocket(_ connection: Connection) {
        while !connection.finished, !connection.closeAfterSend {
            switch RemoteWebSocket.decode(connection.buffer) {
            case .incomplete:
                return
            case let .failure(code):
                closeWebSocket(connection, code: code, reason: "")
                return
            case let .frame(opcode, payload, consumed):
                connection.buffer = Data(connection.buffer.dropFirst(consumed))
                switch opcode {
                case .text:
                    delegate?.didReceiveText(id: connection.id, String(decoding: payload, as: UTF8.self))
                case .binary:
                    delegate?.didReceiveBinary(id: connection.id, payload)
                case .ping:
                    enqueue(RemoteWebSocket.encode(.pong, payload), on: connection)
                case .pong:
                    break
                case .close:
                    closeWebSocket(connection, code: Self.closeCode(in: payload), reason: "")
                    return
                default:
                    closeWebSocket(connection, code: 1003, reason: "")
                    return
                }
            }
        }
    }

    private func closeWebSocket(_ connection: Connection, code: UInt16, reason: String) {
        guard !connection.finished, !connection.closeAfterSend else { return }
        enqueue(RemoteWebSocket.encode(.close, RemoteWebSocket.closePayload(code: code, reason: reason)), on: connection, closeAfter: true)
    }

    private func enqueue(_ data: Data, on connection: Connection, closeAfter: Bool = false) {
        guard !connection.finished, !connection.closeAfterSend else { return }
        connection.outbound.append(data)
        if closeAfter { connection.closeAfterSend = true }
        pump(connection)
    }

    private func pump(_ connection: Connection) {
        if connection.finished { return }
        guard !connection.sending, !connection.outbound.isEmpty else {
            if connection.outbound.isEmpty && !connection.sending && (connection.closeAfterSend || connection.stopping) {
                connectionClosed(connection)
            }
            return
        }
        connection.sending = true
        let data = connection.outbound.removeFirst()
        connection.network.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection else { return }
            self.queue.async {
                connection.sending = false
                if error != nil {
                    self.connectionClosed(connection)
                } else {
                    self.pump(connection)
                }
            }
        })
    }

    private func connectionClosed(_ connection: Connection) {
        guard !connection.finished else { return }
        connection.finished = true
        connection.httpTimer?.cancel()
        connection.httpTimer = nil
        connection.outbound.removeAll()
        connections.removeValue(forKey: connection.id)
        if connection.isWebSocket && !connection.closeNotified {
            connection.closeNotified = true
            delegate?.didCloseWebSocket(id: connection.id)
        }
        connection.network.cancel()
    }

    private static func closeCode(in payload: Data) -> UInt16 {
        guard payload.count >= 2 else { return 1000 }
        let bytes = Array(payload.prefix(2))
        let code = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        switch code {
        case 1000...1003, 1007...1014, 3000...4999: return code
        default: return 1002
        }
    }

    private func badRequest() -> Data {
        Self.errorResponse(400, "Bad Request")
    }

    private static func errorResponse(_ status: Int, _ reason: String) -> Data {
        RemoteHTTP.response(status: status, reason: reason, contentType: "text/plain; charset=utf-8",
                            body: Data("\(reason)\n".utf8))
    }
}

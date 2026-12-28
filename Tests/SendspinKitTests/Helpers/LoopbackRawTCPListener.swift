import Foundation
import Network

/// A TCP listener bound to 127.0.0.1 that records each accepted connection's bytes in accept order.
/// Accepts and receives share one serial queue. A non-nil `response` answers each connection's
/// first complete HTTP request head once, then ends the write side.
final class LoopbackRawTCPListener: @unchecked Sendable {
    private struct State {
        var listener: NWListener?
        var startContinuation: CheckedContinuation<UInt16, Error>?
        var connections: [NWConnection] = []
        var receivedBytes: [Data] = []
        var answeredConnections: Set<Int> = []
        var responsesIssued = 0
        var responsesSent = 0
        var isStopped = false
    }

    private static let requestHeadTerminator = Data("\r\n\r\n".utf8)
    private static let receiveChunkLimit = 4_096

    private let response: Data?
    private let queue = DispatchQueue(label: "loopback.raw-tcp.listener")
    private let lock = NSLock()
    private var state = State()

    /// One buffer per accepted connection, in the order the listener delivered them.
    var receivedBytes: [Data] {
        lock.withLock { state.receivedBytes }
    }

    /// Counted before the response is handed to the connection, so it precedes the peer reading it.
    var responsesIssued: Int {
        lock.withLock { state.responsesIssued }
    }

    /// Counted when the network stack reports the response processed without error.
    var responsesSent: Int {
        lock.withLock { state.responsesSent }
    }

    /// - Parameter response: bytes that answer a complete request head; `nil` reads and never answers.
    init(response: Data? = nil) {
        self.response = response
    }

    /// Starts listening on an ephemeral 127.0.0.1 port and returns it once the listener is ready.
    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.acceptLocalOnly = true
        // Binds the socket address itself to loopback; the interface requirement alone leaves a wildcard bind.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] listenerState in
            self?.handleListenerState(listenerState)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let canStart = lock.withLock {
                guard !state.isStopped, state.listener == nil else { return false }
                state.listener = listener
                state.startContinuation = continuation
                return true
            }
            guard canStart else {
                continuation.resume(throwing: CancellationError())
                return
            }
            listener.start(queue: queue)
        }
    }

    /// Cancels the listener and every accepted connection. Idempotent, and safe before `start()`.
    func stop() {
        let (listener, connections) = lock.withLock {
            state.isStopped = true
            let owned = (state.listener, state.connections)
            state.listener = nil
            state.connections = []
            return owned
        }
        listener?.cancel()
        for connection in connections {
            connection.cancel()
        }
    }

    private func handleListenerState(_ listenerState: NWListener.State) {
        let result: Result<UInt16, Error>
        switch listenerState {
        case .ready:
            if let port = lock.withLock({ state.listener?.port?.rawValue }) {
                result = .success(port)
            } else {
                result = .failure(CancellationError())
            }
        case let .failed(error), let .waiting(error):
            result = .failure(error)
        case .cancelled:
            result = .failure(CancellationError())
        case .setup:
            return
        @unknown default:
            return
        }
        let continuation = lock.withLock {
            let pending = state.startContinuation
            state.startContinuation = nil
            return pending
        }
        continuation?.resume(with: result)
    }

    private func accept(_ connection: NWConnection) {
        let index: Int? = lock.withLock {
            guard !state.isStopped else { return nil }
            state.connections.append(connection)
            state.receivedBytes.append(Data())
            return state.receivedBytes.count - 1
        }
        guard let index else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        receive(on: connection, index: index)
    }

    private func receive(on connection: NWConnection, index: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveChunkLimit) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, recordAndClaimResponse(data, index: index), let response {
                connection.send(
                    content: response,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] sendError in
                        guard sendError == nil, let self else { return }
                        lock.withLock { state.responsesSent += 1 }
                    }
                )
            }
            guard !isComplete, error == nil else { return }
            receive(on: connection, index: index)
        }
    }

    /// Appends `data` to the connection's buffer. Returns `true` the first time that buffer holds
    /// a complete request head on a listener that answers.
    private func recordAndClaimResponse(_ data: Data, index: Int) -> Bool {
        lock.withLock {
            state.receivedBytes[index].append(data)
            guard response != nil, !state.answeredConnections.contains(index),
                  state.receivedBytes[index].range(of: Self.requestHeadTerminator) != nil else {
                return false
            }
            state.answeredConnections.insert(index)
            state.responsesIssued += 1
            return true
        }
    }
}

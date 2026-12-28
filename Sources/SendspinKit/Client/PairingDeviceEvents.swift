import Foundation

final class PairingDeviceEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<PairingDeviceEvent>.Continuation] = [:]
    private var window: PairingWindowSnapshot?
    private var hold: PairingOutputHoldSnapshot?
    private var finished = false

    func subscribe() -> AsyncStream<PairingDeviceEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<PairingDeviceEvent>.makeStream()
        continuation.onTermination = { [weak self] _ in self?.remove(id) }
        let shouldFinish = lock.withLock {
            guard !finished else { return true }
            subscribers[id] = continuation
            if let hold {
                continuation.yield(.outputHoldChanged(hold))
            }
            if let window {
                continuation.yield(.windowChanged(window))
            }
            return false
        }
        if shouldFinish {
            continuation.finish()
        }
        return stream
    }

    func publish(_ event: PairingDeviceEvent) {
        lock.withLock {
            guard !finished else { return }
            switch event {
            case let .windowChanged(value): window = value
            case let .outputHoldChanged(value): hold = value
            }
            for subscriber in subscribers.values {
                subscriber.yield(event)
            }
        }
    }

    func finish() {
        let continuations = lock.withLock {
            finished = true
            let continuations = Array(subscribers.values)
            subscribers.removeAll()
            return continuations
        }
        for continuation in continuations {
            continuation.finish()
        }
    }

    private func remove(_ id: UUID) {
        lock.withLock { _ = subscribers.removeValue(forKey: id) }
    }
}

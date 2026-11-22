import Foundation

final class AudioSubmissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var closed = false
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var operationActive = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    func acquireOperation() async {
        await withCheckedContinuation { continuation in
            let acquired = lock.withLock {
                if operationActive {
                    operationWaiters.append(continuation)
                    return false
                }
                operationActive = true
                return true
            }
            if acquired {
                continuation.resume()
            }
        }
    }

    func releaseOperation() {
        let next = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !operationWaiters.isEmpty else {
                operationActive = false
                return nil
            }
            return operationWaiters.removeFirst()
        }
        next?.resume()
    }

    func begin() -> UInt64? {
        lock.withLock {
            guard !closed else { return nil }
            active += 1
            return generation
        }
    }

    func isCurrent(_ ticket: UInt64) -> Bool {
        lock.withLock { !closed && ticket == generation }
    }

    /// The owner retains its ticket through enqueue; close acknowledges only after end(),
    /// including calls that crossed a generation check before close acquired the lock.
    func submit(_ ticket: UInt64, process: () -> Void, enqueue: () -> Void) {
        guard isCurrent(ticket) else { return }
        process()
        guard isCurrent(ticket) else { return }
        enqueue()
    }

    func end() {
        let completions = lock.withLock {
            active -= 1
            guard active == 0 else { return [CheckedContinuation<Void, Never>]() }
            let completions = waiters
            waiters.removeAll()
            return completions
        }
        for completion in completions {
            completion.resume()
        }
    }

    func close() {
        lock.withLock {
            closed = true
            generation &+= 1
        }
    }

    func waitUntilIdle() async {
        await withCheckedContinuation { continuation in
            let idle = lock.withLock {
                guard active > 0 else { return true }
                waiters.append(continuation)
                return false
            }
            if idle {
                continuation.resume()
            }
        }
    }

    var pendingAcknowledgements: Int {
        lock.withLock { waiters.count }
    }

    var authority: UInt64 {
        lock.withLock { generation }
    }

    func hasAuthority(_ lease: UInt64) -> Bool {
        lock.withLock { generation == lease }
    }

    @discardableResult
    func reopen(ifAuthorized lease: UInt64) -> Bool {
        lock.withLock {
            guard generation == lease else { return false }
            closed = false
            return true
        }
    }

    func reopen() {
        _ = reopen(ifAuthorized: authority)
    }
}

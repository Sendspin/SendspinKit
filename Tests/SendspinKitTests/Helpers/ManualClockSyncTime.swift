import Foundation
import os

final class ManualClockSyncTime: Sendable {
    private struct Waiter {
        let deadline: Int64
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Int64 = 1_000_000
        var waiters: [UUID: Waiter] = [:]
        var cancelled: Set<UUID> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var now: Int64 {
        state.withLock { $0.now }
    }

    var waiterCount: Int {
        state.withLock { $0.waiters.count }
    }

    func advance(to now: Int64) {
        let ready = state.withLock { state in
            precondition(now >= state.now)
            state.now = now
            let ready = state.waiters.filter { $0.value.deadline <= now }
            for identifier in ready.keys {
                state.waiters.removeValue(forKey: identifier)
            }
            return Array(ready.values)
        }
        for waiter in ready {
            waiter.continuation.resume()
        }
    }

    func sleep(until deadline: Int64) async throws {
        let identifier = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.withLock { state in
                    if state.cancelled.remove(identifier) != nil || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if deadline <= state.now {
                        continuation.resume()
                    } else {
                        state.waiters[identifier] = Waiter(deadline: deadline, continuation: continuation)
                    }
                }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                if let waiter = state.waiters.removeValue(forKey: identifier) {
                    return waiter
                }
                state.cancelled.insert(identifier)
                return nil
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }
}

// ABOUTME: Drives startup deadlines independently of wall-clock scheduling.
// ABOUTME: Keeps server mapping, release selection, and deadline sleeps on one time base.
import Foundation
import os
@testable import SendspinKit

final class VirtualStartupClock: Sendable {
    let anchor = MonotonicClock.absoluteMicroseconds()
    private let time: OSAllocatedUnfairLock<Int64>
    private let gate = SleepGate()
    private let deviceLiveGate = SleepGate()

    func expireDeviceLiveTimeout() async {
        await deviceLiveGate.release()
    }

    init() {
        time = OSAllocatedUnfairLock(initialState: anchor)
    }

    func now() -> Int64 {
        time.withLock { $0 }
    }

    /// Advance runs only after gated sleeps are released so sleepers observe every clock change.
    func advance(to timestamp: Int64) {
        time.withLock { $0 = max($0, anchor + timestamp) }
    }

    func sleep(_ duration: Duration) async throws {
        await gate.wait()
        try Task.checkCancellation()
        advanceBySleep(duration)
    }

    func deviceLiveSleep(_ duration: Duration) async throws {
        await deviceLiveGate.wait()
        await deviceLiveGate.reset()
        try Task.checkCancellation()
        advanceBySleep(duration)
    }

    private func advanceBySleep(_ duration: Duration) {
        let components = duration.components
        let microseconds = components.seconds * 1_000_000 + components.attoseconds / 1_000_000_000_000
        // The final approach advances with the sleep, so the yield loop observes its target
        // without requiring polling to move virtual time.
        time.withLock { $0 += microseconds + AudioEngine.startupSpinThresholdUs }
    }

    func releaseSleeps() async {
        await gate.release()
    }

    /// Poll `condition` while released sleeps walk virtual time toward stream `timestamp`.
    /// `audioProcessingBudget` bounds each stretch in which virtual time stands still, so the
    /// wait is not charged at once for scheduling every re-check sleep along the way.
    func waitUntil(
        advancingTo timestamp: Int64,
        pollInterval: Duration = .milliseconds(10),
        _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let wallClock = ContinuousClock()
        let target = anchor + timestamp
        var observed = now()
        var deadline = wallClock.now + audioProcessingBudget
        while true {
            if await condition() {
                return true
            }
            let current = now()
            if current > observed, observed < target {
                deadline = wallClock.now + audioProcessingBudget
            } else if wallClock.now >= deadline {
                return false
            }
            observed = current
            try? await Task.sleep(for: pollInterval)
        }
    }

    private actor SleepGate {
        private var released = false
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

        func wait() async {
            guard !released else { return }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled || released {
                        continuation.resume()
                    } else {
                        waiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }

        private func cancel(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume()
        }

        func reset() {
            released = false
        }

        func release() {
            released = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending.values {
                waiter.resume()
            }
        }
    }
}

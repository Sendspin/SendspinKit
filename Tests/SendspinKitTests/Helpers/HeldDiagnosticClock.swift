@testable import SendspinKit

actor HeldDiagnosticClock: ClockSyncProtocol {
    let hasSynced = false
    private var continuation: CheckedContinuation<Void, Error>?
    private(set) var entered = false

    func processServerTime(clientTransmitted _: Int64, serverReceived _: Int64, serverTransmitted _: Int64, clientReceived _: Int64) {}
    func serverTimeToLocal(_ time: Int64) -> Int64 {
        time
    }

    func localTimeToServer(_ time: Int64) -> Int64 {
        time
    }

    func snapshot() -> TimeFilterSnapshot? {
        nil
    }

    /// Holds the read until `release()`, then reports one accepted sample.
    func diagnosticSnapshot() async -> ClockSynchronizer.DiagnosticSnapshot? {
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { continuation in
                    self.continuation = continuation
                    entered = true
                }
            } onCancel: {
                Task { await self.cancel() }
            }
        } catch {
            return nil
        }
        return .oneAcceptedSample
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }

    private func cancel() {
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
}

import Foundation

actor AdmissionSuspensionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    private(set) var requestedDuration: Duration?

    func sleep(_ duration: Duration) async throws {
        requestedDuration = duration
        await wait()
        try Task.checkCancellation()
    }

    private var released = false

    func wait() async {
        entered = true
        await withTaskCancellationHandler {
            guard !Task.isCancelled, !released else { return }
            await withCheckedContinuation { continuation = $0 }
        } onCancel: {
            Task { await self.release() }
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

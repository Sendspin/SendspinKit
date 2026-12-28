@testable import SendspinKit

extension ClockSynchronizer.DiagnosticSnapshot {
    /// Diagnostics for a clock double that models one accepted measurement.
    static var oneAcceptedSample: Self {
        Self(offset: 0, rtt: 0, rawRtt: 0, rawRttWasRejected: false, drift: 0, estimatedError: 0, sampleCount: 1)
    }
}

extension SendspinConnection {
    func completeTestClockBurst() async {
        for _ in 0 ..< ClockSyncBurstStateMachine.requestCount {
            var transmitted: Int64?
            for _ in 0 ..< 100_000 {
                transmitted = clockBurst.pendingT1
                if transmitted != nil {
                    break
                }
                await Task.yield()
            }
            guard let transmitted else { return }
            await handleServerTime(
                ServerTimeMessage(payload: ServerTimePayload(
                    clientTransmitted: transmitted, serverReceived: transmitted + 1, serverTransmitted: transmitted + 1
                )), clientReceived: transmitted + 2
            )
        }
        for _ in 0 ..< 100_000 {
            if clockBurst.started == nil {
                return
            }
            await Task.yield()
        }
    }

    /// Non-synchronization fixtures use their injected clock double's established
    /// model without fabricating an unsolicited server/time wire response.
    func establishTestClockSync() async {
        try? await sendClientState()
        await applyClockSample(
            ServerTimeMessage(payload: ServerTimePayload(clientTransmitted: 0, serverReceived: 0, serverTransmitted: 0)),
            clientReceived: 0
        )
    }
}

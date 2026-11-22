import Foundation
@testable import SendspinKit
import Testing

struct ReceiveTimestampTests {
    @Test("Presentation delivery time converts to raw T4 through the fixed anchor")
    func presentationStampConvertsToT4Domain() async throws {
        let clock = ReceiveRecordingClock()
        let time = ManualClockSyncTime()
        let fixture = try await makeEstablishedConnection(
            clock: clock, clockSyncNow: { time.now }, clockSyncSleep: { try await time.sleep(until: $0) }
        )
        let connection = fixture.connection
        let rawT4 = time.now + 2
        for index in 0 ..< ClockSyncBurstStateMachine.requestCount {
            try #require(await waitUntil { await connection.clockBurst.pendingT1 != nil })
            let transmitted = try #require(await connection.clockBurst.pendingT1)
            let received = transmitted + (index == 0 ? 2 : 20)
            let delivered = PresentationInstant(rawMicroseconds: MonotonicClock.epochAnchorMicroseconds + received)
            let reply = ServerTimeMessage(payload: ServerTimePayload(
                clientTransmitted: transmitted, serverReceived: transmitted + 1, serverTransmitted: transmitted + 1
            ))
            var payload = Data([NoiseFrameType.json])
            try payload.append(JSONEncoder().encode(reply))
            time.advance(to: received)
            try await fixture.server.sendEncrypted(payload, receivedAt: [delivered])
            try #require(await waitUntil { await connection.clockBurst.pendingT1 != transmitted })
        }
        #expect(await waitUntil(timeout: .seconds(2)) { await clock.received != nil })
        #expect(await clock.received == rawT4)
        #expect(await clock.feedCount == 1)
        await connection.shutdown()
    }
}

private actor ReceiveRecordingClock: ClockSyncProtocol {
    var received: Int64?
    var feedCount = 0
    var hasSynced: Bool {
        false
    }

    func processServerTime(clientTransmitted _: Int64, serverReceived _: Int64, serverTransmitted _: Int64, clientReceived: Int64) {
        received = clientReceived
        feedCount += 1
    }

    func serverTimeToLocal(_ serverTime: Int64) -> Int64 {
        serverTime
    }

    func localTimeToServer(_ localTime: Int64) -> Int64 {
        localTime
    }

    func snapshot() -> TimeFilterSnapshot? {
        nil
    }

    func diagnosticSnapshot() -> ClockSynchronizer.DiagnosticSnapshot? {
        nil
    }
}

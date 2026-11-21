import Foundation
@testable import SendspinKit
import Testing

struct ReceiveTimestampTests {
    @Test("Presentation delivery time converts to raw T4 through the fixed anchor")
    func presentationStampConvertsToT4Domain() async throws {
        let clock = ReceiveRecordingClock()
        let fixture = try await makeEstablishedConnection(clock: clock)
        let rawT4: Int64 = 123_456
        let delivered = PresentationInstant(rawMicroseconds: MonotonicClock.epochAnchorMicroseconds + rawT4)
        let reply = ServerTimeMessage(payload: ServerTimePayload(
            clientTransmitted: 100_000,
            serverReceived: 110_000,
            serverTransmitted: 111_000
        ))
        var payload = Data([NoiseFrameType.json])
        try payload.append(JSONEncoder().encode(reply))
        try await fixture.server.sendEncrypted(payload, receivedAt: [delivered])
        #expect(await waitUntil(timeout: .seconds(2)) { await clock.received != nil })
        #expect(await clock.received == rawT4)
        await fixture.connection.shutdown()
    }
}

private actor ReceiveRecordingClock: ClockSyncProtocol {
    var received: Int64?
    var hasSynced: Bool {
        false
    }

    func processServerTime(clientTransmitted _: Int64, serverReceived _: Int64, serverTransmitted _: Int64, clientReceived: Int64) {
        received = clientReceived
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

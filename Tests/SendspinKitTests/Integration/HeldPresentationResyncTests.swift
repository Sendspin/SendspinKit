import Foundation
@testable import SendspinKit
import Testing

/// Metadata that arrives before the clock syncs is converted with a zero offset, which can
/// put it days in the future. The first sync must recompute its due time.
@Suite(.serialized)
struct HeldPresentationResyncTests {
    @Test("metadata held by an unsynced clock applies once the clock syncs")
    func heldMetadataAppliesAfterFirstSync() async throws {
        let clock = SwitchableClock()
        let now: Int64 = 1_000
        let fixture = try await makeEstablishedConnection(
            clock: clock, activeRoles: [.metadataV1], roles: [.metadataV1],
            scheduleNow: { now }, scheduleSleep: { _ in try await Task.sleep(for: .seconds(3_600)) }
        )
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(
            metadata: ServerMetadataState(timestamp: 500, title: .value("mid-track"))
        )))
        #expect(await fixture.connection.metadataPending != nil, "unsynced conversion puts it far ahead")
        #expect(await fixture.connection.currentMetadata == nil)

        await clock.sync()
        await fixture.connection.rescheduleHeldPresentation()
        #expect(await fixture.connection.metadataPending == nil)
        #expect(await fixture.connection.currentMetadata?.title == "mid-track")
        await fixture.connection.shutdown()
    }

    @Test("metadata still in the future after sync stays held at its new due time")
    func futureMetadataIsRescheduled() async throws {
        let clock = SwitchableClock()
        let now: Int64 = 1_000
        let fixture = try await makeEstablishedConnection(
            clock: clock, activeRoles: [.metadataV1], roles: [.metadataV1],
            scheduleNow: { now }, scheduleSleep: { _ in try await Task.sleep(for: .seconds(3_600)) }
        )
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(
            metadata: ServerMetadataState(timestamp: 1_500, title: .value("next"))
        )))
        await clock.sync()
        await fixture.connection.rescheduleHeldPresentation()
        #expect(await fixture.connection.metadataPending?.localDisplayTime == 1_500)
        #expect(await fixture.connection.currentMetadata == nil)
        await fixture.connection.shutdown()
    }
}

/// Unsynced: server time maps a long way ahead. Synced: identity.
private actor SwitchableClock: ClockSyncProtocol {
    private(set) var hasSynced = false
    func sync() {
        hasSynced = true
    }

    func processServerTime(clientTransmitted _: Int64, serverReceived _: Int64, serverTransmitted _: Int64, clientReceived _: Int64) {}
    func serverTimeToLocal(_ serverTime: Int64) -> Int64 {
        hasSynced ? serverTime : serverTime + 86_400_000_000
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

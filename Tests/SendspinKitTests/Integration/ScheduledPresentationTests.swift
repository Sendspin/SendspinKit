import Foundation
@testable import SendspinKit
import Testing

@Suite(.serialized)
struct ScheduledPresentationTests {
    private static let establishedTitle = "established"
    private static let establishedColor = SendspinColor(red: 9, green: 9, blue: 9)

    /// Gives the role a current state, so a later future-timestamped object is scheduled instead of applied as the first.
    private func establishCurrentState(
        on connection: SendspinConnection, at timestamp: Int64, metadata: Bool = false, color: Bool = false
    ) async {
        await connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(
            metadata: metadata ? ServerMetadataState(timestamp: timestamp, title: Self.establishedTitle) : nil,
            color: color ? ServerColorState(timestamp: timestamp, primary: Self.establishedColor) : nil
        )))
    }

    private func futureState(timestamp: Int64, title: String, color: SendspinColor) -> ServerStateMessage {
        ServerStateMessage(payload: ServerStatePayload(
            metadata: ServerMetadataState(timestamp: timestamp, title: title),
            color: ServerColorState(timestamp: timestamp, primary: color)
        ))
    }

    private func metadataAndColorConnection(
        schedule: ManualTestClock, sleeper: ScheduledTestSleeper
    ) async throws -> EstablishedConnectionFixture {
        try await makeEstablishedConnection(
            clock: ScheduledTestClock(), activeRoles: [.metadataV1, .colorV1], roles: [.metadataV1, .colorV1],
            scheduleNow: { schedule.now }, scheduleSleep: { duration in try await sleeper.sleep(duration) }
        )
    }

    @Test("the first metadata and color objects apply at once on the wire; later future ones are scheduled")
    func firstObjectAppliesImmediatelyAndLaterFutureObjectsAreScheduled() async throws {
        let schedule = ManualTestClock(now: 0)
        let sleeper = ScheduledTestSleeper()
        let fixture = try await metadataAndColorConnection(schedule: schedule, sleeper: sleeper)
        let connection = fixture.connection
        let first = SendspinColor(red: 1, green: 1, blue: 1)
        let later = SendspinColor(red: 2, green: 2, blue: 2)
        let firstState = futureState(timestamp: 200, title: "first", color: first)
        try await fixture.server.injectText(#require(String(data: JSONEncoder().encode(firstState), encoding: .utf8)))

        #expect(await waitUntil { await connection.currentMetadata?.title == "first" })
        #expect(await waitUntil { await connection.currentColorState?.primary == first })
        #expect(await connection.metadataPending == nil)
        #expect(await connection.colorPending == nil)
        #expect(await sleeper.waitingCount == 0)

        await connection.handleServerState(futureState(timestamp: 300, title: "later", color: later))
        #expect(await waitUntil { await sleeper.waitingCount == 2 })
        #expect(await connection.metadataPending?.metadata.title == "later")
        #expect(await connection.colorPending?.color.primary == later)
        #expect(await connection.currentMetadata?.title == "first")
        #expect(await connection.currentColorState?.primary == first)
        await connection.shutdown()
    }

    @Test("a re-added role applies its first object at once")
    func reAddedRoleAppliesItsFirstObjectImmediately() async throws {
        let schedule = ManualTestClock(now: 0)
        let sleeper = ScheduledTestSleeper()
        let fixture = try await metadataAndColorConnection(schedule: schedule, sleeper: sleeper)
        let connection = fixture.connection
        await establishCurrentState(on: connection, at: 0, metadata: true, color: true)
        await connection.handleServerActivate(ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.playback], activeRoles: []
        )))
        await connection.handleServerActivate(ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.playback], activeRoles: [.metadataV1, .colorV1]
        )))
        let readded = SendspinColor(red: 3, green: 3, blue: 3)

        await connection.handleServerState(futureState(timestamp: 200, title: "re-added", color: readded))

        #expect(await connection.currentMetadata?.title == "re-added")
        #expect(await connection.currentColorState?.primary == readded)
        #expect(await connection.metadataPending == nil)
        #expect(await connection.colorPending == nil)
        #expect(await sleeper.waitingCount == 0)
        await connection.shutdown()
    }

    @Test("an activation that leaves a role active does not make its next object a first one")
    func unchangedRoleStillSchedulesAfterActivation() async throws {
        let schedule = ManualTestClock(now: 0)
        let sleeper = ScheduledTestSleeper()
        let fixture = try await metadataAndColorConnection(schedule: schedule, sleeper: sleeper)
        let connection = fixture.connection
        await establishCurrentState(on: connection, at: 0, metadata: true, color: true)
        await connection.handleServerActivate(ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.playback], activeRoles: [.metadataV1, .colorV1]
        )))
        let scheduled = SendspinColor(red: 4, green: 4, blue: 4)

        await connection.handleServerState(futureState(timestamp: 200, title: "scheduled", color: scheduled))

        #expect(await waitUntil { await sleeper.waitingCount == 2 })
        #expect(await connection.metadataPending?.metadata.title == "scheduled")
        #expect(await connection.colorPending?.color.primary == scheduled)
        #expect(await connection.currentMetadata?.title == Self.establishedTitle)
        #expect(await connection.currentColorState?.primary == Self.establishedColor)
        await connection.shutdown()
    }

    @Test("a re-handshake that leaves a role active does not make its next object a first one")
    func unchangedRoleStillSchedulesAfterRehandshake() async throws {
        let schedule = ManualTestClock(now: 0)
        let sleeper = ScheduledTestSleeper()
        let fixture = try await metadataAndColorConnection(schedule: schedule, sleeper: sleeper)
        let connection = fixture.connection
        let server = fixture.server
        await establishCurrentState(on: connection, at: 0, metadata: true, color: true)
        try await server.beginRehandshake(to: .sentinel)
        try #require(await waitUntil { await server.rehandshakeComplete })
        try #require(await waitUntil { await connection.awaitingRehandshakeActivation })
        try await server.sendActivation(activities: [.playback], activeRoles: [.metadataV1, .colorV1])
        try #require(await waitUntil { await connection.isRehandshakeInProgress == false })
        let scheduled = SendspinColor(red: 5, green: 5, blue: 5)
        let state = futureState(timestamp: 200, title: "scheduled", color: scheduled)

        try await server.sendJSON(#require(String(data: JSONEncoder().encode(state), encoding: .utf8)))

        #expect(await waitUntil { await sleeper.waitingCount == 2 })
        #expect(await connection.metadataPending?.metadata.title == "scheduled")
        #expect(await connection.colorPending?.color.primary == scheduled)
        #expect(await connection.currentMetadata?.title == Self.establishedTitle)
        #expect(await connection.currentColorState?.primary == Self.establishedColor)
        await connection.shutdown()
    }

    @Test("metadata removal discards an update even when its canceled sleeper fires")
    func metadataRemovalDiscardsScheduledUpdate() async throws {
        let schedule = ManualTestClock(now: 0)
        let sleeper = ScheduledTestSleeper()
        let fixture = try await makeEstablishedConnection(
            clock: ScheduledTestClock(), activeRoles: [.metadataV1], roles: [.metadataV1],
            scheduleNow: { schedule.now }, scheduleSleep: { duration in try await sleeper.sleep(duration) }
        )
        await establishCurrentState(on: fixture.connection, at: 0, metadata: true)
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(
            metadata: ServerMetadataState(timestamp: 200, title: "scheduled")
        )))
        #expect(await waitUntil { await sleeper.waitingCount == 1 })
        await fixture.connection.handleServerActivate(ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.playback], activeRoles: []
        )))
        #expect(await fixture.connection.metadataPending == nil)
        schedule.now = 200
        await sleeper.fireNext()
        #expect(await fixture.connection.currentMetadata == nil)
        await fixture.connection.shutdown()
    }

    @Test
    func colorRemovalDiscardsScheduledUpdate() async throws {
        let schedule = ManualTestClock(now: 0)
        let sleeper = ScheduledTestSleeper()
        let fixture = try await makeEstablishedConnection(
            clock: ScheduledTestClock(), activeRoles: [.colorV1], roles: [.colorV1],
            scheduleNow: { schedule.now }, scheduleSleep: { duration in try await sleeper.sleep(duration) }
        )
        let due: Int64 = 200
        await establishCurrentState(on: fixture.connection, at: 0, color: true)
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(
            color: ServerColorState(timestamp: due)
        )))
        #expect(await waitUntil { await sleeper.waitingCount == 1 })
        await fixture.connection.handleServerActivate(ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.playback], activeRoles: []
        )))
        #expect(await fixture.connection.colorPending == nil)
        schedule.now = due
        await sleeper.fireNext()
        #expect(await fixture.connection.currentColorState == nil)
        await fixture.connection.shutdown()
    }

    @Test("future metadata is held and applied at due time without convergence gating")
    func futureMetadataUsesCurrentBestEstimate() async throws {
        let clock = ScheduledTestClock()
        let schedule = ManualTestClock(now: 100)
        let sleeper = ScheduledTestSleeper()
        let fixture = try await makeEstablishedConnection(
            clock: clock,
            scheduleNow: { schedule.now },
            scheduleSleep: { duration in try await sleeper.sleep(duration) }
        )
        await establishCurrentState(on: fixture.connection, at: schedule.now, metadata: true)
        let metadata = ServerMetadataState(timestamp: 200, title: "future")
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(metadata: metadata)))
        #expect(
            await waitUntil(timeout: .seconds(2)) { await sleeper.waitingCount == 1 },
            "The future metadata update must park in the injected sleeper"
        )
        #expect(await fixture.connection.metadataPending != nil)
        #expect(await fixture.connection.currentMetadata?.title == Self.establishedTitle)

        schedule.now = 200
        await sleeper.fireNext()
        let connection = fixture.connection
        #expect(
            await waitUntil(timeout: .seconds(2)) { await connection.currentMetadata?.title == "future" },
            "Due metadata must apply using the current best clock estimate"
        )
        await fixture.connection.shutdown()
    }

    @Test("an older future timestamp unconditionally replaces a newer pending update")
    func futureMetadataReplacementIsUnconditional() async throws {
        let schedule = ManualTestClock(now: 0)
        let fixture = try await makeEstablishedConnection(clock: ScheduledTestClock(), scheduleNow: { schedule.now }, scheduleSleep: { _ in })
        await establishCurrentState(on: fixture.connection, at: schedule.now, metadata: true)
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(metadata: ServerMetadataState(
            timestamp: 200,
            title: "newer"
        ))))
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(metadata: ServerMetadataState(
            timestamp: 100,
            title: "older"
        ))))
        #expect(await fixture.connection.metadataPending?.metadata.title == "older")
        _ = schedule
        await fixture.connection.shutdown()
    }

    @Test("past and present metadata applies immediately and discards pending")
    func presentMetadataDiscardsPending() async throws {
        let schedule = ManualTestClock(now: 100)
        let fixture = try await makeEstablishedConnection(clock: ScheduledTestClock(), scheduleNow: { schedule.now }, scheduleSleep: { _ in })
        await establishCurrentState(on: fixture.connection, at: schedule.now, metadata: true)
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(metadata: ServerMetadataState(
            timestamp: 200,
            title: "pending"
        ))))
        #expect(await fixture.connection.metadataPending?.metadata.title == "pending")
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(metadata: ServerMetadataState(
            timestamp: 100,
            title: "now"
        ))))
        let connection = fixture.connection
        #expect(await waitUntil(timeout: .seconds(2)) { await connection.metadataPending == nil })
        #expect(await connection.currentMetadata?.title == "now")
        await fixture.connection.shutdown()
    }

    @Test("null metadata and color role objects are invalid")
    func nullRolesAreInvalid() {
        for role in ["metadata", "color"] {
            let data = Data("{\"type\":\"server/state\",\"payload\":{\"\(role)\":null}}".utf8)
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(ServerStateMessage.self, from: data)
            }
        }
    }

    @Test("role removal clears established metadata and color immediately")
    func removalClearsEstablishedMetadataAndColor() async throws {
        let fixture = try await makeEstablishedConnection(
            clock: ScheduledTestClock(), activeRoles: [.metadataV1, .colorV1],
            roles: [.metadataV1, .colorV1], scheduleNow: { 100 }
        )
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(
            metadata: ServerMetadataState(timestamp: 50, title: "current"),
            color: ServerColorState(timestamp: 50, primary: SendspinColor(red: 1, green: 2, blue: 3))
        )))
        #expect(await fixture.connection.currentMetadata?.title == "current")
        #expect(await fixture.connection.currentColorState?.primary?.red == 1)
        await fixture.connection.handleServerActivate(ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.playback], activeRoles: []
        )))
        #expect(await fixture.connection.currentMetadata == nil)
        #expect(await fixture.connection.currentColorState == nil)
        await fixture.connection.shutdown()
    }

    @Test("metadata and color pending survive stream/end while artwork pending is cleared")
    func streamEndClearsOnlyArtworkPending() async throws {
        let schedule = ManualTestClock(now: 0)
        let sleeper = ScheduledTestSleeper()
        let fixture = try await makeEstablishedConnection(
            clock: StubClock(),
            activeRoles: [.artworkV1], roles: [.artworkV1], initialArtworkState: ArtworkStateObject(channels: [ArtworkStateChannel(
                source: .album,
                format: .jpeg,
                width: 8,
                height: 8
            )]),
            scheduleNow: { schedule.now }, scheduleSleep: { duration in try await sleeper.sleep(duration) }
        )
        await establishCurrentState(on: fixture.connection, at: schedule.now, metadata: true, color: true)
        let metadata = ServerMetadataState(timestamp: 100, title: "metadata")
        let color = ServerColorState(timestamp: 100, primary: SendspinColor(red: 1, green: 1, blue: 1))
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(metadata: metadata, color: color)))
        await fixture.connection.establishTestClockSync()
        try await fixture.connection.sendClientState()
        let streamStart = StreamStartMessage(payload: StreamStartPayload(
            player: nil,
            artwork: StreamStartArtwork(channels: [StreamArtworkChannelConfig(source: .album, format: .jpeg, width: 8, height: 8)]),
            visualizer: nil
        ))
        try await fixture.connection.handleStreamStart(streamStart)
        try await fixture.connection.handleArtworkBinary(announce(timestamp: 100, totalSize: 1))
        try await fixture.connection.handleArtworkBinary(part(data: Data([8])))
        #expect(
            await waitUntil(timeout: .seconds(2)) { await sleeper.waitingCount == 3 },
            "Metadata, color, and artwork updates must park before stream end"
        )
        await fixture.connection.handleStreamEnd(StreamEndMessage())
        #expect(await fixture.connection.metadataPending != nil)
        #expect(await fixture.connection.colorPending != nil)
        #expect(await fixture.connection.artworkPending.isEmpty)
        schedule.now = 100
        while await sleeper.waitingCount > 0 {
            await sleeper.fireNext()
        }
        let connection = fixture.connection
        #expect(await waitUntil(timeout: .seconds(2)) { await connection.currentMetadata?.title == "metadata" })
        #expect(await waitUntil(timeout: .seconds(2)) { await connection.currentColorState?.primary?.red == 1 })
        await fixture.connection.shutdown()
    }

    @Test("future color replacement applies only the due pending snapshot")
    func futureColorReplacementIsUnconditional() async throws {
        let schedule = ManualTestClock(now: 0)
        let sleeper = ScheduledTestSleeper()
        let fixture = try await makeEstablishedConnection(
            clock: ScheduledTestClock(), scheduleNow: { schedule.now },
            scheduleSleep: { duration in try await sleeper.sleep(duration) }
        )
        await establishCurrentState(on: fixture.connection, at: schedule.now, color: true)
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(
            color: ServerColorState(timestamp: 200, primary: SendspinColor(red: 2, green: 2, blue: 2))
        )))
        #expect(await waitUntil(timeout: .seconds(2)) { await sleeper.waitingCount == 1 })
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(
            color: ServerColorState(timestamp: 100, primary: SendspinColor(red: 1, green: 1, blue: 1))
        )))
        #expect(await fixture.connection.colorPending?.color.primary?.red == 1)
        schedule.now = 100
        await sleeper.fireNext()
        let connection = fixture.connection
        #expect(await waitUntil(timeout: .seconds(2)) { await connection.currentColorState?.primary?.red == 1 })
        await fixture.connection.shutdown()
    }

    @Test("a replaced sleeper firing late cannot apply the stale pending update")
    func staleSleeperCannotApplyReplacement() async throws {
        let schedule = ManualTestClock(now: 0)
        let sleeper = ScheduledTestSleeper()
        let fixture = try await makeEstablishedConnection(
            clock: ScheduledTestClock(),
            scheduleNow: { schedule.now },
            scheduleSleep: { duration in try await sleeper.sleep(duration) }
        )
        await establishCurrentState(on: fixture.connection, at: schedule.now, metadata: true)
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(metadata: ServerMetadataState(
            timestamp: 100,
            title: "stale"
        ))))
        #expect(
            await waitUntil(timeout: .seconds(2)) { await sleeper.waitingCount == 1 },
            "The first scheduled update must park in the injected sleeper"
        )
        await fixture.connection.handleServerState(ServerStateMessage(payload: ServerStatePayload(metadata: ServerMetadataState(
            timestamp: 200,
            title: "current"
        ))))
        #expect(
            await waitUntil(timeout: .seconds(2)) { await sleeper.waitingCount == 2 },
            "The replacement scheduled update must install its own sleeper"
        )

        schedule.now = 100
        // The first sleeper is intentionally fired after replacement; cancellation is
        // not relied on, so the pending due-time check is the isolation boundary.
        await sleeper.fireNext()
        await Task.yield()
        let connection = fixture.connection
        #expect(
            await connection.currentMetadata?.title == Self.establishedTitle,
            "A late replaced sleeper must re-check the current pending due time"
        )

        schedule.now = 200
        await sleeper.fireNext()
        #expect(await waitUntil(timeout: .seconds(2)) { await connection.currentMetadata?.title == "current" })
        await fixture.connection.shutdown()
    }

    private func announce(channel: Int = 0, timestamp: Int64, totalSize: UInt32) -> Data {
        var bytes = Data([BinaryMessageType.artworkChannel0.rawValue + UInt8(channel), ArtworkWireMessage.announceFlag])
        var timestamp = timestamp.bigEndian
        var totalSize = totalSize.bigEndian
        bytes.append(Data(bytes: &timestamp, count: MemoryLayout<Int64>.size))
        bytes.append(Data(bytes: &totalSize, count: MemoryLayout<UInt32>.size))
        return bytes
    }

    private func part(data: Data) -> Data {
        Data([BinaryMessageType.artworkChannel0.rawValue, 0]) + data
    }
}

private final class ManualTestClock: @unchecked Sendable {
    var now: Int64
    init(now: Int64) {
        self.now = now
    }
}

private actor ScheduledTestClock: ClockSyncProtocol {
    var hasSynced: Bool {
        false
    }

    func processServerTime(clientTransmitted _: Int64, serverReceived _: Int64, serverTransmitted _: Int64, clientReceived _: Int64) {}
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

private actor ScheduledTestSleeper {
    private var continuations: [CheckedContinuation<Void, Error>] = []

    var waitingCount: Int {
        continuations.count
    }

    func sleep(_: Duration) async throws {
        try await withCheckedThrowingContinuation { continuations.append($0) }
    }

    func fireNext() {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume()
    }
}

private func connectionEvents(_ connection: SendspinConnection) async -> [ConnectionEvent] {
    let result = await outcomeOfUnstructuredOperation(timeout: .seconds(2)) {
        var iterator = connection.events.makeAsyncIterator()
        var events: [ConnectionEvent] = []
        while !events.contains(where: {
            if case .metadataCleared = $0 {
                return true
            }; return false
        })
            || !events.contains(where: {
                if case .colorStateCleared = $0 {
                    return true
                }; return false
            }),
            let event = await iterator.next() {
            events.append(event)
        }
        return events
    }
    return (try? result?.get()) ?? []
}

import Foundation
@testable import SendspinKit
import Testing

struct InitialClientStateTests {
    private func states(_ server: MockNoiseServer) async -> [ClientStateMessage] {
        await server.clientJSONMessages(ofType: ClientStateMessage.typeString).compactMap {
            try? JSONDecoder().decode(ClientStateMessage.self, from: $0)
        }
    }

    @Test(arguments: [false, true])
    func firstAcceptedSamplePublishesLatestFullSnapshot(external: Bool) async throws {
        let time = ManualClockSyncTime()
        let clock = ClockSynchronizer()
        let fixture = try await makeEstablishedConnection(
            clock: clock, clockSyncNow: { time.now }, clockSyncSleep: { try await time.sleep(until: $0) }
        )
        let connection = fixture.connection
        try await connection.sendClientState()
        try await connection.setVolume(42)
        try await connection.setMuted(true)
        try await connection.setOutputDelay(250)
        try await connection.updateAdvertisedCommands([.volume, .mute])
        await connection.applyEngineReport(.operationalState(.error))
        try await connection.setOperationalState(external ? .externalSource : .synchronized)
        #expect(await states(fixture.server).isEmpty)
        #expect(await connection.clientStateDirty)
        #expect(await connection.playerStateSent == false)
        #expect(await connection.publishedAvailability == false)

        await connection.applyClockSample(ServerTimeMessage(payload: ServerTimePayload(
            clientTransmitted: 100, serverReceived: 150, serverTransmitted: 150
        )), clientReceived: 120)
        let server = fixture.server
        let published = await waitUntil { await states(server).count == 1 }
        try #require(published)
        let state = try #require(await states(fixture.server).first)
        #expect(state.payload.available == !external)
        let player = try #require(state.payload.player)
        #expect(player.volume == 42)
        #expect(player.muted == true)
        #expect(player.outputDelayMs == 250)
        #expect(Set(player.supportedCommands) == [.volume, .mute])
        #expect(player.requiredLeadTimeMs == defaultRequiredLeadTimeMs)
        #expect(player.minBufferMs == defaultMinBufferMs)
        #expect(await clock.hasSynced == false)
        #expect(await clock.totalSamplesAccepted == 1)
        #expect(await connection.clientStateDirty == false)
        #expect(await connection.playerStateSent)
        await connection.applyClockSample(ServerTimeMessage(payload: ServerTimePayload(
            clientTransmitted: 200, serverReceived: 250, serverTransmitted: 250
        )), clientReceived: 220)
        #expect(await states(fixture.server).count == 1)
        await connection.shutdown()
        #expect(time.waiterCount == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func encryptedBurstPublishesOnlyLatestState(external: Bool, invalid: Bool) async throws {
        let time = ManualClockSyncTime()
        let clock = ClockSynchronizer()
        let fixture = try await makeEstablishedConnection(
            clock: clock, clockSyncNow: { time.now }, clockSyncSleep: { try await time.sleep(until: $0) }
        )
        let connection = fixture.connection
        let server = fixture.server
        try await connection.sendClientState()
        for index in 0 ..< ClockSyncBurstStateMachine.requestCount {
            try #require(await waitUntil { await connection.clockBurst.pendingT1 != nil })
            let transmitted = try #require(await connection.clockBurst.pendingT1)
            try await connection.setVolume(40 + index)
            try await connection.setOperationalState(external ? .externalSource : .synchronized)
            #expect(await states(server).isEmpty)
            let received = transmitted + 2
            time.advance(to: received)
            let reply = ServerTimeMessage(payload: ServerTimePayload(
                clientTransmitted: transmitted, serverReceived: transmitted + 1,
                serverTransmitted: transmitted + (invalid ? 4 : 1)
            ))
            var plaintext = Data([NoiseFrameType.json])
            try plaintext.append(JSONEncoder().encode(reply))
            try await server.sendEncrypted(plaintext, receivedAt: [PresentationInstant(
                rawMicroseconds: received + MonotonicClock.epochAnchorMicroseconds
            )])
            try #require(await waitUntil { await connection.clockBurst.pendingT1 != transmitted })
        }
        if invalid {
            #expect(await states(server).isEmpty)
            #expect(await connection.clientStateDirty)
            #expect(await clock.totalSamplesAccepted == 0)
            await connection.shutdown()
            #expect(time.waiterCount == 0)
            return
        }
        let published = await waitUntil { await states(server).count == 1 }
        try #require(published)
        let state = try #require(await states(server).first)
        #expect(state.payload.available == !external)
        #expect(state.payload.player?.volume == 40 + ClockSyncBurstStateMachine.requestCount - 1)
        #expect(await clock.totalSamplesAccepted == 1)
        #expect(await clock.hasSynced == false)
        await connection.shutdown()
        #expect(time.waiterCount == 0)
    }

    @Test
    func rejectedSampleLeavesPublicationPending() async throws {
        let fixture = try await makeEstablishedConnection(clock: ClockSynchronizer())
        try await fixture.connection.sendClientState()
        await fixture.connection.applyClockSample(ServerTimeMessage(payload: ServerTimePayload(
            clientTransmitted: 100, serverReceived: 100, serverTransmitted: 120
        )), clientReceived: 110)
        #expect(await states(fixture.server).isEmpty)
        #expect(await fixture.connection.clientStateDirty)
        #expect(await fixture.connection.playerStateSent == false)
        await fixture.connection.shutdown()
    }

    @Test
    func latePlayerActivationCannotUseQueuedMetadataReadiness() async throws {
        let fixture = try await makeEstablishedConnection(
            clock: ClockSynchronizer(), activeRoles: [.metadataV1], roles: [.metadataV1, .playerV1]
        )
        let connection = fixture.connection
        let transport = fixture.transport
        let server = fixture.server
        try #require(await waitUntil { await connection.clockSyncTask != nil })
        await connection.clockSyncTask?.cancel()
        await connection.clockSyncTask?.value
        await transport.parkNextOutboundFrame()
        let blocker = Task { try await connection.sendWrapped(ClientTimeMessage(payload: ClientTimePayload(clientTransmitted: -1))) }
        try #require(await waitUntil { await transport.isOutboundFrameParked })
        let publication = Task { try await connection.sendClientState() }
        try #require(await waitUntil { await connection.outboundWaiters.count == 1 })
        let activation = Task { await connection.handleServerActivate(ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.playback], activeRoles: [.metadataV1, .playerV1]
        ))) }
        try #require(await waitUntil { await connection.activeRoles.contains(.playerV1) })
        await transport.releaseOutboundFrame()
        try await blocker.value
        try await publication.value
        await activation.value
        #expect(await states(server).isEmpty)
        #expect(await connection.clientStateDirty)
        #expect(await connection.playerStateSent == false)
        await connection.shutdown()
    }

    @Test
    func fifoPublicationBuildsLatestSnapshotAfterWaiting() async throws {
        let fixture = try await makeEstablishedConnection()
        let connection = fixture.connection
        let transport = fixture.transport
        let server = fixture.server
        try #require(await waitUntil { await connection.clockSyncTask != nil })
        await connection.clockSyncTask?.cancel()
        await connection.clockSyncTask?.value
        await transport.parkNextOutboundFrame()
        let blocker = Task { try await connection.sendWrapped(ClientTimeMessage(payload: ClientTimePayload(clientTransmitted: -1))) }
        try #require(await waitUntil { await transport.isOutboundFrameParked })
        let publication = Task { try await connection.sendClientState() }
        try #require(await waitUntil { await connection.outboundWaiters.count == 1 })
        let change = Task { try await connection.setVolume(42) }
        try #require(await waitUntil { await connection.currentVolume == 42 })
        await transport.releaseOutboundFrame()
        try await blocker.value
        try await publication.value
        try await change.value
        try #require(await waitUntil { await states(server).isEmpty == false })
        let sent = await states(server)
        #expect(sent.allSatisfy { $0.payload.player?.volume == 42 })
        #expect(await connection.clientStateDirty == false)
        await connection.shutdown()
    }

    @Test
    func roleRemovalDuringDiagnosticPublishesCurrentNonPlayerState() async throws {
        let clock = HeldDiagnosticClock()
        let fixture = try await makeEstablishedConnection(
            clock: clock, activeRoles: [.playerV1, .metadataV1], roles: [.playerV1, .metadataV1]
        )
        let connection = fixture.connection
        let server = fixture.server
        await connection.clockSyncTask?.cancel()
        await connection.clockSyncTask?.value
        let publication = Task { try await connection.sendClientState() }
        defer { publication.cancel() }
        let entered = await waitUntil { await clock.entered }
        if !entered {
            await clock.release()
            publication.cancel()
        }
        try #require(entered)
        let removal = Task { await connection.handleServerActivate(ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.playback], activeRoles: [.metadataV1]
        ))) }
        defer { removal.cancel() }
        let removed = await waitUntil { await connection.activeRoles == [.metadataV1] }
        // Isolate the held publication: the activation's redundant queued send
        // must not hide a stale role decision when the diagnostic returns.
        removal.cancel()
        await removal.value
        await clock.release()
        try await publication.value
        try #require(removed)
        let published = await waitUntil { await states(server).isEmpty == false }
        try #require(published)
        let snapshots = await states(server)
        #expect(snapshots.allSatisfy { $0.payload.player == nil && $0.payload.available })
        #expect(await connection.clientStateClockReady == false)
        #expect(await connection.clientStateDirty == false)
        await connection.shutdown()
    }

    @Test(arguments: [VersionedRole.metadataV1, .artworkV1])
    func nonPlayerStateDoesNotWaitForClock(role: VersionedRole) async throws {
        let clock = ClockSynchronizer()
        let artwork = try ArtworkStateObject(channels: [ArtworkStateChannel(source: .none)])
        let fixture = try await makeEstablishedConnection(
            clock: clock, activeRoles: [role], roles: [role],
            initialArtworkState: role == .artworkV1 ? artwork : nil
        )
        #expect(await clock.totalSamplesAccepted == 0)
        try await fixture.connection.sendClientState()
        let server = fixture.server
        let published = await waitUntil { await states(server).count == 1 }
        try #require(published)
        let state = try #require(await states(fixture.server).first)
        #expect(state.payload.available)
        #expect(state.payload.player == nil)
        await fixture.connection.shutdown()
    }
}

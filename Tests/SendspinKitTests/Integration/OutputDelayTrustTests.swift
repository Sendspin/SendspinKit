import Foundation
@testable import SendspinKit
import Testing

struct OutputDelayTrustTests {
    private func states(_ server: MockNoiseServer) async -> [ClientStateMessage] {
        await server.clientJSONMessages(ofType: ClientStateMessage.typeString).compactMap {
            try? JSONDecoder().decode(ClientStateMessage.self, from: $0)
        }
    }

    private func supportsDelay(_ server: MockNoiseServer) async -> Bool? {
        await states(server).last?.payload.player?.supportedCommands.contains(.setOutputDelay)
    }

    @Test
    func recordForOtherServerRevokesUnpairedSessionAndRemovalRestores() async throws {
        let trust = PairingTrustRuntime()
        let base = InMemoryPairingRecordStore()
        let store = TrustAwarePairingRecordStore(base: base, trust: trust)
        let secret = Psk.generate()
        let paired = try await makeEstablishedConnection(psk: secret, pskCategory: .longTerm, pairingStore: store)
        let unpaired = try await makeEstablishedConnection(
            activeRoles: [.playerV1, .metadataV1], pairingStore: store, roles: [.playerV1, .metadataV1]
        )
        try await store.refresh()
        try await paired.connection.sendClientState()
        try await unpaired.connection.sendClientState()
        try #require(await waitUntil { await supportsDelay(unpaired.server) == true })
        let serverId = try #require(await paired.connection.currentServerId)
        try await store.insertOrReplace(PairingRecord(psk: secret, serverId: serverId))
        try #require(await waitUntil { await supportsDelay(unpaired.server) == false })
        try #require(await waitUntil { await supportsDelay(paired.server) == true })
        await unpaired.server.injectText(#"{"type":"server/command","payload":{"player":{"command":"set_output_delay","output_delay_ms":999999}}}"#)
        await unpaired.server.injectText(#"{"type":"server/command","payload":{"player":{"command":"set_output_delay","output_delay_ms":123}}}"#)
        await unpaired.server.injectText(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"after ignored commands"}}}"#)
        try #require(await waitUntil { await unpaired.connection.currentMetadata?.title == "after ignored commands" })
        #expect(await unpaired.connection.currentOutputDelayMs == 0)
        #expect(await unpaired.connection.lifecycle == .running)
        try await store.remove(pskId: secret.pskId)
        try #require(await waitUntil { await supportsDelay(unpaired.server) == true })
        await unpaired.server.injectText(#"{"type":"server/command","payload":{"player":{"command":"set_output_delay","output_delay_ms":123}}}"#)
        try #require(await waitUntil { await unpaired.connection.currentOutputDelayMs == 123 })
        await paired.connection.shutdown()
        await unpaired.connection.shutdown()
    }

    @Test(arguments: [false, true])
    func configurationStoreAliasesPublishToBothSessions(_ deviceBacked: Bool) async throws {
        let device = SendspinDevice.ephemeral()
        let base: any PairingRecordStore = deviceBacked ? DevicePairingRecordStore(device: device) : InMemoryPairingRecordStore()
        let first = PairingConfiguration(store: base)
        let second = PairingConfiguration(
            presentation: .display, pairingPsk: first.pairingPsk, store: first.store, unpairedAccessEnabled: true
        )
        #expect(first.trust === second.trust)
        let store = try #require(second.store as? TrustAwarePairingRecordStore)
        let one = try await makeEstablishedConnection(pairingStore: first.store)
        let two = try await makeEstablishedConnection(pairingStore: second.store)
        try #require(await waitUntil {
            let first = await supportsDelay(one.server)
            let second = await supportsDelay(two.server)
            return first == true && second == true
        })
        let serverId = Base64URL.encode(Data(repeating: 2, count: 32))
        let record = PairingRecord(psk: .generate(), serverId: serverId)
        try await first.store.insertOrReplace(record)
        try #require(await waitUntil {
            let first = await supportsDelay(one.server)
            let second = await supportsDelay(two.server)
            return first == false && second == false
        })
        let replacement = PairingRecord(psk: .generate(), serverId: serverId)
        try await second.store.insertOrReplace(replacement)
        #expect(try await first.store.listRecords() == [replacement])
        try await second.store.remove(pskId: replacement.pskId)
        try #require(await waitUntil {
            let first = await supportsDelay(one.server)
            let second = await supportsDelay(two.server)
            return first == true && second == true
        })
        try await base.insertOrReplace(record)
        try await store.refresh()
        try #require(await waitUntil {
            let first = await supportsDelay(one.server)
            let second = await supportsDelay(two.server)
            return first == false && second == false
        })
        await one.connection.shutdown()
        await two.connection.shutdown()
    }

    @Test(arguments: [PskCategory.sentinel, .pairing, .longTerm])
    func matchingRecordRequiresLongTermSession(_ category: PskCategory) async throws {
        let secret = Psk.generate()
        let trust = PairingTrustRuntime()
        let store = TrustAwarePairingRecordStore(base: InMemoryPairingRecordStore(), trust: trust)
        let fixture = try await makeEstablishedConnection(psk: secret, pskCategory: category, pairingStore: store)
        let serverId = try #require(await fixture.connection.currentServerId)
        try await store.insertOrReplace(PairingRecord(psk: secret, serverId: serverId))
        try await fixture.connection.sendClientState()
        try #require(await waitUntil { await supportsDelay(fixture.server) == (category == .longTerm) })
        if category == .longTerm {
            try await store.insertOrReplace(PairingRecord(psk: .generate(), serverId: serverId))
            try #require(await waitUntil { await supportsDelay(fixture.server) == false })
        }
        await fixture.connection.shutdown()
    }

    @Test(arguments: [false, true])
    func encryptedCommandRechecksTrustAfterActorHop(_ revoke: Bool) async throws {
        let trust = PairingTrustRuntime()
        let store = TrustAwarePairingRecordStore(base: InMemoryPairingRecordStore(), trust: trust)
        let fixture = try await makeEstablishedConnection(
            activeRoles: [.playerV1, .metadataV1], pairingStore: store, roles: [.playerV1, .metadataV1]
        )
        try await store.refresh()
        let engine = await fixture.connection.audioEngine
        try #require(await waitUntil { await engine.appliedCommandKinds().contains(.setOutputDelay) })
        let delayCommands = await engine.appliedCommandKinds().filter { $0 == .setOutputDelay }.count
        let eventCheck = Task {
            var delays = 0
            for await event in fixture.connection.events {
                if case .outputDelayChanged = event {
                    delays += 1
                }
                if case let .metadataReceived(metadata) = event, metadata.title == "after parked delay" {
                    return delays
                }
            }
            return delays
        }
        let pause = OutputDelayApplicationPause()
        await fixture.connection.setBeforeOutputDelayApplication { await pause.suspend() }
        await fixture.server.injectText(#"{"type":"server/command","payload":{"player":{"command":"set_output_delay","output_delay_ms":123}}}"#)
        try #require(await waitUntil { await pause.parked })
        let ticket = trust.beginMutation()
        if revoke {
            trust.complete(ticket, records: [PairingRecord(psk: .generate(), serverId: nil)])
        }
        await pause.resume()
        await fixture.server.injectText(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"after parked delay"}}}"#)
        try #require(await waitUntil { await fixture.connection.currentMetadata?.title == "after parked delay" })
        #expect(await fixture.connection.currentOutputDelayMs == 0)
        #expect(await eventCheck.value == 0)
        #expect(await engine.appliedCommandKinds().filter { $0 == .setOutputDelay }.count == delayCommands)
        #expect(await fixture.connection.lifecycle == .running)
        if !revoke {
            trust.complete(ticket, records: [])
        }
        await fixture.connection.shutdown()
    }

    @Test
    func finalApplicationRechecksMutationAndRevocation() {
        let trust = PairingTrustRuntime()
        trust.update([], endingMutation: false)
        #expect(trust.allows(category: .sentinel, pskId: Psk.sentinel.pskId, serverId: "server"))
        let mutation = trust.beginMutation()
        var applied = false
        #expect(!trust.applyIfAllowed(category: .sentinel, pskId: Psk.sentinel.pskId, serverId: "server") { applied = true })
        #expect(!applied)
        trust.complete(mutation, records: [PairingRecord(psk: .generate(), serverId: nil)])
        #expect(!trust.applyIfAllowed(category: .sentinel, pskId: Psk.sentinel.pskId, serverId: "server") { applied = true })
        #expect(!applied)
        let removal = trust.beginMutation()
        trust.complete(removal, records: [])
        #expect(trust.applyIfAllowed(category: .sentinel, pskId: Psk.sentinel.pskId, serverId: "server") { applied = true })
        #expect(applied)
    }

    @Test
    func fifoWaitingStateUsesRevokedTrust() async throws {
        let trust = PairingTrustRuntime()
        let store = TrustAwarePairingRecordStore(base: InMemoryPairingRecordStore(), trust: trust)
        let fixture = try await makeEstablishedConnection(pairingStore: store)
        try await store.refresh()
        try await fixture.connection.sendClientState()
        try #require(await waitUntil { await supportsDelay(fixture.server) == true })
        await fixture.transport.parkNextOutboundFrame()
        let blocker = Task { try await fixture.connection.sendWrapped(ClientTimeMessage(payload: ClientTimePayload(clientTransmitted: -1))) }
        try #require(await waitUntil { await fixture.transport.isOutboundFrameParked })
        let baseline = await states(fixture.server).count
        let publication = Task { try await fixture.connection.sendClientState() }
        try #require(await waitUntil { await fixture.connection.outboundWaiters.isEmpty == false })
        try await store.insertOrReplace(PairingRecord(psk: .generate(), serverId: nil))
        await fixture.transport.releaseOutboundFrame()
        try await blocker.value
        try await publication.value
        try #require(await waitUntil { await states(fixture.server).count > baseline })
        let fresh = await states(fixture.server).dropFirst(baseline)
        #expect(fresh.allSatisfy { $0.payload.player?.supportedCommands.contains(.setOutputDelay) == false })
        await fixture.connection.shutdown()
    }
}

actor OutputDelayApplicationPause {
    var continuation: CheckedContinuation<Void, Never>?
    var parked: Bool {
        continuation != nil
    }

    func suspend() async {
        await withCheckedContinuation { continuation = $0 }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

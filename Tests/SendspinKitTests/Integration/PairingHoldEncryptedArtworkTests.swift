import Foundation
@testable import SendspinKit
import Testing

private actor HeldArtworkValues {
    private(set) var values: [ArtworkData] = []
    func append(_ value: ArtworkData) {
        values.append(value)
    }
}

@Suite("Encrypted pairing hold artwork")
struct PairingHoldEncryptedArtworkTests {
    @MainActor
    @Test func publicWindowSuppressesEveryArtworkChannelAndInvalidatesRetainedReceipts() async throws {
        let channel = try ArtworkChannel(source: .album, format: .jpeg, width: 32, height: 32)
        let client = try SendspinClient(
            identity: .generate(), name: "Held artwork client", roles: [.artworkV1, .colorV1, .metadataV1, .controllerV1],
            artworkConfig: ArtworkConfiguration(channels: Array(repeating: channel, count: 4)),
            pairing: PairingConfiguration(
                pairingPsk: .generate(), store: InMemoryPairingRecordStore(), enabled: false,
                dynamicPairingCodeEnabled: true
            ),
            audioOutputCapabilityProvider: AudioOutputCapabilityService(),
            audioOutputFactory: { _, _ in NoOpAudioOutput() }
        )
        let values = HeldArtworkValues()
        let consumer = Task { for await value in client.artwork {
            await values.append(value)
        } }
        defer { consumer.cancel() }
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        await installTestClockSync(client, via: server)
        async let accepted: Void = client.acceptConnection(transport)
        try await server.establishSession(activities: [.playback], activeRoles: [.artworkV1, .colorV1, .metadataV1, .controllerV1])
        try await accepted
        try await establishClockSync(client, via: server)
        let connection = try #require(client.connection)
        let start = StreamStartMessage(payload: StreamStartPayload(
            player: nil,
            artwork: StreamStartArtwork(channels: Array(repeating: StreamArtworkChannelConfig(
                source: .album, format: .jpeg, width: 32, height: 32
            ), count: 4)), visualizer: nil
        ))
        try await server.sendJSON(#require(String(data: JSONEncoder().encode(start), encoding: .utf8)))
        for index in 0 ..< 4 {
            try await sendArtwork(server, channel: index, value: 1)
        }
        try #require(await waitUntil { await values.values.count == 4 })
        try #require(await waitUntil { await MainActor.run { client.currentArtwork != nil } })
        let retained = await values.values
        let window = try await client.openPairingWindow()
        #expect(client.currentArtwork == nil)
        #expect(retained.allSatisfy { !$0.isValid })
        let hold = try #require(await client.pairingOutputHold)
        var heldEvents: [ClientEvent] = []
        let eventStream = client.events()
        let eventConsumer = Task { @MainActor in
            for await event in eventStream {
                heldEvents.append(event)
            }
        }
        defer { eventConsumer.cancel() }
        try await client.acknowledgePairingOutputSuppressed(hold.id)
        for index in 0 ..< 4 {
            try await sendArtwork(server, channel: index, value: 2)
        }
        for revision in 1 ... 2 {
            let state = ServerStateMessage(payload: ServerStatePayload(
                metadata: ServerMetadataState(timestamp: 0, title: "Held title \(revision)"),
                controller: ServerControllerState(volume: revision)
            ))
            try await server.sendJSON(#require(String(data: JSONEncoder().encode(state), encoding: .utf8)))
            let group = GroupUpdateMessage(payload: GroupUpdatePayload(
                playbackState: .playing, groupId: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", groupName: "Held group \(revision)"
            ))
            try await server.sendJSON(#require(String(data: JSONEncoder().encode(group), encoding: .utf8)))
        }
        try await server.sendJSON(#"{"type":"server/state","payload":{"color":{"timestamp":42}}}"#)
        try #require(await waitUntil { await connection.currentColorState?.serverTimestamp == 42 })
        #expect(await values.values.count == 4)
        #expect(client.currentArtwork == nil)
        #expect(client.currentColorState == nil)
        #expect(client.currentMetadata == nil)
        #expect(client.currentControllerState == nil)
        #expect(client.currentGroup == nil)
        #expect(heldEvents.isEmpty)
        eventConsumer.cancel()
        try await client.cancelPairingWindow(window)
        try #require(await waitUntil { await MainActor.run { client.currentMetadata?.title == "Held title 2" } })
        #expect(client.currentControllerState?.volume == 2)
        #expect(client.currentGroup?.groupName == "Held group 2")
        #expect(client.currentColorState?.serverTimestamp == 42)
        #expect(await client.pairingOutputHold == nil)
        #expect(await values.values.count == 4)
        #expect(client.currentArtwork == nil)
        for index in 0 ..< 4 {
            try await sendArtwork(server, channel: index, value: 3)
        }
        try #require(await waitUntil { await values.values.count == 8 })
        let fresh = await values.values.suffix(4)
        #expect(fresh.map(\.channel) == Array(0 ..< 4))
        #expect(fresh.allSatisfy { $0.isValid && $0.data == Data([3]) })
        await client.close()
    }

    @MainActor
    @Test(arguments: [0, 1, 2])
    func restorationIsOrderedBehindHeldReceiptsAndBeforeFreshState(replacement: Int) async throws {
        let client = try SendspinClient(
            identity: .generate(), name: "Restore ordering", roles: [.metadataV1, .colorV1],
            pairing: PairingConfiguration(
                pairingPsk: .generate(), store: InMemoryPairingRecordStore(), enabled: false,
                dynamicPairingCodeEnabled: true
            ),
            audioOutputCapabilityProvider: AudioOutputCapabilityService(),
            audioOutputFactory: { _, _ in NoOpAudioOutput() }
        )
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        async let accepted: Void = client.acceptConnection(transport)
        try await server.establishSession(activities: [.playback], activeRoles: [.metadataV1, .colorV1])
        try await accepted
        let connection = try #require(client.connection)
        let window = try await client.openPairingWindow()
        let gate = AdmissionSuspensionGate()
        client.controlEventWillApply = { await gate.wait() }
        try await server.sendJSON(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"held"}}}"#)
        try #require(await waitUntil { await gate.entered })
        try await server.sendJSON(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"latest held"},"color":{"timestamp":101}}}"#)
        try #require(await waitUntil { await connection.currentColorState?.serverTimestamp == 101 })
        let restoration = AdmissionSuspensionGate()
        if replacement == 0 {
            client.pairingRestorationWillEnqueue = { await restoration.wait() }
        }
        let cancellation = Task { try await client.cancelPairingWindow(window) }
        if replacement == 0 {
            try #require(await waitUntil { await restoration.entered })
            await gate.release()
            client.controlEventWillApply = nil
            try await server.sendJSON(#"{"type":"server/state","payload":{"color":{"timestamp":1000}}}"#)
            try #require(await waitUntil { await MainActor.run { client.currentColorState?.serverTimestamp == 1_000 } })
            await restoration.release()
        }
        try await cancellation.value
        client.pairingRestorationWillEnqueue = nil
        var nextWindow: PairingWindowID?
        if replacement == 1 {
            nextWindow = try await client.openPairingWindow()
        } else if replacement == 2 {
            await client.disconnect()
            client.controlEventWillApply = nil
            let newTransport = MockTransport()
            let newServer = MockNoiseServer(transport: newTransport, psk: .sentinel)
            async let newAccepted: Void = client.acceptConnection(newTransport)
            try await newServer.establishSession(activities: [.playback], activeRoles: [.metadataV1, .colorV1])
            try await newAccepted
            try await newServer
                .sendJSON(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"new owner"},"color":{"timestamp":103}}}"#)
            try #require(await waitUntil { await MainActor.run { client.currentColorState?.serverTimestamp == 103 } })
        }
        if replacement == 0 {
            await gate.release()
            client.controlEventWillApply = nil
            try #require(await waitUntil { await MainActor.run { client.currentMetadata?.title == "latest held" } })
            #expect(client.currentColorState?.serverTimestamp == 1_000)
        }
        if replacement != 2 {
            try await server.sendJSON(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"fresh"},"color":{"timestamp":102}}}"#)
            try #require(await waitUntil { await connection.currentColorState?.serverTimestamp == 102 })
        }
        await gate.release()
        client.controlEventWillApply = nil
        if let nextWindow {
            #expect(client.currentMetadata == nil)
            try await client.cancelPairingWindow(nextWindow)
        }
        if replacement == 2 {
            #expect(client.connection !== connection)
            #expect(client.currentMetadata?.title == "new owner")
            #expect(client.currentColorState?.serverTimestamp == 103)
        } else {
            try #require(await waitUntil { await MainActor.run { client.currentColorState?.serverTimestamp == 102 } })
            #expect(client.currentMetadata?.title == "fresh")
        }
        await client.close()
    }

    private func sendArtwork(_ server: MockNoiseServer, channel: Int, value: UInt8) async throws {
        let type = BinaryMessageType.artworkChannel0.rawValue + UInt8(channel)
        var announcement = Data([type, ArtworkWireMessage.announceFlag])
        var timestamp = Int64(0).bigEndian
        var size = UInt32(1).bigEndian
        announcement.append(Data(bytes: &timestamp, count: MemoryLayout<Int64>.size))
        announcement.append(Data(bytes: &size, count: MemoryLayout<UInt32>.size))
        try await server.sendEncrypted(announcement)
        try await server.sendEncrypted(Data([type, 0, value]))
    }
}

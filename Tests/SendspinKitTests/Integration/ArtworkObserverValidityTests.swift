import Foundation
@testable import SendspinKit
import Testing

@MainActor
struct ArtworkObserverValidityTests {
    private func makeArtworkClient() throws -> SendspinClient {
        try SendspinClient(
            clientId: "test-client",
            name: "Test Client",
            roles: [.artworkV1],
            artworkConfig: ArtworkConfiguration(channels: [
                ArtworkChannel(source: .album, format: .jpeg, width: 300, height: 300)
            ])
        )
    }

    private func artworkStreamStartJSON() throws -> String {
        let message = StreamStartMessage(payload: StreamStartPayload(
            player: nil,
            artwork: StreamStartArtwork(channels: [
                StreamArtworkChannelConfig(source: .album, format: .jpeg, width: 300, height: 300)
            ]),
            visualizer: nil
        ))
        return try #require(String(data: JSONEncoder().encode(message), encoding: .utf8))
    }

    /// Binary artwork frame with raw role bytes; transfer metadata is handled in Phase 5.
    private func artworkFrame(channel: Int) -> Data {
        var frame = Data([BinaryMessageType.artworkChannel0.rawValue + UInt8(channel)])
        frame.append(Data(repeating: 0xFF, count: 100))
        return frame
    }

    @Test
    func queuedArtworkDeliveryCannotRepopulateRemovedRole() async throws {
        let client = try makeArtworkClient()
        let observer = HeldArtworkObserver()
        client.artworkObserverWillApply = { await observer.hold() }
        client.artworkObserverDidApply = { await observer.complete() }
        let server = try await connectClient(client, activeRoles: [.artworkV1])
        try await server.injectText(artworkStreamStartJSON())
        #expect(await waitUntil { await MainActor.run { client.artworkStreamActive } })
        let connection = try #require(client.connection)
        try await connection.sendClientState()
        let delivery = Task.detached {
            let size: UInt32 = 1
            let pastTimestamp: Int64 = -1_000_000_000
            var timestamp = pastTimestamp.bigEndian
            var total = size.bigEndian
            var announce = Data([BinaryMessageType.artworkChannel0.rawValue, ArtworkWireMessage.announceFlag])
            announce.append(Data(bytes: &timestamp, count: MemoryLayout<Int64>.size))
            announce.append(Data(bytes: &total, count: MemoryLayout<UInt32>.size))
            try await connection.handleArtworkBinary(announce)
            try await connection.handleArtworkBinary(Data([BinaryMessageType.artworkChannel0.rawValue, 0, 0xA]))
        }
        let result = await outcomeOfUnstructuredOperation(timeout: .seconds(5)) {
            try await delivery.value
        }
        #expect(result != nil)
        _ = try result?.get()
        try #require(await waitUntil { await observer.entered })
        await connection.handleServerActivate(ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.playback], activeRoles: []
        )))
        try #require(await waitUntil { await MainActor.run { !client.artworkStreamActive } })
        await observer.release()
        try #require(await waitUntil { await observer.completed })
        #expect(await connection.activeRoles.isEmpty)
        #expect(client.currentArtwork == nil)
        await client.disconnect()
    }

    @Test
    func staleArtworkBinaryDoesNotUpdateCurrentArtwork() async throws {
        // Session-validity contract: once the token is invalidated
        // (reconnect/shutdown), the dying connection's in-flight binary events
        // are dropped. The public artwork stream is guarded by yieldIfValid;
        // the MainActor `currentArtwork` observer must be guarded by the SAME
        // token, or a retired connection can schedule a stale facade update.
        let client = try makeArtworkClient()
        let mock = try await connectClient(client, activeRoles: [.artworkV1])

        try await mock.injectText(artworkStreamStartJSON())
        let active = await waitUntil { await MainActor.run { client.artworkStreamActive } }
        #expect(active, "Artwork stream should be active after stream/start")

        let token = try #require(client.sessionValidity)
        token.invalidate()

        await mock.injectBinary(artworkFrame(channel: 0))

        let leaked = await waitUntil(timeout: .milliseconds(500)) {
            await MainActor.run { client.currentArtwork != nil }
        }
        #expect(!leaked, "A stale artwork binary must not update currentArtwork after session invalidation")

        await client.disconnect()
    }
}

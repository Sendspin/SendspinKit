import Foundation
@testable import SendspinKit
import Testing

private actor PlaybackValues<Value: Sendable> {
    private(set) var values: [Value] = []
    func append(_ value: Value) {
        values.append(value)
    }
}

struct PlaybackActivityTranscriptTests {
    @Test
    func orderedPlaybackDropClearsQueuedVisualizerDelivery() async throws {
        let mailbox = VisualizerFrameMailbox(capacityBytes: 1_024)
        let queued = try await makeEstablishedConnection(
            clock: StubClock(), activeRoles: [.visualizerV1], visualizerDelivery: mailbox, roles: [.visualizerV1],
            initialVisualizerState: VisualizerStateObject(types: [.loudness], rateMax: 30)
        )
        let connection = queued.connection
        await connection.establishTestClockSync()
        try await connection.publishClientState()
        try await queued.server.injectText(text(StreamStartMessage(payload: StreamStartPayload(
            player: nil, artwork: nil, visualizer: StreamStartVisualizer(types: [.loudness], rateMax: 30)
        ))))
        await queued.server.injectBinary(visualizerFrame())
        #expect(await waitUntil { mailbox.retainedByteCount > 0 })
        try await queued.server.injectText(text(StreamEndMessage(payload: StreamEndPayload(roles: [StreamRole.visualizer.rawValue]))))
        try await queued.server.injectText(text(ServerActivateMessage(payload: ServerActivatePayload(activities: [], activeRoles: nil))))
        #expect(await waitUntil { await connection.activities.isEmpty })
        #expect(mailbox.retainedByteCount == 0)
        await connection.shutdown()
    }

    @Test
    func orderedPlaybackTransitionPreservesArtworkAndResumesFreshMedia() async throws {
        let audio = AsyncStream<AudioChunk>.makeStream()
        let visualizer = AsyncStream<VisualizerFrame>.makeStream()
        let artwork = AsyncStream<ArtworkData>.makeStream()
        let audioValues = PlaybackValues<AudioChunk>()
        let frames = PlaybackValues<VisualizerFrame>()
        let images = PlaybackValues<ArtworkData>()
        let roles: Set<VersionedRole> = [.playerV1, .visualizerV1, .artworkV1, .colorV1]
        let fixture = try await makeEstablishedConnection(
            clock: StubClock(), activeRoles: roles, playerFormats: [stereoPCMFixtureFormat()],
            audioSink: audio.1, artworkSink: artwork.1, visualizerSink: visualizer.1,
            roles: roles,
            initialArtworkState: ArtworkStateObject(channels: [ArtworkStateChannel(source: .album, format: .jpeg, width: 64, height: 64)]),
            initialVisualizerState: VisualizerStateObject(types: [.loudness], rateMax: 30)
        )
        let connection = fixture.connection
        let consumers = [
            Task { for await value in audio.0 {
                await audioValues.append(value)
            } },
            Task { for await value in visualizer.0 {
                await frames.append(value)
            } },
            Task { for await value in artwork.0 {
                await images.append(value)
            } }
        ]
        await connection.establishTestClockSync()
        try await connection.publishClientState()
        let start = StreamStartMessage(payload: StreamStartPayload(
            player: StreamStartPlayer(codec: AudioCodec.pcm.rawValue, sampleRate: 44_100, channels: 2, bitDepth: 16, codecHeader: nil),
            artwork: StreamStartArtwork(channels: [StreamArtworkChannelConfig(source: .album, format: .jpeg, width: 64, height: 64)]),
            visualizer: StreamStartVisualizer(types: [.loudness], rateMax: 30)
        ))
        try await fixture.server.injectText(text(start))
        await fixture.server.injectBinary(audioFrame())
        await fixture.server.injectBinary(visualizerFrame())
        #expect(await waitUntil { await frames.values.count == 1 })
        #expect(await waitUntil { await audioValues.values.count == 1 })
        let retained = try #require(await frames.values.first)
        try await fixture.server.injectText(text(ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.playback], activeRoles: nil
        ))))
        await fixture.server.injectText(#"{"type":"server/state","payload":{"color":{"timestamp":1}}}"#)
        #expect(await waitUntil { await connection.currentColorState?.serverTimestamp == 1 })
        #expect(retained.isValid)
        #expect(await connection.playerStreamActive)
        try await fixture.server.injectText(text(StreamEndMessage(payload: StreamEndPayload(
            roles: [StreamRole.player.rawValue, StreamRole.visualizer.rawValue]
        ))))
        try await fixture.server.injectText(text(ServerActivateMessage(payload: ServerActivatePayload(activities: [], activeRoles: nil))))
        await fixture.server.injectText(#"{"type":"server/state","payload":{"color":{"timestamp":2}}}"#)
        #expect(await waitUntil { await connection.currentColorState?.serverTimestamp == 2 })
        #expect(!retained.isValid)
        #expect(await connection.playerStreamActive == false)
        #expect(await connection.visualizerStreamActive == false)
        #expect(await connection.artworkStreamActive)
        await fixture.server.injectBinary(audioFrame())
        await fixture.server.injectBinary(visualizerFrame())
        let bytes = Data([1, 2, 3])
        var announcement = Data([BinaryMessageType.artworkChannel0.rawValue, ArtworkWireMessage.announceFlag])
        var timestamp = Int64(0).bigEndian
        var size = UInt32(bytes.count).bigEndian
        announcement.append(Data(bytes: &timestamp, count: MemoryLayout<Int64>.size))
        announcement.append(Data(bytes: &size, count: MemoryLayout<UInt32>.size))
        await fixture.server.injectBinary(announcement)
        await fixture.server.injectBinary(Data([BinaryMessageType.artworkChannel0.rawValue, 0]) + bytes)
        #expect(await waitUntil { await images.values.count == 1 })
        #expect(await images.values.first?.data == bytes)
        #expect(await audioValues.values.count == 1)
        #expect(await frames.values.count == 1)
        try await fixture.server.injectText(text(ServerActivateMessage(payload: ServerActivatePayload(activities: [.playback], activeRoles: nil))))
        try await fixture.server.injectText(text(start))
        await fixture.server.injectBinary(audioFrame())
        await fixture.server.injectBinary(visualizerFrame())
        #expect(await waitUntil { await audioValues.values.count == 2 })
        #expect(await waitUntil { await frames.values.count == 2 })
        #expect(await frames.values.last?.isValid == true)
        for consumer in consumers {
            consumer.cancel()
        }
        await connection.shutdown()
    }

    private func text(_ message: some Encodable) throws -> String {
        try #require(String(data: JSONEncoder().encode(message), encoding: .utf8))
    }

    private func audioFrame() -> Data {
        var bytes = Data([BinaryMessageType.audioChunk.rawValue])
        var timestamp = Int64(1_000_000).bigEndian
        var sendAhead = UInt32(0).bigEndian
        bytes.append(Data(bytes: &timestamp, count: MemoryLayout<Int64>.size))
        bytes.append(Data(bytes: &sendAhead, count: MemoryLayout<UInt32>.size))
        return bytes + Data([0, 0, 0, 0])
    }

    private func visualizerFrame() -> Data {
        var bytes = Data([BinaryMessageType.visualizerLoudness.rawValue])
        var timestamp = Int64.max.bigEndian
        bytes.append(Data(bytes: &timestamp, count: MemoryLayout<Int64>.size))
        return bytes + Data([0, 1])
    }
}

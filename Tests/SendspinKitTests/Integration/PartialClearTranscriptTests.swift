import Foundation
@testable import SendspinKit
import Testing

private actor ClearAudioValues {
    private(set) var values: [AudioChunk] = []
    func append(_ value: AudioChunk) {
        values.append(value)
    }
}

struct PartialClearTranscriptTests {
    @Test(arguments: [false, true])
    func authenticatedPartialClearPreservesPrefixAndSuppressesCommittedReplacement(committed: Bool) async throws {
        let clock = StubClock()
        let output = SelectivePCMOutput()
        let scheduler = AudioScheduler(clockSync: clock, playbackWindow: 100, releaseLeadTime: 100, now: { 0 })
        let engine = AudioEngine(output: output, scheduler: scheduler, clock: clock)
        let audio = AsyncStream<AudioChunk>.makeStream()
        let values = ClearAudioValues()
        let fixture = try await makeEstablishedConnection(clock: clock, engine: engine, audioSink: audio.continuation)
        let consumer = Task { for await value in audio.stream {
            await values.append(value)
        } }
        await fixture.connection.establishTestClockSync()
        try await fixture.connection.publishClientState()
        try await fixture.server.injectText(encode(StreamStartMessage(payload: StreamStartPayload(
            player: StreamStartPlayer(codec: AudioCodec.pcm.rawValue, sampleRate: 48_000, channels: 1, bitDepth: 16, codecHeader: nil),
            artwork: nil, visualizer: nil
        ))))
        #expect(await waitUntil { await output.isPlaying })
        let start: Int64 = 1_000_000
        let cut = start + 1_000
        await fixture.server.injectBinary(frame([11, 12, 13], timestamp: start))
        await fixture.server.injectBinary(frame([21, 22, 23], timestamp: cut))
        #expect(await waitUntil { await output.handoffs == 2 })
        #expect(await waitUntil { await values.values.count == 2 })
        if committed {
            #expect(await output.render(frames: 6) == [11, 12, 13, 21, 22, 23])
        }
        try await fixture.server.injectText(encode(StreamClearMessage(payload: StreamClearPayload(
            roles: [StreamRole.player.rawValue], serverTransmitted: 0, fromTimestamp: cut
        ))))
        #expect(await waitUntil { await output.partialClears == 1 })
        let old = await values.values
        #expect(old[0].isValid)
        #expect(!old[1].isValid)
        await fixture.server.injectBinary(frame([31, 32, 33, 34, 35, 36], timestamp: cut))
        #expect(await waitUntil { await output.handoffs == 3 })
        #expect(await waitUntil { await values.values.count == 3 })
        #expect(await values.values[2].isValid)
        let samples = await output.render(frames: 6)
        #expect(samples == (committed ? [34, 35, 36, 0, 0, 0] : [11, 12, 13, 31, 32, 33]))
        #expect(await output.fullClears == 0)
        #expect(await output.stops == 0)
        #expect(await fixture.connection.playerStreamActive)
        await fixture.connection.shutdown()
        consumer.cancel()
        #expect(!old[0].isValid)
    }

    @Test func partialClearPreservesEarlierFrameConfigurationAndReplacementValidity() async throws {
        let mailbox = VisualizerFrameMailbox(capacityBytes: 1_024, now: { PresentationInstant(rawMicroseconds: 0) })
        let fixture = try await makeEstablishedConnection(
            clock: StubClock(), activeRoles: [.visualizerV1], visualizerDelivery: mailbox, roles: [.visualizerV1],
            initialVisualizerState: VisualizerStateObject(types: [.loudness], rateMax: 60)
        )
        await fixture.connection.establishTestClockSync()
        try await fixture.connection.publishClientState()
        func announce(_ rate: Int) async throws {
            try await fixture.server.injectText(encode(StreamStartMessage(payload: StreamStartPayload(
                player: nil, artwork: nil, visualizer: StreamStartVisualizer(types: [.loudness], rateMax: rate)
            ))))
        }
        func visualizer(_ timestamp: Int64) -> Data {
            var data = Data([BinaryMessageType.visualizerLoudness.rawValue])
            var timestamp = timestamp.bigEndian
            withUnsafeBytes(of: &timestamp) { data.append(contentsOf: $0) }
            data.append(contentsOf: [0, 1])
            return data
        }
        let frameBytes = WireValidation.visualizerHeaderBytes + 2
        let subscription = try VisualizerFrameSubscription(acquiring: mailbox)
        let start = MonotonicClock.absoluteMicroseconds() + 10_000_000
        try await announce(30)
        await fixture.server.injectBinary(visualizer(start))
        await fixture.server.injectBinary(visualizer(start + 1_000))
        #expect(await waitUntil { mailbox.retainedByteCount == frameBytes * 2 })
        try await announce(60)
        try await fixture.server.injectText(encode(StreamClearMessage(payload: StreamClearPayload(
            roles: [StreamRole.visualizer.rawValue], fromTimestamp: start + 1_000
        ))))
        #expect(await waitUntil { mailbox.retainedByteCount == frameBytes })
        await fixture.server.injectBinary(visualizer(start + 1_000))
        #expect(await waitUntil { mailbox.retainedByteCount == frameBytes * 2 })
        var iterator = subscription.makeAsyncIterator()
        let prefix = try #require(await iterator.next())
        let replacement = try #require(await iterator.next())
        #expect(prefix.serverTimestamp == start)
        #expect(prefix.configuration.rateMax == 30)
        #expect(replacement.configuration.rateMax == 60)
        #expect(replacement.serverTimestamp == start + 1_000)
        #expect(prefix.isValid && replacement.isValid)
        await fixture.server.injectBinary(visualizer(start))
        try await fixture.server.injectText(encode(StreamClearMessage(payload: StreamClearPayload(roles: [StreamRole.visualizer.rawValue]))))
        #expect(await waitUntil { !prefix.isValid && !replacement.isValid })
        #expect(mailbox.retainedByteCount == 0)
        await fixture.connection.shutdown()
    }

    @Test(arguments: [
        #"{}"#,
        #"{"server_transmitted":0,"from_timestamp":null}"#,
        #"{"server_transmitted":0,"from_timestamp":1.5}"#,
        #"{"server_transmitted":0,"roles":[]}"#,
        #"{"server_transmitted":0,"roles":["artwork"]}"#
    ])
    func malformedPartialClearClosesAuthenticatedSession(payload: String) async throws {
        let fixture = try await makeEstablishedConnection()
        await fixture.server.injectText("{\"type\":\"stream/clear\",\"payload\":\(payload)}")
        #expect(await waitUntil { await fixture.transport.disconnectCalled })
        await fixture.connection.shutdown()
    }

    private func encode(_ message: some Encodable) throws -> String {
        try #require(String(data: JSONEncoder().encode(message), encoding: .utf8))
    }

    private func frame(_ samples: [Int16], timestamp: Int64) -> Data {
        var data = Data([BinaryMessageType.audioChunk.rawValue])
        var timestamp = timestamp.bigEndian
        var sendAhead: UInt32 = 0
        withUnsafeBytes(of: &timestamp) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &sendAhead) { data.append(contentsOf: $0) }
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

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
    /// Every player format these transcripts announce.
    private static func announcedFormats() throws -> [AudioFormatSpec] {
        try [(44_100, 16), (48_000, 16), (48_000, 24)].map { sampleRate, bitDepth in
            try AudioFormatSpec(codec: .pcm, channels: 1, sampleRate: sampleRate, bitDepth: bitDepth)
        }
    }

    @Test func audioHoldIsInheritedByStartupAndHeldFormatChange() async throws {
        let clock = StubClock()
        let output = SelectivePCMOutput()
        let scheduler = AudioScheduler(clockSync: clock, playbackWindow: 100, releaseLeadTime: 100, now: { 0 })
        let engine = AudioEngine(output: output, scheduler: scheduler, clock: clock)
        let fixture = try await makeEstablishedConnection(clock: clock, playerFormats: Self.announcedFormats(), engine: engine)
        await fixture.connection.establishTestClockSync()
        try await fixture.connection.publishClientState()
        try await engine.setOutputSuppressed(true)
        for rate in [44_100, 48_000] {
            try await fixture.server.injectText(encode(StreamStartMessage(payload: StreamStartPayload(
                player: StreamStartPlayer(codec: AudioCodec.pcm.rawValue, sampleRate: rate, channels: 1, bitDepth: 16, codecHeader: nil),
                artwork: nil, visualizer: nil
            ))))
            await fixture.server.injectBinary(frame([11, 12, 13], timestamp: Int64(rate) * 100))
        }
        #expect(await waitUntil { await engine.appliedCommandKinds().filter { $0 == .chunk }.count == 2 })
        #expect(await output.handoffs == 0)
        try await engine.setOutputSuppressed(false)
        await fixture.server.injectBinary(frame([31, 32, 33], timestamp: 5_000_000))
        #expect(await waitUntil { await output.handoffs == 1 })
        #expect(await output.render(frames: 3) == [31, 32, 33])
        #expect(await fixture.connection.playerStreamActive)
        await fixture.connection.shutdown()
    }

    @Test func audioHoldRetiresSuspendedPCMAndResumesCurrentStream() async throws {
        let clock = StubClock()
        let output = SelectivePCMOutput()
        let scheduler = AudioScheduler(clockSync: clock, playbackWindow: 100, releaseLeadTime: 100, now: { 0 })
        let engine = AudioEngine(output: output, scheduler: scheduler, clock: clock)
        let fixture = try await makeEstablishedConnection(clock: clock, playerFormats: Self.announcedFormats(), engine: engine)
        await fixture.connection.establishTestClockSync()
        try await fixture.connection.publishClientState()
        try await fixture.server.injectText(encode(StreamStartMessage(payload: StreamStartPayload(
            player: StreamStartPlayer(codec: AudioCodec.pcm.rawValue, sampleRate: 48_000, channels: 1, bitDepth: 16, codecHeader: nil),
            artwork: nil, visualizer: nil
        ))))
        #expect(await waitUntil { await output.isPlaying })
        let oldTimestamp: Int64 = 1_000_000
        await output.suspendSubmission(at: oldTimestamp)
        await fixture.server.injectBinary(frame([11, 12, 13], timestamp: oldTimestamp))
        #expect(await waitUntil { await output.suspendedTimestamp == oldTimestamp })
        try await engine.setOutputSuppressed(true)
        await fixture.server.injectBinary(frame([21, 22, 23], timestamp: oldTimestamp + 1_000))
        #expect(await waitUntil { await engine.appliedCommandKinds().filter { $0 == .chunk }.count == 2 })
        try await engine.setOutputSuppressed(false)
        await output.releaseSubmission()
        await fixture.server.injectBinary(frame([31, 32, 33], timestamp: oldTimestamp + 2_000))
        #expect(await waitUntil { await output.handoffs == 1 })
        #expect(await output.render(frames: 3) == [31, 32, 33])
        #expect(await output.stops == 0)
        #expect(await fixture.connection.playerStreamActive)
        await fixture.connection.shutdown()
    }

    @Test(arguments: [false, true], [44_100, 48_000])
    func authenticatedPartialClearPreservesPrefixAndSuppressesCommittedReplacement(committed: Bool, sampleRate: Int) async throws {
        let clock = StubClock()
        let output = SelectivePCMOutput()
        let scheduler = AudioScheduler(clockSync: clock, playbackWindow: 100, releaseLeadTime: 100, now: { 0 })
        let engine = AudioEngine(output: output, scheduler: scheduler, clock: clock)
        let audio = AsyncStream<AudioChunk>.makeStream()
        let values = ClearAudioValues()
        let fixture = try await makeEstablishedConnection(
            clock: clock, playerFormats: Self.announcedFormats(), engine: engine, audioSink: audio.continuation
        )
        let consumer = Task { for await value in audio.stream {
            await values.append(value)
        } }
        await fixture.connection.establishTestClockSync()
        try await fixture.connection.publishClientState()
        let delayMs = committed ? 250 : 0
        try await fixture.connection.setOutputDelay(delayMs)
        #expect(await waitUntil {
            let messages = await fixture.server.clientJSONMessages(ofType: ClientStateMessage.typeString)
            return messages.contains { data in
                (try? JSONDecoder().decode(ClientStateMessage.self, from: data).payload.player?.outputDelayMs) == delayMs
            }
        })
        try await fixture.server.injectText(encode(StreamStartMessage(payload: StreamStartPayload(
            player: StreamStartPlayer(codec: AudioCodec.pcm.rawValue, sampleRate: sampleRate, channels: 1, bitDepth: 16, codecHeader: nil),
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

    @Test(arguments: [16, 24])
    func authenticatedRateAndBitWidthTransitionKeepsReceiptFormat(bitDepth: Int) async throws {
        let clock = StubClock()
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, playbackWindow: 100, releaseLeadTime: 100, now: { 0 })
        let engine = AudioEngine(output: output, scheduler: scheduler, clock: clock)
        let audio = AsyncStream<AudioChunk>.makeStream()
        let values = ClearAudioValues()
        let fixture = try await makeEstablishedConnection(
            clock: clock, playerFormats: Self.announcedFormats(), engine: engine, audioSink: audio.continuation
        )
        let consumer = Task { for await value in audio.stream {
            await values.append(value)
        } }
        await fixture.connection.establishTestClockSync()
        try await fixture.connection.publishClientState()
        let original = try AudioFormatSpec(codec: .pcm, channels: 1, sampleRate: 44_100, bitDepth: 16)
        let replacement = try AudioFormatSpec(codec: .pcm, channels: 1, sampleRate: 48_000, bitDepth: bitDepth)
        for (index, format) in [original, replacement].enumerated() {
            try await fixture.server.injectText(encode(StreamStartMessage(payload: StreamStartPayload(
                player: StreamStartPlayer(
                    codec: format.codec.rawValue,
                    sampleRate: format.sampleRate,
                    channels: format.channels,
                    bitDepth: format.bitDepth,
                    codecHeader: nil
                ), artwork: nil, visualizer: nil
            ))))
            await fixture.server.injectBinary(frame(
                [Int16(index + 1), Int16(index + 2), Int16(index + 3)],
                timestamp: Int64(index) * 1_000 + 1_000_000
            ))
        }
        #expect(await waitUntil { await output.decodedInputs.count == 2 })
        #expect(await output.decodedFormats == [original, replacement])
        #expect(await output.decodedInputs == [[Int16(1), 2, 3], [Int16(2), 3, 4]].map { $0.withUnsafeBytes { Data($0) } })
        try await fixture.server.injectText(encode(StreamClearMessage(payload: StreamClearPayload(
            roles: [StreamRole.player.rawValue], fromTimestamp: 1_001_000
        ))))
        #expect(await waitUntil {
            let received = await values.values
            return received.count == 2 && !received[1].isValid
        })
        #expect(await values.values[0].isValid)
        await fixture.server.injectBinary(frame([7, 8, 9], timestamp: 1_001_000))
        #expect(await waitUntil { await output.decodedInputs.count == 3 })
        #expect(await output.decodedFormats == [original, replacement, replacement])
        #expect(await waitUntil { await values.values.count == 3 })
        #expect(await values.values[2].isValid)
        await fixture.connection.shutdown()
        consumer.cancel()
    }

    @Test func suspendedStartupAndDeferredTailRespectPartialClear() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SelectivePCMOutput()
        let scheduler = AudioScheduler(clockSync: clock, playbackWindow: 100, releaseLeadTime: 100, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupMinBufferMs: 200,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        let fixture = try await makeEstablishedConnection(clock: clock, playerFormats: Self.announcedFormats(), engine: engine)
        await fixture.connection.establishTestClockSync()
        try await fixture.connection.publishClientState()
        await time.releaseSleeps()
        await output.suspendSubmission(at: 0)
        try await fixture.server.injectText(encode(StreamStartMessage(payload: StreamStartPayload(
            player: StreamStartPlayer(codec: AudioCodec.pcm.rawValue, sampleRate: 48_000, channels: 1, bitDepth: 16, codecHeader: nil),
            artwork: nil, visualizer: nil
        ))))
        await fixture.server.injectBinary(frame([11, 12, 13], timestamp: 0))
        #expect(await waitUntil { await output.suspendedTimestamp == 0 })
        await fixture.server.injectBinary(frame([21, 22, 23], timestamp: 50_000))
        #expect(await waitUntil { await engine.appliedCommandKinds().count(where: { $0 == .chunk }) == 2 })
        try await fixture.server.injectText(encode(StreamClearMessage(payload: StreamClearPayload(
            roles: [StreamRole.player.rawValue], fromTimestamp: 0
        ))))
        #expect(await waitUntil { await output.partialClears == 1 })
        await fixture.server.injectBinary(frame([31, 32, 33], timestamp: 0))
        #expect(await waitUntil { await engine.appliedCommandKinds().count(where: { $0 == .chunk }) == 3 })
        await output.releaseSubmission()
        #expect(await waitUntil { await output.submittedTimestamps == [0] })
        #expect(await output.render(frames: 3) == [31, 32, 33])
        #expect(await output.stops == 0)
        await fixture.connection.shutdown()
    }

    @Test func publishedRunningLeadCoversBackendHoldAcrossPartialClear() async throws {
        let clock = StubClock()
        let output = SelectivePCMOutput()
        await output.setBackendHold(6_000_001)
        let scheduler = AudioScheduler(clockSync: clock, playbackWindow: 100, releaseLeadTime: 100, now: { 0 })
        let engine = AudioEngine(output: output, scheduler: scheduler, clock: clock)
        let fixture = try await makeEstablishedConnection(
            clock: clock, playerFormats: Self.announcedFormats(), engine: engine, requiredLeadTimeMs: 1, minBufferMs: maxMinBufferMs
        )
        await fixture.connection.establishTestClockSync()
        try await fixture.connection.publishClientState()
        try await fixture.server.injectText(encode(StreamStartMessage(payload: StreamStartPayload(
            player: StreamStartPlayer(codec: AudioCodec.pcm.rawValue, sampleRate: 48_000, channels: 1, bitDepth: 16, codecHeader: nil),
            artwork: nil, visualizer: nil
        ))))
        #expect(await waitUntil { await fixture.connection.backendLeadTimeMs == 6_001 })
        try await fixture.server.injectText(encode(StreamClearMessage(payload: StreamClearPayload(
            roles: [StreamRole.player.rawValue], fromTimestamp: 1_000_000
        ))))
        #expect(await waitUntil { await output.partialClears == 1 })
        try await fixture.connection.publishClientState()
        let messages = await fixture.server.clientJSONMessages(ofType: ClientStateMessage.typeString)
        let states = try messages.map { try JSONDecoder().decode(ClientStateMessage.self, from: $0) }
        let running = try #require(states.last?.payload.player)
        #expect(running.requiredLeadTimeMs == 6_001)
        #expect(running.requiredLeadTimeMs * 1_000 >= 6_000_001)
        #expect(running.minBufferMs == maxMinBufferMs)
        #expect(running.minBufferMs < running.requiredLeadTimeMs)
        #expect(await fixture.connection.playerStreamActive)
        await fixture.connection.shutdown()
    }

    @Test(arguments: [false, true])
    func suspendedOldSubmissionCannotReturnAfterRepeatedCuts(endStream: Bool) async throws {
        let clock = StubClock()
        let output = SelectivePCMOutput()
        let scheduler = AudioScheduler(clockSync: clock, playbackWindow: 100, releaseLeadTime: 100, now: { 0 })
        let engine = AudioEngine(output: output, scheduler: scheduler, clock: clock)
        let audio = AsyncStream<AudioChunk>.makeStream()
        let values = ClearAudioValues()
        let fixture = try await makeEstablishedConnection(
            clock: clock, playerFormats: Self.announcedFormats(), engine: engine, audioSink: audio.continuation
        )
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
        await output.suspendSubmission(at: cut)
        await fixture.server.injectBinary(frame([11, 12, 13], timestamp: start))
        await fixture.server.injectBinary(frame([21, 22, 23], timestamp: cut))
        #expect(await waitUntil { await output.suspendedTimestamp == cut })
        try await fixture.server.injectText(encode(StreamClearMessage(payload: StreamClearPayload(
            roles: [StreamRole.player.rawValue], fromTimestamp: cut
        ))))
        #expect(await waitUntil { await output.partialClears == 1 })
        #expect(await waitUntil { await values.values.count == 2 })
        let old = await values.values
        #expect(old.map(\.serverTimestamp) == [start, cut])
        #expect(old[0].isValid && !old[1].isValid)
        await output.releaseSubmission()
        await fixture.server.injectBinary(frame([31, 32, 33], timestamp: cut))
        await fixture.server.injectBinary(frame([41, 42, 43], timestamp: cut + 1_000))
        #expect(await waitUntil { await output.submittedTimestamps == [start, cut, cut + 1_000] })
        try await fixture.server.injectText(encode(StreamClearMessage(payload: StreamClearPayload(
            roles: [StreamRole.player.rawValue], fromTimestamp: cut + 1_000
        ))))
        #expect(await waitUntil { await output.partialClears == 2 })
        await fixture.server.injectBinary(frame([51, 52, 53], timestamp: cut + 1_000))
        #expect(await waitUntil { await values.values.count == 5 })
        #expect(await waitUntil { await output.handoffs == 4 })
        let received = await values.values
        #expect(received.map(\.isValid) == [true, false, true, false, true])
        #expect(await output.render(frames: 9) == [11, 12, 13, 31, 32, 33, 51, 52, 53])
        if endStream {
            try await fixture.server.injectText(encode(StreamEndMessage(payload: StreamEndPayload(roles: [StreamRole.player.rawValue]))))
            #expect(await waitUntil { await output.stops == 1 })
        } else {
            try await fixture.server.injectText(encode(StreamClearMessage(payload: StreamClearPayload(roles: [StreamRole.player.rawValue]))))
            #expect(await waitUntil { await output.fullClears == 1 })
        }
        #expect(received.allSatisfy { !$0.isValid })
        #expect(await output.render(frames: 3) == [0, 0, 0])
        await fixture.connection.shutdown()
        consumer.cancel()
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

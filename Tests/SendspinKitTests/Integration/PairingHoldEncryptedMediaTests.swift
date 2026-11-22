import Foundation
@testable import SendspinKit
import Testing

private actor HeldMediaValues<Value: Sendable> {
    private(set) var values: [Value] = []
    func append(_ value: Value) {
        values.append(value)
    }
}

private enum HeldMediaStage: CaseIterable, Sendable {
    case idle, exhausted, dynamicAttempt, expiredAttempt, unsupportedStatic
}

@Suite("Encrypted pairing hold media")
struct PairingHoldEncryptedMediaTests {
    @MainActor
    @Test(arguments: HeldMediaStage.allCases)
    private func publicWindowDiscardsHeldPCMAndVisualizerWithoutReleaseBacklog(stage: HeldMediaStage) async throws {
        let output = SelectivePCMOutput()
        let client = try SendspinClient(
            identity: .generate(), name: "Held media", roles: [.playerV1, .visualizerV1, .colorV1],
            playerConfig: PlayerConfiguration(
                bufferCapacity: 65_536,
                supportedFormats: [AudioFormatSpec(codec: .pcm, channels: 1, sampleRate: 8_000, bitDepth: 16)],
                volumeMode: .none, emitRawAudioEvents: true
            ),
            visualizerConfig: VisualizerConfiguration(types: [.loudness], rateMax: 30),
            pairing: PairingConfiguration(
                pairingPsk: .generate(), store: InMemoryPairingRecordStore(), enabled: false,
                dynamicPairingCodeEnabled: true
            ),
            audioOutputCapabilityProvider: AudioOutputCapabilityService(),
            audioOutputFactory: { _, _ in output }
        )
        let audio = HeldMediaValues<AudioChunk>()
        let frames = HeldMediaValues<VisualizerFrame>()
        let subscription = try client.acquireVisualizerFrames()
        let audioConsumer = Task { for await value in client.audioChunks {
            await audio.append(value)
        } }
        let visualizerConsumer = Task { for await value in subscription {
            await frames.append(value)
        } }
        defer { audioConsumer.cancel(); visualizerConsumer.cancel() }
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        async let accepted: Void = client.acceptConnection(transport)
        try await server.establishSession(activities: [.playback], activeRoles: [.playerV1, .visualizerV1, .colorV1])
        try await accepted
        let connection = try #require(client.connection)
        try await synchronizeMediaClock(server, connection: connection)
        try await startMedia(server)
        try #require(await waitUntil { await connection.playerStreamActive })
        #expect(client.connectionState == .connected)
        #expect(await connection.visualizerStateSent)
        #expect(await connection.visualizerStreamActive)
        #expect(await connection.isClockSynced)
        let timestamp = await connection.clock.localTimeToServer(MonotonicClock.absoluteMicroseconds() + 1_000_000)
        try await sendMedia(server, timestamp: timestamp, sample: 123)
        try #require(await waitUntil { await audio.values.count == 1 })
        try #require(await waitUntil { await frames.values.count == 1 })
        try #require(await waitUntil { await output.handoffs > 0 })
        #expect(await output.render(frames: 1) == [123])
        let retainedAudio = try #require(await audio.values.first)
        let retainedFrame = try #require(await frames.values.first)
        let window = try await client.openPairingWindow()
        if stage == .exhausted {
            let owner = UUID()
            for _ in 0 ..< staticPairingWindowFailureLimit {
                let lease = try #require(await client.pairingWindowRuntime.admit(connection: owner, requiresOutputHold: false))
                await client.pairingWindowRuntime.failed(lease, flow: .staticCode)
                await client.pairingWindowRuntime.end(lease, reason: .cancelled)
            }
            #expect(await client.pairingWindow?.state == .exhausted)
        }
        if stage == .dynamicAttempt || stage == .expiredAttempt || stage == .unsupportedStatic {
            let hold = try #require(await client.pairingOutputHold)
            try await client.acknowledgePairingOutputSuppressed(hold.id)
            try await admitPairingSide(client, unsupportedStatic: stage == .unsupportedStatic)
            #expect(await client.pairingOutputHold?.id == hold.id)
            if stage == .expiredAttempt {
                await client.pairingWindowRuntime.expire(window)
                #expect(await client.pairingWindow == nil)
                #expect(await client.pairingOutputHold?.id == hold.id)
            }
        }
        #expect(!retainedAudio.isValid)
        #expect(!retainedFrame.isValid)
        #expect(client.currentVisualizerStreamConfiguration == nil)
        let handoffs = await output.handoffs
        let heldTimestamp = await connection.clock.localTimeToServer(MonotonicClock.absoluteMicroseconds() + 100_000)
        try await sendMedia(server, timestamp: heldTimestamp, sample: 456)
        try await server.sendJSON(#"{"type":"server/state","payload":{"color":{"timestamp":99}}}"#)
        try #require(await waitUntil { await connection.currentColorState?.serverTimestamp == 99 })
        #expect(await audio.values.count == 1)
        #expect(await frames.values.count == 1)
        #expect(await output.handoffs == handoffs)
        #expect(await output.render(frames: 1) == [0])
        if stage == .expiredAttempt {
            let attempt = try #require(client.currentPairing?.id)
            try await client.cancelPairing(attemptID: attempt)
            try await client.pairingWindowRuntime.awaitOutputTransition()
        } else {
            try await client.cancelPairingWindow(window)
        }
        #expect(await audio.values.count == 1)
        #expect(await frames.values.count == 1)
        let freshTimestamp = await connection.clock.localTimeToServer(MonotonicClock.absoluteMicroseconds() + 300_000)
        try await sendMedia(server, timestamp: freshTimestamp, sample: 789)
        try #require(await waitUntil { await audio.values.count == 2 })
        try #require(await waitUntil { await frames.values.count == 2 })
        try #require(await waitUntil { await output.handoffs > handoffs })
        #expect(await audio.values.last?.isValid == true)
        #expect(await frames.values.last?.isValid == true)
        #expect(await output.render(frames: 1) == [789])
        await client.close()
    }

    private func startMedia(_ server: MockNoiseServer) async throws {
        let start = StreamStartMessage(payload: StreamStartPayload(
            player: StreamStartPlayer(codec: AudioCodec.pcm.rawValue, sampleRate: 8_000, channels: 1, bitDepth: 16, codecHeader: nil),
            artwork: nil, visualizer: StreamStartVisualizer(types: [.loudness], rateMax: 30)
        ))
        try await server.sendJSON(#require(String(data: JSONEncoder().encode(start), encoding: .utf8)))
    }

    @MainActor
    private func admitPairingSide(_ client: SendspinClient, unsupportedStatic: Bool) async throws {
        let transport = MockTransport()
        let side = MockNoiseServer(transport: transport, psk: .sentinel)
        async let accepted: Void = client.acceptConnection(transport)
        try await side.establishSession(activities: [], activeRoles: [])
        try await accepted
        try #require(client.pairingConnection != nil)
        let method = unsupportedStatic ? PairMethod.staticPairingCode : PairMethod.dynamicPairingCode
        try await side.sendJSON("""
        {"type":"server/activate","payload":{"activities":["pairing"],"active_roles":[],
        "pairing":{"method":"\(method)","format":"digits"}}}
        """)
        if unsupportedStatic {
            try #require(await waitUntil { await side.clientJSONMessages(ofType: PairAbortMessage.typeString).count == 1 })
            #expect(await side.clientJSONMessages(ofType: ClientPairInitMessage.typeString).isEmpty)
        } else {
            try #require(await waitUntil { await side.clientJSONMessages(ofType: ClientPairInitMessage.typeString).count == 1 })
            let reply = ServerPairInitMessage(payload: ServerPairInitPayload(nonceA: Base64URL.encode(Data(repeating: 1, count: 32))))
            try await side.sendJSON(#require(String(data: JSONEncoder().encode(reply), encoding: .utf8)))
            try #require(await waitUntil { await MainActor.run { client.currentPairing?.code != nil } })
        }
    }

    private func synchronizeMediaClock(_ server: MockNoiseServer, connection: SendspinConnection) async throws {
        for index in 0 ..< ClockSyncBurstStateMachine.requestCount {
            try #require(await waitUntil { await server.clientJSONMessages(ofType: "client/time").count > index })
            let requests = await server.clientJSONMessages(ofType: "client/time")
            let timeRequest = try JSONDecoder().decode(ClientTimeMessage.self, from: requests[index])
            let now = MonotonicClock.absoluteMicroseconds()
            let response = ServerTimeMessage(payload: ServerTimePayload(
                clientTransmitted: timeRequest.payload.clientTransmitted, serverReceived: now, serverTransmitted: now
            ))
            try await server.sendJSON(#require(String(data: JSONEncoder().encode(response), encoding: .utf8)))
        }
        try #require(await waitUntil { await connection.playerStateSent })
        let clientTime = MonotonicClock.nowMicroseconds()
        let serverTime = await connection.clock.localTimeToServer(MonotonicClock.absoluteMicroseconds())
        await connection.applyClockSample(ServerTimeMessage(payload: ServerTimePayload(
            clientTransmitted: clientTime, serverReceived: serverTime, serverTransmitted: serverTime
        )), clientReceived: clientTime + 100)
    }

    private func sendMedia(_ server: MockNoiseServer, timestamp: Int64, sample: Int16) async throws {
        var audio = Data([BinaryMessageType.audioChunk.rawValue])
        var stamp = timestamp.bigEndian
        var ahead = UInt32(0).bigEndian
        audio.append(Data(bytes: &stamp, count: MemoryLayout<Int64>.size))
        audio.append(Data(bytes: &ahead, count: MemoryLayout<UInt32>.size))
        var pcm = sample.littleEndian
        audio.append(Data(bytes: &pcm, count: MemoryLayout<Int16>.size))
        try await server.sendEncrypted(audio)
        var visualizer = Data([BinaryMessageType.visualizerLoudness.rawValue])
        var future = timestamp.bigEndian
        visualizer.append(Data(bytes: &future, count: MemoryLayout<Int64>.size))
        visualizer.append(contentsOf: [0, 1])
        try await server.sendEncrypted(visualizer)
    }
}

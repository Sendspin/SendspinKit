import Foundation
@testable import SendspinKit

/// A copyable reference box for the move-only channel handoff. The connection
/// consumes the client-side channel before the box is returned.
final class EstablishedConnectionFixture: Sendable {
    let connection: SendspinConnection
    let server: MockNoiseServer
    let transport: MockTransport

    init(connection: SendspinConnection, server: MockNoiseServer, transport: MockTransport) {
        self.connection = connection
        self.server = server
        self.transport = transport
    }
}

/// Stereo 16-bit 44.1 kHz PCM, the player format most direct fixtures advertise and announce.
func stereoPCMFixtureFormat() throws -> AudioFormatSpec {
    try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 44_100, bitDepth: 16)
}

/// The FLAC counterpart of `stereoPCMFixtureFormat()`, for announcements that differ only in their header.
func stereoFLACFixtureFormat() throws -> AudioFormatSpec {
    try AudioFormatSpec(codec: .flac, channels: 2, sampleRate: 44_100, bitDepth: 16)
}

/// Direct-connection path: establish Noise, admit metadata before construction,
/// then transfer the encrypted channel to `SendspinConnection`.
func makeEstablishedConnection(
    transport suppliedTransport: MockTransport? = nil,
    clock suppliedClock: (any ClockSyncProtocol)? = nil,
    clockSyncNow: @escaping @Sendable () -> Int64 = { MonotonicClock.nowMicroseconds() },
    clockSyncSleep: @escaping @Sendable (Int64) async throws -> Void = { try await ClockSyncDeadline.sleep(until: $0) },
    admissionCoordinator: SessionAdmissionCoordinator? = nil,
    activities: Set<Activity> = [.playback],
    activeRoles: Set<VersionedRole> = [.playerV1],
    psk: Psk = .sentinel,
    pskCategory: PskCategory = .sentinel,
    matchedPskId: String? = nil,
    pairingStore: (any PairingRecordStore)? = nil,
    settingsRuntime: ClientSettingsRuntime? = nil,
    pairingConfigurationRuntime: PairingConfigurationRuntime? = nil,
    activationGate: ConnectionActivationGate? = nil,
    unpairedAccessEnabled: Bool = true,
    playerFormats: [AudioFormatSpec]? = nil,
    engine: AudioEngine? = nil,
    audioSink: AsyncStream<AudioChunk>.Continuation = AsyncStream<AudioChunk>.makeStream().1,
    artworkSink: AsyncStream<ArtworkData>.Continuation = AsyncStream<ArtworkData>.makeStream().1,
    visualizerSink: AsyncStream<VisualizerFrame>.Continuation = AsyncStream<VisualizerFrame>.makeStream().1,
    visualizerDelivery: VisualizerFrameMailbox? = nil,
    emitRawAudio: Bool = true,
    validity: SessionValidityToken = SessionValidityToken(),
    advertisedCommands: Set<PlayerCommand> = [.setOutputDelay],
    roles: Set<VersionedRole> = [.playerV1],
    initialVolume: Int = 100,
    initialMuted: Bool = false,
    initialArtworkState: ArtworkStateObject? = nil,
    initialVisualizerState: VisualizerStateObject? = nil,
    scheduleNow: @escaping @Sendable () -> Int64 = { MonotonicClock.absoluteMicroseconds() },
    scheduleSleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
        try await Task.sleep(for: duration)
    },
    requiredLeadTimeMs: Int = defaultRequiredLeadTimeMs,
    minBufferMs: Int = defaultMinBufferMs,
    artworkObserver: (@Sendable (ArtworkData) -> Void)? = nil,
    startConnection: Bool = true
) async throws -> EstablishedConnectionFixture {
    // Ordinary direct fixtures model an already-established session. Clock tests
    // supply their own clock so their initial filter state remains meaningful.
    let clock: any ClockSyncProtocol
    if let suppliedClock {
        clock = suppliedClock
    } else {
        let establishedClock = ClockSynchronizer()
        await establishedClock.processServerTime(clientTransmitted: 1, serverReceived: 2, serverTransmitted: 2, clientReceived: 3)
        clock = establishedClock
    }
    let transport = suppliedTransport ?? MockTransport()
    let server = MockNoiseServer(transport: transport, psk: psk)
    let clientIdentity = SendspinIdentity.generate()
    let accepted = Task { () throws in
        try await server.respondToHandshake()
    }

    let outcome = try await NoiseSessionEstablisher.establish(
        on: transport,
        identity: clientIdentity,
        suite: .chaChaPoly,
        candidates: [PskCandidate(psk: psk, category: pskCategory)]
    )
    try await accepted.value
    let admittedServerId = outcome.serverId
    let outcomeIdentityPrivateKey = clientIdentity.privateKey
    let outcomeServerStaticPublicKey = outcome.serverStaticPublicKey
    let outcomeSuite = outcome.suite
    let channel = outcome.takeChannel()
    await transport.installEncryptedTextSender(server.encryptedTextSender())
    await transport.installEncryptedBinarySender(server.encryptedBinarySender())

    let directEngine: AudioEngine = if let engine {
        engine
    } else {
        try AudioEngine(
            clock: clock,
            config: PlayerConfiguration(
                bufferCapacity: 100_000,
                supportedFormats: [AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 44_100, bitDepth: 16)]
            ),
            audioOutputFactory: { _, _ in NoOpAudioOutput() }
        )
    }

    let connection = SendspinConnection(
        transport: transport,
        channel: channel,
        serverId: admittedServerId,
        serverName: "Direct Test Server",
        activities: activities,
        activeRoles: activeRoles,
        // A fixture that starts in pairing models one counted pairing activation.
        pairingActivationCount: activities.contains(.pairing) ? 1 : 0,
        pskCategory: pskCategory,
        matchedPskId: matchedPskId ?? psk.pskId,
        pairingStore: pairingStore,
        settingsRuntime: settingsRuntime,
        pairingConfigurationRuntime: pairingConfigurationRuntime,
        identityPrivateKey: outcomeIdentityPrivateKey,
        serverStaticPublicKey: outcomeServerStaticPublicKey,
        suite: outcomeSuite,
        candidateProvider: { [psk] in
            [PskCandidate(psk: psk, category: pskCategory, requiredServerId: nil)]
        },
        clientHelloPayload: ClientHelloPayload(
            name: "Test Client",
            deviceInfo: nil,
            supportedPairMethods: [:],
            unpairedAccess: UnpairedAccessAdvertisement(enabled: unpairedAccessEnabled),
            supportedRoles: Array(roles),
            playerV1Support: nil,
            visualizerV1Support: nil
        ),
        unpairedAccessEnabled: unpairedAccessEnabled,
        effectivePlayerFormats: playerFormats,
        scheduleNow: scheduleNow,
        scheduleSleep: scheduleSleep,
        audioSink: audioSink,
        artworkSink: artworkSink,
        visualizerSink: visualizerSink,
        visualizerDelivery: visualizerDelivery,
        activationGate: activationGate,
        admissionCoordinator: admissionCoordinator,
        emitRawAudio: emitRawAudio,
        artworkObserver: artworkObserver,
        validity: validity,
        advertisedCommands: advertisedCommands,
        roles: roles,
        initialVolume: initialVolume,
        initialMuted: initialMuted,
        initialArtworkState: initialArtworkState,
        initialVisualizerState: initialVisualizerState,
        requiredLeadTimeMs: requiredLeadTimeMs,
        minBufferMs: minBufferMs,
        clock: clock,
        clockSyncNow: clockSyncNow,
        clockSyncSleep: clockSyncSleep,
        engine: directEngine
    )
    if startConnection {
        await connection.start()
    }
    await server.startReadback()
    return EstablishedConnectionFixture(connection: connection, server: server, transport: transport)
}

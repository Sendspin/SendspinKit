import CryptoKit
import Foundation
import os

/// Core audio and control streaming actor.
///
/// Owns the physical socket lifetime (transport), the ordered message loop
/// (frame classification and routing), the protocol-intent gates (stream active flags),
/// clock synchronization, the audio engine, and a supervisor task.
///
/// **Isolation guarantee:** `SendspinConnection` holds no `SendspinClient` reference
/// and imports nothing `@MainActor`-isolated. The dependency is strictly one-way
/// (facade → connection → engine), proven at compile time.
///
/// Emits control-plane events on a control stream (`ConnectionEvent`) and yields
/// binary data off-main directly to the public continuation, guarded by a session
/// validity token that silently drops stale events after reconnect.
actor SendspinConnection {
    // Dependencies
    let transport: any SendspinTransport
    var channel: NoiseChannel
    let clock: any ClockSyncProtocol
    let audioEngine: AudioEngine
    let audioSink: AsyncStream<AudioChunk>.Continuation
    let artworkSink: AsyncStream<ArtworkData>.Continuation
    let visualizerSink: AsyncStream<VisualizerFrame>.Continuation
    let visualizerDelivery: VisualizerFrameMailbox?
    let dataDelivery: ConnectionDataDelivery?
    let activationGate: ConnectionActivationGate?
    nonisolated let admissionID: UUID
    let admissionCoordinator: SessionAdmissionCoordinator?
    var pairingInitSent = false
    var activationGeneration: UInt64 = 0
    var transportCloseStarted = false
    var teardownStarted = false

    func closeTransport() async {
        guard !transportCloseStarted else { return }
        transportCloseStarted = true
        await transport.disconnect()
    }

    let emitRawAudio: Bool
    let artworkObserver: (@Sendable (ArtworkData) -> Void)?
    let validity: SessionValidityToken

    /// Reusable decoder for inbound control frames, stored to avoid a per-message
    /// allocation. Safe as actor-isolated state: `route(text:)` is the sole,
    /// serialized user. Plain config — message types map snake_case via explicit
    /// `CodingKeys`, so no key-decoding strategy is needed.
    let inboundDecoder = JSONDecoder()

    /// Outbound control-plane sink. Depth-tracked: the facade drain calls
    /// `decrementDepth()` per consumed event (immutable Sendable, cross-actor safe).
    nonisolated let controlSink: ControlEventSink

    // Lifecycle state
    var lifecycle: ConnectionLifecycle = .idle
    var shuttingDown = false
    var disconnectReason: DisconnectReason?
    var supervisorTask: Task<Void, Never>?
    private(set) var supervisorSpawnCount: Int = 0

    /// Exact player catalog advertised for this session. `nil` for non-player clients.
    nonisolated let effectivePlayerFormats: [AudioFormatSpec]?
    let outputSampleRatePolicy: OutputSampleRatePolicy?

    /// Session-scoped route negotiation state. Snapshot ownership remains on the facade;
    /// this actor retains only the latest value needed to make protocol decisions.
    var outputSnapshot: AudioOutputSnapshot?
    var latestOutputSnapshotSequence: UInt64
    var settledOutputSampleRate: Int?
    var outputFormatStatus: OutputFormatStatus?
    var pendingOutputFormatRequest: PendingOutputFormatRequest?
    /// Advances only when the observed output sample rate changes while a stream is active.
    var outputRouteEpoch: UInt64 = 0
    /// Remains set until an accepted stream start retires PCM from the invalidated route.
    var routeInvalidationPending = false
    var automaticRequestsSuppressed = false
    var handledAutomaticSampleRate: Int?
    var outputSettleTask: Task<Void, Never>?
    var outputRequestDeadlineTask: Task<Void, Never>?
    var outputNegotiationGeneration: UInt64 = 0
    let outputSettleInterval: Duration
    let outputRequestTimeout: Duration
    let outputNegotiationSleep: @Sendable (Duration) async throws -> Void
    let scheduleNow: @Sendable () -> Int64
    let scheduleSleep: @Sendable (Duration) async throws -> Void

    /// Clock-sync sender task. Starts when the message loop begins after handoff
    /// and is cancelled on teardown.
    var clockSyncTask: Task<Void, Never>?
    var clockBurst = ClockSyncBurstStateMachine()
    let clockSyncNow: @Sendable () -> Int64
    let clockSyncSleep: @Sendable (Int64) async throws -> Void
    let clockSyncWake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var clockSyncDeadlineTask: Task<Void, Never>?

    // Protocol-intent gates for inbound stream data. Internal so same-module
    // SendspinConnection extensions can split implementation across files; the
    // message handlers remain the single writer. Request-format sends are allowed
    // even when these are false, per spec.
    var playerStreamActive = false
    var artworkStreamActive = false
    var visualizerStreamActive = false
    var visualizerStreamConfiguration: VisualizerStreamConfiguration?
    /// Invalidates queued public frames when the visualizer stream boundary advances.
    var visualizerFrameValidity = VisualizerFrameValidity()
    let audioReceipts = MediaReceiptSegments()
    let visualizerReceipts = MediaReceiptSegments()
    /// Local display timestamps must not rewind during an in-place stream/start.
    var visualizerTimestampFloor: Int64?
    var artworkStateSent = false
    var artworkStreamChannels: [StreamArtworkChannelConfig] = []
    /// One token per artwork channel; replacing a channel's token discards only that channel's undelivered image.
    var artworkPendingValidity = (0 ..< WireValidation.maximumArtworkChannels).map { _ in SessionValidityToken() }
    /// Travels with every delivered image and clear; replaced only when the artwork stream ends or the role is removed.
    var artworkStreamValidity = SessionValidityToken()
    var artworkTransfer: ArtworkTransfer?
    var artworkPending: [Int: ScheduledArtwork] = [:]
    var artworkScheduleTasks: [Int: Task<Void, Never>] = [:]
    var metadataPending: ScheduledMetadata?
    var metadataScheduleTask: Task<Void, Never>?
    var colorPending: ScheduledColor?
    var colorScheduleTask: Task<Void, Never>?
    var isClockSynced = false
    var announcedPlayerStream: (format: AudioFormatSpec, codecHeader: Data?)?
    enum PlayerStartState: Equatable {
        case none
        case pending(UInt64)
        case started(UInt64)
        case failed(UInt64)
    }

    var playerStartState: PlayerStartState = .none
    var playerStartGeneration: UInt64 = 0
    var playerStartedEventEmitted = false
    /// Written from several places (this method, the engine report drain, stream-start
    /// validation). `operationalStateEpoch` stamps every one of them so a rollback can
    /// tell "nothing moved" from "something moved to the same value".
    var clientOperationalState: EngineSyncState = .synchronized {
        didSet { operationalStateEpoch += 1 }
    }

    private(set) var operationalStateEpoch = 0

    /// State publication is serialized by the actor; every publication is a full snapshot.
    var clientStateSendInFlight = false
    var clientStateDirty = false
    var clientStateClockReady = false
    // Availability opens only after a successful client/state publication.
    var publishedAvailability = false

    /// Outbound whole-message fence: nonces burn per fragment up front and the
    /// fragments must reach the transport with nothing interleaved, so one
    /// message sends at a time; the rest park on `outboundWaiters` (FIFO).
    var outboundInFlight = false
    var outboundWaiters: [CheckedContinuation<Void, Never>] = []
    /// Set when an outbound send fails: a burned nonce makes the channel
    /// crypto-dead, so queued and later senders must fail without encrypting.
    var outboundFailed = false
    /// Authorization retained only for the terminal abort of the attempt that was just cleared.
    var pairingAbortAuthorization: PairingAttemptID?

    /// Server info
    var currentServerId: String?
    var serverName: String
    let serverLanguages: [String]
    var activities: Set<Activity>
    var pskCategory: PskCategory
    var matchedPskId: String
    let pairingStore: (any PairingRecordStore)?
    var pairingProtectionLease: PairingRecordProtectionLease?
    let pairingConfigurationRuntime: PairingConfigurationRuntime?
    let pairingAttemptTimeout: Duration
    let pairingWindowRuntime: PairingWindowRuntime
    var pairingWindowReservation: PairingInitAuthorization.Reservation?
    var pairingInitRetryClaim: UUID?
    var pairingInitMissedReconcile: PairingAttemptID?
    #if DEBUG
        var pairingInitRetryGate: (@Sendable () async -> Void)?
        func setPairingInitRetryGate(_ gate: (@Sendable () async -> Void)?) {
            pairingInitRetryGate = gate
        }
    #endif
    var pairingWindowObserver: Task<Void, Never>?
    var pairingPskCandidateGenerator: @Sendable () -> Psk = { Psk.generate() }

    func setPairingPskCandidateGenerator(_ generator: @escaping @Sendable () -> Psk) {
        pairingPskCandidateGenerator = generator
    }

    #if DEBUG
        let nonceBOverride: Data?
        let pairingHandshakeHashOverride: Data?
        let pairingScalarBOverride: Data?
    #endif
    var sessionContext: ActivationAdmissibility.SessionContext
    let identityPrivateKey: Curve25519.KeyAgreement.PrivateKey
    let serverStaticPublicKey: Curve25519.KeyAgreement.PublicKey
    let suite: NoiseCipherSuite
    let candidateProvider: @Sendable () async throws -> [PskCandidate]
    let clientHelloPayload: ClientHelloPayload
    var rehandshakeInProgress = false
    nonisolated var isRehandshakeInProgress: Bool {
        get async { await rehandshakeInProgress }
    }

    var awaitingRehandshakeActivation = false
    var activeRoles: Set<VersionedRole>
    /// Set synchronously when an admitted pairing activation starts setup. It
    /// covers the suspension before a concrete PSK/code attempt is installed.
    var pairingAttemptActive = false
    /// Identity exists before any awaited setup work: created at pairing admission, or
    /// preallocated at construction for a session that can begin pairing.
    var pairingAttemptID: PairingAttemptID?
    /// The admitting activation's pairing index, non-nil for every admitted attempt. Its client
    /// messages carry this value; `pairingActivateCounter` may already count a later activation.
    var pairingAttemptIndex: UInt32?
    var pairingAttemptPeer: PairingPeer?
    var initialPairingActivation: PairingDirective?
    var pendingPairingPsk: Psk?
    var pairingAttemptTask: Task<Void, Never>?

    struct DynamicPairingAttempt {
        let format: PairingCodeFormat
        let pairingIndex: UInt32
        let nonceB: Data
        let commitB: Data
        var nonceA: Data?
        var prs: Data?
        var emission: PairingCodeEmission?
        /// The attempt-local round fed into the CPace sid: 1 on the first validated
        /// server/pair-init, incremented once per round. The authorizing pairing
        /// window owns the round limit and counts each round when it begins.
        var round: UInt32
        var sid: Data?
        var pairInitSent: Bool
        var serverShare: Data?
        var cpace: CPace?
        var secrets: CPaceSecrets?
        var clientConfirmationSent: Bool
    }

    struct StaticPairingAttempt {
        let pairingIndex: UInt32
        let sid: Data
        let prs: Data
        var serverShare: Data?
        var cpace: CPace?
        var secrets: CPaceSecrets?
        var clientConfirmationSent: Bool
    }

    var dynamicPairingAttempt: DynamicPairingAttempt?
    var staticPairingAttempt: StaticPairingAttempt?
    var pairingActivateCounter: UInt32 = 0
    var discardingPairingMessages = false

    /// Last metadata state applied from the current complete server/state role object.
    /// `nil` until the first object since the role became active, which applies whatever its timestamp.
    var currentMetadata: TrackMetadata?

    /// Last controller state applied from the current complete server/state role object.
    var currentControllerState: ControllerState?

    /// Last color state applied from the current complete server/state role object.
    /// `nil` until the first object since the role became active, which applies whatever its timestamp.
    var currentColorState: ColorState?

    /// Last group state, retained so partial group/update messages merge rather
    /// than clobber absent fields (e.g. a playback-only update keeps group id/name).
    var currentGroup: GroupInfo?

    // Player state for reporting
    var currentVolume: Int = 100
    var currentMuted: Bool = false
    var currentOutputDelayMs: Int = 0
    var preferredPlayerFormat: AudioFormatSpec?
    var artworkState: ArtworkStateObject?
    var visualizerState: VisualizerStateObject?
    var playerStateSent = false
    var visualizerStateSent = false
    let requiredLeadTimeMs: Int
    var backendLeadTimeMs = 0
    let minBufferMs: Int
    var derivedMinBufferMs: Int
    var arrivalDelaySamples: [Int64] = []
    var lastPublishedMinBufferMs: Int
    /// Consecutive observations required before publishing a changed estimate.
    var minBufferPersistenceCount = 0

    // Config info needed for client state assembly
    let playerRoleActive: Bool
    let roles: Set<VersionedRole>

    // MARK: - Initialization

    /// Advertised player commands (gate in handleServerCommand)
    var advertisedCommands: Set<PlayerCommand>
    let pairingTrust: PairingTrustRuntime?
    let settingsRuntime: ClientSettingsRuntime
    var settingsObserver: Task<Void, Never>?
    var initialClientStateSent = false
    var pairingTrustObserver: UUID?
    var beforeOutputDelayApplication: (@Sendable () async -> Void)?

    func setBeforeOutputDelayApplication(_ hook: (@Sendable () async -> Void)?) {
        beforeOutputDelayApplication = hook
    }

    var settingsTrustAllowed: Bool {
        pairingTrust?.allows(category: pskCategory, pskId: matchedPskId, serverId: currentServerId ?? "") ?? true
    }

    var remoteNamingAllowed: Bool {
        initialClientStateSent && !activeRoles.isEmpty && settingsRuntime.snapshot.remoteNamingEnabled && settingsTrustAllowed
    }

    var effectivePlayerCommands: Set<PlayerCommand> {
        var commands = advertisedCommands.subtracting([.setMultichannelGroup])
        if settingsRuntime.snapshot.remoteMultichannelGroupEnabled {
            commands.insert(.setMultichannelGroup)
        }
        if !settingsTrustAllowed {
            commands.subtract([.setOutputDelay, .setMultichannelGroup])
        }
        return commands
    }

    /// Create a connection with the given transport and engine.
    ///
    /// - Parameters:
    ///   - transport: The transport to read/write frames
    ///   - channel: The Noise channel owned by this connection
    ///   - serverId/serverName: The admitted server identity
    ///   - activities/activeRoles: The admitted session capabilities
    ///   - validity: Token guarding data-plane event emission
    ///   - advertisedCommands: The set of commands to accept from the server (gate in `handleServerCommand`)
    ///   - roles: The client roles for state reporting
    ///   - initialOutputDelayMs: Initial output delay in milliseconds
    ///   - clock: Clock sync instance (injected for testing; default creates a new `ClockSynchronizer`)
    ///   - engine: Audio engine (injected for testing; default creates a production engine)
    init(
        transport: any SendspinTransport,
        presentationGate: PairingPresentationGate = PairingPresentationGate(),
        channel: consuming NoiseChannel,
        serverId: String,
        serverName: String,
        serverLanguages: [String] = [],
        activities: Set<Activity>,
        activeRoles: Set<VersionedRole>,
        pairingActivationCount: UInt32,
        pskCategory: PskCategory,
        matchedPskId: String = "",
        pairingStore: (any PairingRecordStore)? = nil,
        pairingTrust: PairingTrustRuntime? = nil,
        settingsRuntime: ClientSettingsRuntime? = nil,
        pairingProtectionLease: PairingRecordProtectionLease? = nil,
        pairingConfigurationRuntime: PairingConfigurationRuntime? = nil,
        pairingAttemptTimeout: Duration = .seconds(120),
        pairingWindowRuntime: PairingWindowRuntime = PairingWindowRuntime(),
        nonceBOverride: Data? = nil,
        pairingHandshakeHashOverride: Data? = nil,
        pairingScalarBOverride: Data? = nil,
        identityPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        serverStaticPublicKey: Curve25519.KeyAgreement.PublicKey,
        suite: NoiseCipherSuite,
        candidateProvider: @escaping @Sendable () async throws -> [PskCandidate],
        clientHelloPayload: ClientHelloPayload,
        unpairedAccessEnabled: Bool = true,
        effectivePlayerFormats: [AudioFormatSpec]? = nil,
        outputSampleRatePolicy: OutputSampleRatePolicy? = nil,
        initialOutputSnapshot: AudioOutputSnapshot? = nil,
        initialOutputSnapshotSequence: UInt64 = 0,
        outputSettleInterval: Duration = .milliseconds(250),
        outputRequestTimeout: Duration = .seconds(3),
        outputNegotiationSleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        },
        scheduleNow: @escaping @Sendable () -> Int64 = { MonotonicClock.absoluteMicroseconds() },
        scheduleSleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        },
        audioSink: AsyncStream<AudioChunk>.Continuation = AsyncStream<AudioChunk>.makeStream().1,
        artworkSink: AsyncStream<ArtworkData>.Continuation = AsyncStream<ArtworkData>.makeStream().1,
        visualizerSink: AsyncStream<VisualizerFrame>.Continuation = AsyncStream<VisualizerFrame>.makeStream().1,
        visualizerDelivery: VisualizerFrameMailbox? = nil,
        dataDelivery: ConnectionDataDelivery? = nil,
        activationGate: ConnectionActivationGate? = nil,
        admissionID: UUID = UUID(),
        admissionCoordinator: SessionAdmissionCoordinator? = nil,
        emitRawAudio: Bool = true,
        artworkObserver: (@Sendable (ArtworkData) -> Void)? = nil,
        validity: SessionValidityToken,
        advertisedCommands: Set<PlayerCommand> = [.setOutputDelay],
        roles: Set<VersionedRole> = [],
        initialOutputDelayMs: Int = 0,
        initialPreferredPlayerFormat: AudioFormatSpec? = nil,
        initialVolume: Int = 100,
        initialMuted: Bool = false,
        initialArtworkState: ArtworkStateObject? = nil,
        initialVisualizerState: VisualizerStateObject? = nil,
        requiredLeadTimeMs: Int = defaultRequiredLeadTimeMs,
        minBufferMs: Int = defaultMinBufferMs,
        clock: any ClockSyncProtocol = ClockSynchronizer(),
        clockSyncNow: @escaping @Sendable () -> Int64 = { MonotonicClock.nowMicroseconds() },
        clockSyncSleep: @escaping @Sendable (Int64) async throws -> Void = { try await ClockSyncDeadline.sleep(until: $0) },
        engine: AudioEngine
    ) {
        controlSink = ControlEventSink(presentationGate: presentationGate)
        self.transport = transport
        self.channel = channel
        currentServerId = serverId
        self.serverName = serverName
        self.serverLanguages = serverLanguages
        self.activities = activities
        self.activeRoles = activeRoles
        let preallocatedPairing = pairingConfigurationRuntime != nil
            && (activities.isEmpty || activities.contains(.pairing))
        precondition(pairingActivationCount > 0 || !activities.contains(.pairing), "An admitted pairing activation is counted")
        pairingAttemptActive = activities.contains(.pairing)
        pairingActivateCounter = pairingActivationCount
        pairingAttemptIndex = activities.contains(.pairing) ? pairingActivationCount : nil
        pairingAttemptID = preallocatedPairing ? PairingAttemptID() : nil
        pairingAttemptPeer = preallocatedPairing
            ? PairingPeer(id: serverId, name: serverName)
            : nil
        initialPairingActivation = nil
        pendingPairingPsk = nil
        pairingAttemptTask = nil
        self.pskCategory = pskCategory
        self.matchedPskId = matchedPskId
        self.pairingStore = pairingStore
        self.settingsRuntime = settingsRuntime ?? ClientSettingsRuntime(name: clientHelloPayload.name)
        self.pairingTrust = pairingTrust ?? (pairingStore as? TrustAwarePairingRecordStore)?.trust
        self.pairingProtectionLease = pairingProtectionLease
        self.pairingConfigurationRuntime = pairingConfigurationRuntime
        self.pairingAttemptTimeout = pairingAttemptTimeout
        self.pairingWindowRuntime = pairingWindowRuntime
        #if DEBUG
            self.nonceBOverride = nonceBOverride
            self.pairingHandshakeHashOverride = pairingHandshakeHashOverride
            self.pairingScalarBOverride = pairingScalarBOverride
        #endif
        dynamicPairingAttempt = nil
        staticPairingAttempt = nil
        self.identityPrivateKey = identityPrivateKey
        self.serverStaticPublicKey = serverStaticPublicKey
        self.suite = suite
        self.candidateProvider = candidateProvider
        self.clientHelloPayload = clientHelloPayload
        sessionContext = ActivationAdmissibility.SessionContext(
            category: pskCategory,
            unpairedAccessEnabled: unpairedAccessEnabled,
            offeredPairMethods: []
        )
        self.effectivePlayerFormats = effectivePlayerFormats
        self.outputSampleRatePolicy = outputSampleRatePolicy
        outputSnapshot = initialOutputSnapshot
        latestOutputSnapshotSequence = initialOutputSnapshotSequence
        settledOutputSampleRate = initialOutputSnapshot?.sampleRate
        self.outputSettleInterval = outputSettleInterval
        self.outputRequestTimeout = outputRequestTimeout
        self.outputNegotiationSleep = outputNegotiationSleep
        self.scheduleNow = scheduleNow
        self.scheduleSleep = scheduleSleep
        self.audioSink = audioSink
        self.artworkSink = artworkSink
        self.visualizerSink = visualizerSink
        self.visualizerDelivery = visualizerDelivery
        self.dataDelivery = dataDelivery
        self.activationGate = activationGate
        self.admissionID = admissionID
        self.admissionCoordinator = admissionCoordinator
        self.emitRawAudio = emitRawAudio
        self.artworkObserver = artworkObserver
        self.validity = validity
        self.advertisedCommands = advertisedCommands
        preferredPlayerFormat = initialPreferredPlayerFormat
        artworkState = initialArtworkState
        visualizerState = initialVisualizerState
        playerRoleActive = roles.contains(.playerV1)
        self.roles = roles
        currentOutputDelayMs = initialOutputDelayMs
        currentVolume = initialVolume
        currentMuted = initialMuted
        self.requiredLeadTimeMs = requiredLeadTimeMs
        self.minBufferMs = minBufferMs
        derivedMinBufferMs = minBufferMs
        lastPublishedMinBufferMs = minBufferMs
        self.clock = clock
        self.clockSyncNow = clockSyncNow
        self.clockSyncSleep = clockSyncSleep
        audioEngine = engine
    }

    // MARK: - Public interface

    /// Control-plane event stream (terminates with `.disconnected`).
    nonisolated var events: AsyncMapSequence<AsyncStream<ControlEventReceipt>, ConnectionEvent> {
        controlSink.elements
    }

    /// Internal test access to the connection-owned engine. Kept off the facade
    /// so production `SendspinClient` cannot observe or command audio internals.
    nonisolated var audioEngineForTesting: AudioEngine {
        audioEngine
    }

    /// Send client state to the server (internal, called by facade).
    func sendClientState() async throws {
        try await publishClientState()
    }

    /// Update the live player command capability set and publish a complete state snapshot.
    func updateAdvertisedCommands(_ commands: Set<PlayerCommand>) async throws {
        advertisedCommands = commands
        try await publishClientState()
    }

    /// Update the preferred player format and publish it in client/state.
    func setPreferredPlayerFormat(_ format: AudioFormatSpec?) async throws {
        if let format {
            try PlayerConfiguration.validateSampleRate(format.sampleRate)
        }
        if let format, effectivePlayerFormats?.contains(format) != true {
            throw OutputFormatError.noMatchingFormat
        }
        try await applyPlayerFormatPreference(format)
    }

    func requireActiveRole(_ role: VersionedRole) throws {
        guard lifecycle == .running || lifecycle == .idle else { throw SendspinClientError.handshakeIncomplete }
        guard roles.contains(role), activeRoles.contains(role) else {
            throw SendspinClientError.roleNotActive(role)
        }
    }

    /// Apply an optimistic local volume change to the engine, then report it to the server.
    /// The connection owns both engine access and client/state serialization.
    func setVolume(_ volume: Int) async throws {
        currentVolume = volume
        await audioEngine.setGain(Float(volume) / 100.0)
        try await publishClientState()
    }

    /// Apply an optimistic local mute change to the engine, then report it to the server.
    func setMuted(_ muted: Bool) async throws {
        currentMuted = muted
        await audioEngine.setMuted(muted)
        try await publishClientState()
    }

    /// Enqueue an optimistic output-delay change in engine order, then report it to the server.
    func setOutputDelay(_ delayMs: Int) async throws {
        currentOutputDelayMs = delayMs
        audioEngine.commands.enqueue(.setOutputDelay(delayMs))
        try await publishClientState()
    }

    /// Tell the engine whether playback is suppressed by an external source.
    func setExternalSource(_ active: Bool) async {
        await audioEngine.setExternalSource(active)
    }

    /// Estimate current server time from the connection-owned clock sync state.
    func currentServerTimeMicroseconds(localNow: Int64) async -> Int64? {
        guard await clock.hasSynced else { return nil }
        return await clock.localTimeToServer(localNow)
    }

    /// Snapshot the connection-owned clock sync diagnostics.
    func currentClockSyncStats() async -> ClockSyncStats? {
        guard let snap = await clock.diagnosticSnapshot() else { return nil }
        return ClockSyncStats(
            offset: snap.offset,
            rtt: snap.rtt,
            rawRtt: snap.rawRtt,
            rawRttWasRejected: snap.rawRttWasRejected,
            drift: snap.drift,
            estimatedError: snap.estimatedError,
            sampleCount: snap.sampleCount
        )
    }

    /// Transition the operational state (the connection is the single writer)
    /// and notify the server. Rolls back and rethrows if the `client/state` send fails,
    /// so the facade can keep its optimistic state consistent.
    func setOperationalState(_ newState: EngineSyncState) async throws {
        let previous = clientOperationalState
        clientOperationalState = newState
        // No forced resend: only wire-visible changes flow. An engine error has no
        // wire representation; an external-source flip reaches the server because
        // `available` changes in the full state snapshot.
        let stamp = operationalStateEpoch
        do {
            try await publishClientState()
        } catch {
            // Roll back only if no other writer touched the state during the send. A value
            // comparison is not enough: the engine drain can independently set the same
            // state we requested, and rolling that back discards an authoritative write.
            if operationalStateEpoch == stamp {
                clientOperationalState = previous
            }
            throw error
        }
    }

    /// Mark the connection running and spawn its supervisor after any handoff setup.
    /// Idempotent: calling multiple times is a no-op.
    func prepareInitialPairingActivation(_ pairing: PairingDirective) {
        guard lifecycle == .idle else { return }
        initialPairingActivation = pairing
    }

    func settingsChanged() async {
        clientStateDirty = true
        guard lifecycle == .running, !activeRoles.isEmpty else { return }
        try? await publishClientState()
    }

    func pairingTrustChanged() async {
        guard lifecycle == .running else { return }
        try? await publishClientState()
    }

    func start() {
        if pairingTrustObserver == nil, let pairingTrust {
            pairingTrustObserver = pairingTrust.observe { [weak self] in
                Task { await self?.pairingTrustChanged() }
            }
            if let store = pairingStore as? TrustAwarePairingRecordStore {
                Task { try? await store.refresh() }
            }
        }
        guard supervisorTask == nil, lifecycle == .idle || lifecycle == .running else { return }
        lifecycle = .running
        let settingsVersion = settingsRuntime.snapshot.version
        let settingsEvents = settingsRuntime.changes()
        settingsObserver = Task { [weak self] in
            for await snapshot in settingsEvents {
                guard !Task.isCancelled else { return }
                guard snapshot.version > settingsVersion else { continue }
                await self?.settingsChanged()
            }
        }
        let windowEvents = pairingWindowRuntime.events
        pairingWindowObserver = Task { [weak self] in
            for await _ in windowEvents {
                guard !Task.isCancelled, let self else { return }
                await reconcilePairingWindowAuthorization()
            }
        }
        if case .longTerm = pskCategory, let pairingStore {
            let pskId = matchedPskId
            Task {
                do {
                    try await pairingStore.markUsed(pskId: pskId)
                } catch {
                    Log.client.error("Pairing record mark-used failed: \(error.localizedDescription)")
                }
            }
        }
        supervisorSpawnCount += 1

        supervisorTask = Task {
            if let admissionCoordinator {
                let decision = admissionCoordinator.register(
                    self, serverId: currentServerId ?? "", activities: activities
                )
                guard case let .admit(displacing) = decision else {
                    await rejectAdmission(declaresPairing: activities.contains(.pairing))
                    await finishTeardown(disconnectReason ?? .explicit(.concurrentAttempt))
                    return
                }
                await admissionCoordinator.disconnectRetired(displacing)
                guard admissionCoordinator.contains(id: admissionID), !shuttingDown else {
                    await finishTeardown(disconnectReason ?? .explicit(.anotherServer))
                    return
                }
            }
            await audioEngine.setPlaybackActivityEnabled(activities.contains(.playback))
            guard !shuttingDown, admissionCoordinator?.contains(id: admissionID) != false else {
                await finishTeardown(disconnectReason ?? .explicit(.anotherServer))
                return
            }
            if let initialPairingActivation {
                self.initialPairingActivation = nil
                await applyInitialPairingActivation(initialPairingActivation)
            }
            await runLoop()
            // An explicit local disconnect still wins; it is recorded before its first
            // suspension precisely so it beats the loss path.
            let observed = await transport.closeReason
            await finishTeardown(disconnectReason ?? .connectionLost(observed))
        }
    }

    /// Update access policy and close dependent unpaired sessions.
    func updateAccessPolicy(_ policy: AccessPolicy) async throws {
        let enabled = policy == .allowUnpaired
        sessionContext = ActivationAdmissibility.SessionContext(
            category: sessionContext.category,
            unpairedAccessEnabled: enabled,
            offeredPairMethods: sessionContext.offeredPairMethods,
            offeredDynamicFormats: sessionContext.offeredDynamicFormats
        )
        let dependsOnUnpairedAccess = activities.contains(.playback) || !activeRoles.isEmpty
        guard !enabled, pskCategory == .sentinel, dependsOnUnpairedAccess else { return }
        await disconnect(reason: .pairingRequired)
    }

    /// Graceful disconnect: send goodbye and close.
    /// Idempotent after lifecycle leaves `.running`.
    func disconnect(reason: GoodbyeReason) async {
        let disconnectStartedAt = MonotonicClock.absoluteMicroseconds()
        // Record the reason BEFORE the first await (wins a race with loss)
        shuttingDown = true
        disconnectReason = .explicit(reason)

        if lifecycle == .idle {
            await teardownFromIdle()
            return
        }

        guard lifecycle == .running else {
            // Not currently connected; wait for existing shutdown
            if let supervisor = supervisorTask {
                await supervisor.value
            }
            return
        }
        // Close the duplicate-goodbye window before the first suspension. A
        // concurrent disconnect now observes `.shuttingDown` and only waits for
        // the supervisor instead of sending its own `client/goodbye`.
        lifecycle = .shuttingDown

        // Send exactly one goodbye (best-effort; ignore send failures)
        let goodbyeStartedAt = MonotonicClock.absoluteMicroseconds()
        do {
            try await sendWrapped(ClientGoodbyeMessage(payload: GoodbyePayload(reason: reason)), bypassRehandshakeGate: true)
        } catch {
            Log.client.warning("Failed to send goodbye: \(error)")
        }

        let goodbyeUs = MonotonicClock.absoluteMicroseconds() - goodbyeStartedAt

        // This phase includes all of finishTeardown; its timings are nested,
        // not additional durations to add to close+teardown.
        let closeStartedAt = MonotonicClock.absoluteMicroseconds()
        // Close transport to trigger runLoop() return
        await closeTransport()

        // Await the supervisor
        if let supervisor = supervisorTask {
            await supervisor.value
        }
        let closeUs = MonotonicClock.absoluteMicroseconds() - closeStartedAt
        let disconnectUs = MonotonicClock.absoluteMicroseconds() - disconnectStartedAt
        Log.client.info(
            """
            disconnect: goodbye=\(goodbyeUs, privacy: .public)us \
            close+teardown=\(closeUs, privacy: .public)us total=\(disconnectUs, privacy: .public)us
            """
        )
    }

    /// Hard shutdown: no goodbye, kill transport, wait for supervisor.
    /// Idempotent.
    func shutdown() async {
        let alreadyShuttingDown = shuttingDown
        shuttingDown = true

        if lifecycle == .idle {
            await teardownFromIdle()
            return
        }

        if !alreadyShuttingDown {
            // First to call shutdown: invalidate and close
            validity.invalidate()
            await closeTransport()
        }

        // Wait for supervisor (same or new caller)
        if let supervisor = supervisorTask {
            await supervisor.value
        }
    }
}

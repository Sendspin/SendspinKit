import CryptoKit
import Foundation
import os

enum PairingProtocolError: Error {
    case invalidSequence
}

/// A `stream/start` role object that closes the connection.
enum StreamStartProtocolError: Error {
    case formatNotAdvertised
    case invalidFLACHeader
    case tooManyArtworkChannels
    case artworkDimensionNotPositive
    case visualizerRateNotPositive
    case missingVisualizerSpectrum
    case missingVisualizerDownbeatTracking
}

private let pairingMessageTypes: Set<String> = [
    ServerPairInitMessage.typeString, ServerPairAuthMessage.typeString,
    ServerPairConfirmMessage.typeString, ServerPairFinalizeMessage.typeString,
    ClientPairPendingMessage.typeString, ClientPairInitMessage.typeString,
    ClientPairAuthMessage.typeString, ClientPairRetryMessage.typeString,
    ClientPairConfirmMessage.typeString, ClientPairFinalizeMessage.typeString,
    PairAbortMessage.typeString
]

extension SendspinConnection {
    // MARK: - Frame routing

    /// Route a text frame: classify and dispatch.
    func route(text: String, clientReceived: Int64) async {
        guard let data = text.data(using: .utf8) else { return }

        guard let msgType = SendspinEncoding.messageType(of: data) else {
            await rejectProtocolMessage()
            return
        }

        if discardingPairingMessages, pairingMessageTypes.contains(msgType) {
            return
        }

        Log.client.debug("RX \(msgType)")

        let decoder = inboundDecoder
        var decodingCommands = effectivePlayerCommands
        if !initialClientStateSent || !activeRoles.contains(.playerV1) {
            decodingCommands.remove(.setMultichannelGroup)
        }
        let context = RoleDecodeContext(
            activeRoles: activeRoles,
            activities: activities,
            supportedCommands: decodingCommands,
            remoteNamingAllowed: remoteNamingAllowed
        )
        do {
            let data = try context.filtering(data, messageType: msgType)
            try WireValidation.validate(data, messageType: msgType, commands: effectivePlayerCommands)
            switch msgType {
            case "server/activate":
                try await handleServerActivate(decoder.decode(ServerActivateMessage.self, from: data))

            case "noise/handshake":
                try await handleRehandshake(decoder.decode(NoiseHandshakeMessage.self, from: data))

            case "server/hello":
                throw PairingProtocolError.invalidSequence

            case "server/unpair":
                try await handleServerUnpair(decoder.decode(ServerUnpairMessage.self, from: data))

            case "server/pair-init":
                try await handleServerPairInit(decoder.decode(ServerPairInitMessage.self, from: data))

            case "server/pair-auth":
                try await handleServerPairAuth(decoder.decode(ServerPairAuthMessage.self, from: data))

            case "server/pair-confirm":
                try await handleServerPairConfirm(decoder.decode(ServerPairConfirmMessage.self, from: data))

            case "server/pair-finalize":
                try await handleServerPairFinalize(decoder.decode(ServerPairFinalizeMessage.self, from: data))

            case "pair/abort":
                let abort = try JSONDecoder().decode(ServerPairAbortMessage.self, from: data)
                if let id = pairingAttemptID, let peer = pairingAttemptPeer {
                    let reason = PlainText.received(abort.payload.reason)
                    let snapshot = PairingAttemptSnapshot(id: id, peer: peer, phase: .ended(reason), code: nil)
                    controlSink.enqueue(.pairingAttemptEnded(snapshot))
                    controlSink.enqueue(.pairingCodeChanged(snapshot))
                    clearPairingAttempt(emitCodeRemoval: false)
                }

            case "client/pair-pending", "client/pair-init", "client/pair-auth", "client/pair-retry", "client/pair-confirm",
                 "client/pair-finalize", "client/hello", "client/init", "client/time", "client/state", "client/command",
                 "client/goodbye", "client/leave", "server/init", "server/error":
                throw PairingProtocolError.invalidSequence

            case "server/time":
                try await handleServerTime(
                    decoder.decode(ServerTimeMessage.self, from: data),
                    clientReceived: clientReceived
                )

            case "server/state":
                try await handleServerState(decoder.decode(ServerStateMessage.self, from: data))

            case "stream/start":
                try await handleStreamStart(decoder.decode(StreamStartMessage.self, from: data))

            case "stream/clear":
                try await handleStreamClear(decoder.decode(StreamClearMessage.self, from: data))

            case "stream/end":
                try await handleStreamEnd(decoder.decode(StreamEndMessage.self, from: data))

            case "server/command":
                try await handleServerCommand(decoder.decode(ServerCommandMessage.self, from: data))

            case "group/update":
                try await handleGroupUpdate(decoder.decode(GroupUpdateMessage.self, from: data))

            default:
                Log.client.warning("Unknown message type: \(msgType)")
            }
        } catch {
            Log.client.error("Failed to decode '\(msgType)': \(error.localizedDescription)")

            await rejectProtocolMessage()
        }
    }

    func rejectProtocolMessage() async {
        disconnectReason = .incompatibleServer
        await closeTransport()
    }

    /// Route a binary frame to the matching role data stream if its stream gate is open.
    func route(binary data: Data, arrival: Int64 = MonotonicClock.absoluteMicroseconds()) async {
        guard let type = data.first else {
            await rejectProtocolMessage()
            return
        }
        if let recognized = BinaryMessageType(rawValue: type),
           (recognized == .audioChunk && data.count < WireValidation.audioHeaderBytes)
           || (recognized.visualizerType != nil && data.count < WireValidation.visualizerHeaderBytes) {
            await rejectProtocolMessage()
            return
        }
        if let type = data.first,
           type >= BinaryMessageType.artworkChannel0.rawValue,
           type <= BinaryMessageType.artworkChannel3.rawValue {
            do {
                try await handleArtworkBinary(data)
            } catch {
                disconnectReason = .incompatibleServer
                await closeTransport()
            }
            return
        }
        guard let message = BinaryMessage(data: data) else { return }

        switch message.type {
        case .audioChunk:
            // Direct callers use the same application-arrival measurement as the message loop.
            await handleAudioChunk(message, arrival: arrival)

        case .visualizerLoudness, .visualizerBeat, .visualizerFPeak, .visualizerSpectrum, .visualizerPeak:
            await handleVisualizerBinary(message, arrival: arrival)

        case .artworkChannel0, .artworkChannel1, .artworkChannel2, .artworkChannel3:
            preconditionFailure("Artwork messages are routed by the range pre-check")
        }
    }

    // MARK: - Text message handlers

    func handleRehandshake(_ message: NoiseHandshakeMessage) async {
        guard !rehandshakeInProgress else { return }
        rehandshakeInProgress = true
        retireClockBurst()
        var candidateLease: PairingRecordProtectionLease?
        do {
            let candidates = try await candidateProvider()
            guard let message1 = Base64URL.decode(message.payload.data) else { throw NoiseError.malformedMessage }
            var handshake = NoiseHandshake(
                suite: suite,
                role: .responder,
                localStaticKey: identityPrivateKey,
                remoteStaticPublicKey: serverStaticPublicKey,
                prologue: channel.handshakeHash
            )
            let payload = try handshake.readMessage1(message1)
            try JSONWireStructure.validate(payload)
            let inner = try JSONDecoder().decode(NoiseMessage1Payload.self, from: payload)
            guard let candidate = PskCandidate.select(
                from: candidates,
                pskId: inner.pskId,
                pskCategory: inner.pskCategory,
                serverId: currentServerId ?? ""
            ) else { throw HandshakeError.pskLookupMiss }
            let retainsExistingLease = candidate.category == .longTerm
                && (candidate.psk.pskId == matchedPskId
                    || pairingProtectionLease?.pskIds.contains(candidate.psk.pskId) == true)
            if candidate.category == .longTerm, !retainsExistingLease, let pairingStore {
                candidateLease = try await pairingStore.acquireProtection(
                    pskId: candidate.psk.pskId,
                    serverId: candidate.requiredServerId
                )
            }
            let message2: Data
            do {
                message2 = try handshake.writeMessage2(psk: candidate.psk, payload: noiseMessage2Payload)
            } catch {
                throw error
            }
            let newTransport: NoiseTransport
            do {
                newTransport = try handshake.makeTransport()
            } catch {
                throw error
            }
            let reply = NoiseHandshakeMessage(
                payload: NoiseHandshakePayload(data: Base64URL.encode(message2))
            )
            // The gate holds ordinary sends across the old-key reply and the synchronous key swap.
            // Goodbyes bypass it: the outbound slot keeps one queued behind the reply until after the swap.
            try await sendWrapped(reply, bypassRehandshakeGate: true)
            channel.rekey(to: newTransport)
            if !retainsExistingLease, let oldLease = pairingProtectionLease, let pairingStore {
                try? await pairingStore.releaseProtection(oldLease)
                pairingProtectionLease = nil
            }
            pairingProtectionLease = candidateLease
            candidateLease = nil
            let previousCommands = effectivePlayerCommands
            pskCategory = candidate.category
            matchedPskId = candidate.psk.pskId
            if previousCommands != effectivePlayerCommands {
                clientStateDirty = true
            }
            if candidate.category == .longTerm, let pairingStore {
                do {
                    try await pairingStore.markUsed(pskId: candidate.psk.pskId)
                } catch {
                    disconnectReason = .connectionLost(nil)
                    await closeTransport()
                    return
                }
            }
            let advertisement = await livePairingAdvertisement()
            sessionContext = ActivationAdmissibility.SessionContext(
                category: candidate.category,
                unpairedAccessEnabled: advertisement.unpairedAccessEnabled,
                offeredPairMethods: advertisement.offeredPairMethods
            )
            clearPairingAttempt()
            pairingActivateCounter = 0
            awaitingRehandshakeActivation = true
            controlSink.enqueue(.serverConnected(ServerInfo(
                serverId: currentServerId ?? "",
                name: serverName,
                trustLevel: candidate.category == .longTerm ? .user : .none,
                activeRoles: activeRoles,
                activities: activities
            )))
        } catch {
            if let candidateLease, let pairingStore {
                try? await pairingStore.releaseProtection(candidateLease)
            }
            rehandshakeInProgress = false
            disconnectReason = .incompatibleServer
            await closeTransport()
        }
    }

    func livePairingAdvertisement() async -> (
        supportedPairMethods: [String: PairMethodDescriptor],
        unpairedAccessEnabled: Bool,
        offeredPairMethods: Set<String>
    ) {
        guard let runtime = pairingConfigurationRuntime else {
            return (
                clientHelloPayload.supportedPairMethods,
                clientHelloPayload.unpairedAccess.enabled,
                Set(clientHelloPayload.supportedPairMethods.keys)
            )
        }
        let configuration = await runtime.snapshot()
        var methods: [String: PairMethodDescriptor] = [:]
        if configuration.pairingPskEnabled {
            methods[PairMethod.pairingPsk] = PairMethodDescriptor(locations: ["operator"])
        }
        if configuration.dynamicPairingCodeEnabled {
            methods[PairMethod.dynamicPairingCode] = PairMethodDescriptor(
                outChannels: configuration.outChannels,
                formats: configuration.formats
            )
        }
        if configuration.staticPairingCodeIsAdvertised {
            methods[PairMethod.staticPairingCode] = PairMethodDescriptor(locations: ["operator"])
        }
        return (methods, configuration.unpairedAccessEnabled, Set(methods.keys))
    }

    func handleServerHello(_: ServerHelloMessage) async {
        guard awaitingRehandshakeActivation else { return }
        disconnectReason = .incompatibleServer
        await closeTransport()
    }

    /// Apply the activation already consumed by `HandshakeDriver` during handoff.
    /// The live message loop starts after setup, so pairing must be initialized here
    /// rather than waiting for another server/activate frame.
    func applyInitialPairingActivation(_ pairing: PairingDirective) async {
        guard activities.contains(.pairing) else { return }
        if pairingAttemptID == nil {
            admitPairingAttempt(index: pairingActivateCounter)
        } else {
            enqueuePairingSnapshot(phase: .pending)
        }
        pairingAttemptActive = true
        switch pairing.method {
        case PairMethod.pairingPsk:
            await beginPairingAttempt()
        case PairMethod.dynamicPairingCode:
            await beginDynamicPairingAttempt(format: pairing.format)
        case PairMethod.staticPairingCode:
            await beginStaticPairingAttempt(format: pairing.format)
        default:
            clearPairingAttempt(reason: .methodNotSupported)
        }
    }

    private func clearRemovedRoles(_ removedRoles: Set<VersionedRole>) {
        let names = Set(removedRoles.map(\.role))
        if names.contains(VersionedRole.metadataV1.role) {
            currentMetadata = nil
            // Clearing pending state makes a resumed sleeper a no-op even when it swallows cancellation.
            metadataPending = nil
            metadataScheduleTask?.cancel()
            metadataScheduleTask = nil
            controlSink.enqueue(.metadataCleared)
        }
        if names.contains(VersionedRole.colorV1.role) {
            currentColorState = nil
            // Clearing pending state makes a resumed sleeper a no-op even when it swallows cancellation.
            colorPending = nil
            colorScheduleTask?.cancel()
            colorScheduleTask = nil
            controlSink.enqueue(.colorStateCleared)
        }
        if names.contains(VersionedRole.controllerV1.role) {
            currentControllerState = nil
            controlSink.enqueue(.controllerStateCleared)
        }
        if names.contains(VersionedRole.playerV1.role) {
            if playerStreamActive {
                controlSink.enqueue(.streamEnded(roles: [StreamRole.player.rawValue]))
            }
            audioReceipts.clear(fromTimestamp: nil)
            playerStreamActive = false
            announcedPlayerStream = nil
            playerStartState = .none
            playerStartedEventEmitted = false
            resetOutputFormatNegotiationForStreamBoundary()
            // Stream end stops scheduler/output; stream clear also discards the output buffer.
            audioEngine.enqueueStreamEnd(roles: [StreamRole.player.rawValue])
            audioEngine.commands.enqueue(.streamClear(roles: [StreamRole.player.rawValue]))
        }
        if names.contains(VersionedRole.artworkV1.role) {
            if artworkStreamActive {
                controlSink.enqueue(.streamEnded(roles: [StreamRole.artwork.rawValue]))
            }
            invalidateArtworkStream()
            artworkStreamActive = false
            artworkStreamChannels = []
            artworkTransfer = nil
            clearPendingArtwork()
        }
        if names.contains(VersionedRole.visualizerV1.role) {
            // A discarded configuration already ended the facade's stream while the server's stayed open.
            if visualizerStreamConfiguration != nil {
                controlSink.enqueue(.streamEnded(roles: [StreamRole.visualizer.rawValue]))
            }
            visualizerStreamActive = false
            visualizerStreamConfiguration = nil
            resetVisualizerDelivery(resetTimestampFloor: true)
        }
    }

    private func resetPairingForActivation() {
        discardingPairingMessages = false
        // Each activation supersedes attempt state, not connection-scoped authorization.
        if dynamicPairingAttempt != nil || staticPairingAttempt != nil || pendingPairingPsk != nil || pairingAttemptActive {
            if let attemptID = pairingAttemptID {
                // Server activation abandons the attempt without implying an operator abort.
                controlSink.enqueue(.pairingAttemptSuperseded(attemptID))
            }
            clearPairingAttempt(emitCodeRemoval: false)
        }
    }

    private func applyPlaybackActivity(_ nextActivities: Set<Activity>) async {
        if activities.contains(.playback), !nextActivities.contains(.playback) {
            resetVisualizerDelivery(resetTimestampFloor: true)
        }
        activities = nextActivities
        await audioEngine.setPlaybackActivityEnabled(nextActivities.contains(.playback))
    }

    func handleServerActivate(_ message: ServerActivateMessage) async {
        activationGeneration &+= 1
        if message.payload.activities.contains(.pairing) {
            pairingActivateCounter &+= 1
        }
        let pairingActivationIndex = pairingActivateCounter
        let generation = activationGeneration
        let advertisement = await livePairingAdvertisement()
        guard activationIsCurrent(generation) else { return }
        sessionContext = ActivationAdmissibility.SessionContext(
            category: sessionContext.category,
            unpairedAccessEnabled: advertisement.unpairedAccessEnabled,
            offeredPairMethods: advertisement.offeredPairMethods,
            offeredDynamicFormats: Set(advertisement.supportedPairMethods[PairMethod.dynamicPairingCode]?.formats ?? [])
        )
        let nextActivities = Set(message.payload.activities)
        let nextRoles: Set<VersionedRole> = if let announcedRoles = message.payload.activeRoles {
            Set(announcedRoles)
        } else if ActivationAdmissibility.isPlaybackCapable(
            nextActivities,
            category: sessionContext.category,
            unpairedAccessEnabled: sessionContext.unpairedAccessEnabled
        ) {
            activeRoles
        } else {
            []
        }
        switch ActivationAdmissibility.evaluate(
            activities: nextActivities,
            activeRoles: nextRoles,
            pairing: message.payload.pairing,
            supportedRoles: roles,
            session: sessionContext
        ) {
        case .admit:
            guard await coordinateActivation(nextActivities), activationIsCurrent(generation) else { return }
            if admissionCoordinator == nil, activities.contains(.pairing), !nextActivities.contains(.pairing), let activationGate {
                let verdict = await activationGate.request(
                    activities: nextActivities,
                    activeRoles: nextRoles
                )
                guard case .admit = verdict else {
                    if case let .reject(reason) = verdict {
                        let goodbye = ClientGoodbyeMessage(payload: GoodbyePayload(reason: reason))
                        try? await sendWrapped(goodbye, bypassRehandshakeGate: awaitingRehandshakeActivation)
                    }
                    disconnectReason = .explicit(.concurrentAttempt)
                    await closeTransport()
                    return
                }
            }
            resetPairingForActivation()
            if nextActivities.contains(.pairing) {
                admitPairingAttempt(index: pairingActivationIndex)
            }
            await applyPlaybackActivity(nextActivities)
            guard activationIsCurrent(generation) else { return }
            pairingAttemptActive = nextActivities.contains(.pairing)
            let completedRehandshake = awaitingRehandshakeActivation
            if completedRehandshake {
                awaitingRehandshakeActivation = false
            }
            // Re-handshake preserves state for unchanged roles; newly active roles
            // require their full client/state objects under the new keys.
            let removedRoles = activeRoles.subtracting(nextRoles)
            let rolesChanged = nextRoles != activeRoles
            activeRoles = nextRoles
            clearRemovedRoles(removedRoles)
            if rolesChanged {
                playerStateSent = false
                visualizerStateSent = false
                artworkStateSent = false
            }
            if rolesChanged || !completedRehandshake || clientStateDirty {
                try? await publishClientState(bypassRehandshakeGate: completedRehandshake)
            }
            if completedRehandshake {
                rehandshakeInProgress = false
                retireClockBurst()
            }
            guard activationIsCurrent(generation) else { return }
            controlSink.enqueue(.serverActivated(activities: activities, activeRoles: activeRoles))
            await applyActivatedPairing(message)
        case let .close(reason):
            let goodbye = ClientGoodbyeMessage(payload: GoodbyePayload(reason: reason))
            try? await sendWrapped(goodbye, bypassRehandshakeGate: awaitingRehandshakeActivation)
            disconnectReason = .explicit(reason)
            await closeTransport()
        case .abortPairing:
            discardingPairingMessages = true
            clearPairingAttempt(reason: .methodNotSupported)
            try? await sendWrapped(
                PairAbortMessage(payload: PairAbortPayload(pairingIndex: pairingActivationIndex, reason: .methodNotSupported)),
                bypassRehandshakeGate: awaitingRehandshakeActivation
            )
            if awaitingRehandshakeActivation {
                resumeClockAfterRehandshake()
            }
        }
    }

    private func applyActivatedPairing(_ message: ServerActivateMessage) async {
        if activities.contains(.pairing), message.payload.pairing?.method == PairMethod.pairingPsk {
            await beginPairingAttempt()
        } else if activities.contains(.pairing), message.payload.pairing?.method == PairMethod.dynamicPairingCode {
            await beginDynamicPairingAttempt(format: message.payload.pairing?.format)
        } else if activities.contains(.pairing), message.payload.pairing?.method == PairMethod.staticPairingCode {
            await beginStaticPairingAttempt(format: message.payload.pairing?.format)
        } else if pairingAttemptActive || pendingPairingPsk != nil || dynamicPairingAttempt != nil || staticPairingAttempt != nil {
            if dynamicPairingAttempt != nil {
                enqueuePairingCode(nil)
            }
            clearPairingAttempt()
        }
    }

    private func resumeClockAfterRehandshake() {
        awaitingRehandshakeActivation = false
        rehandshakeInProgress = false
        retireClockBurst()
    }

    /// Binds the attempt to the index of the activation that admits it, including when its
    /// identity was preallocated at construction.
    func admitPairingAttempt(index: UInt32) {
        pairingAttemptIndex = index
        guard pairingAttemptID == nil else { return }
        pairingAbortAuthorization = nil
        pairingAttemptID = PairingAttemptID()
        pairingAttemptPeer = PairingPeer(id: currentServerId ?? "", name: serverName)
        enqueuePairingSnapshot(phase: .pending)
    }

    func enqueuePairingSnapshot(phase: PairingAttemptPhase, code: PairingCodeEmission? = nil) {
        guard let id = pairingAttemptID, let peer = pairingAttemptPeer else { return }
        let snapshot = PairingAttemptSnapshot(id: id, peer: peer, phase: phase, code: code)
        switch phase {
        case .ended:
            controlSink.enqueue(.pairingAttemptEnded(snapshot))
        case .succeeded:
            controlSink.enqueue(.paired(snapshot))
        default:
            controlSink.enqueue(.pairingCodeChanged(snapshot))
        }
    }

    func enqueuePairingCode(_ emission: PairingCodeEmission?) {
        enqueuePairingSnapshot(phase: emission == nil ? .authenticating : .codeReady, code: emission)
    }

    func beginPairingAttempt() async {
        guard pairingAttemptID != nil, let pairingIndex = pairingAttemptIndex else { return }
        guard pskCategory == .pairing,
              pendingPairingPsk == nil,
              dynamicPairingAttempt == nil,
              staticPairingAttempt == nil
        else {
            if pskCategory != .pairing, let attemptID = pairingAttemptID {
                discardingPairingMessages = true
                try? await sendPairingWrapped(
                    PairAbortMessage(payload: PairAbortPayload(pairingIndex: pairingIndex, reason: .methodNotSupported)),
                    attemptID: attemptID
                )
            }
            return
        }
        guard let authorizedAttemptID = pairingAttemptID else { return }
        let generated = await selectPairingLongTermPsk()
        guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
        pendingPairingPsk = generated
        pairingAttemptTask?.cancel()
        let attemptID = pairingAttemptID
        pairingAttemptTask = Task { [weak self] in
            try? await Task.sleep(for: self?.pairingAttemptTimeout ?? .seconds(120))
            guard !Task.isCancelled else { return }
            await self?.pairingAttemptTimedOut(attemptID: attemptID)
        }
        do {
            try await sendPairingWrapped(
                ClientPairInitMessage(payload: ClientPairInitPayload(pairingIndex: pairingIndex, commitB: nil)),
                followedBy: ClientPairFinalizeMessage(payload: ClientPairFinalizePayload(longTermPsk: generated.base64URL)),
                attemptID: authorizedAttemptID
            )
        } catch {
            guard pairingAttemptID == authorizedAttemptID else { return }
            clearPairingAttempt()
        }
    }

    /// Generate the PSK committed by `client/pair-finalize`.
    private func selectPairingLongTermPsk() async -> Psk {
        while true {
            let candidate = pairingPskCandidateGenerator()
            guard candidate != .sentinel, pskCategory != .pairing || candidate.pskId != matchedPskId else { continue }
            return candidate
        }
    }

    func beginDynamicPairingAttempt(format: String?) async {
        guard pairingAttemptID != nil, let pairingIndex = pairingAttemptIndex else { return }
        guard pskCategory == .sentinel,
              let rawFormat = format,
              let selectedFormat = PairingCodeFormat(rawValue: rawFormat)
        else {
            guard let attemptID = pairingAttemptID else { return }
            await abortPairingAttempt(reason: .methodNotSupported, attemptID: attemptID)
            return
        }
        guard let authorizedAttemptID = pairingAttemptID, await dynamicPairingCodeIsOffered(format: selectedFormat),
              pairingAttemptID == authorizedAttemptID else { return }
        #if DEBUG
            let nonceB = nonceBOverride ?? Psk.generate().bytes
        #else
            let nonceB = Psk.generate().bytes
        #endif
        var commitInput = Data("sendspin-pair-commit-v1".utf8)
        commitInput.append(nonceB)
        let commitB = Data(SHA256.hash(data: commitInput))
        #if DEBUG
            let pairingHandshakeHash = pairingHandshakeHashOverride ?? channel.handshakeHash
        #else
            let pairingHandshakeHash = channel.handshakeHash
        #endif
        guard pairingAttemptID == authorizedAttemptID else { return }
        dynamicPairingAttempt = DynamicPairingAttempt(
            format: selectedFormat,
            pairingIndex: pairingIndex,
            nonceB: nonceB,
            commitB: commitB,
            nonceA: nil,
            prs: nil,
            round: 0,
            sid: nil,
            pairInitSent: false,
            serverShare: nil,
            cpace: nil,
            secrets: nil,
            clientConfirmationSent: false
        )
        guard pairingStore != nil else {
            Log.client.error("Dynamic pairing requires a durable pairing store")
            clearPairingAttempt()
            disconnectReason = .connectionLost(nil)
            await closeTransport()
            return
        }
        await retryWindowPairingInit()
    }

    func dynamicPairingCodeIsOffered(format: PairingCodeFormat) async -> Bool {
        let advertisement = await livePairingAdvertisement()
        return advertisement.supportedPairMethods[PairMethod.dynamicPairingCode]?.formats?.contains(format.rawValue) == true
    }

    func beginStaticPairingAttempt(format: String?) async {
        guard pairingAttemptID != nil, let pairingIndex = pairingAttemptIndex else { return }
        guard pskCategory == .sentinel, format == nil,
              let runtime = pairingConfigurationRuntime
        else {
            guard let attemptID = pairingAttemptID else { return }
            await abortPairingAttempt(reason: .methodNotSupported, attemptID: attemptID)
            return
        }
        guard let authorizedAttemptID = pairingAttemptID else { return }
        let configuration = await runtime.snapshot()
        guard pairingAttemptID == authorizedAttemptID else { return }
        guard configuration.staticPairingCodeIsAdvertised,
              let code = configuration.staticPairingCode,
              PairingManagementConfiguration.isValidStaticPairingCode(code)
        else {
            guard let attemptID = pairingAttemptID else { return }
            await abortPairingAttempt(reason: .methodNotSupported, attemptID: attemptID)
            return
        }
        #if DEBUG
            let pairingHandshakeHash = pairingHandshakeHashOverride ?? channel.handshakeHash
        #else
            let pairingHandshakeHash = channel.handshakeHash
        #endif
        let sid = CPaceSessionIdentifier.make(handshakeHash: pairingHandshakeHash, counter: pairingIndex, round: 1)
        staticPairingAttempt = StaticPairingAttempt(
            pairingIndex: pairingIndex,
            sid: sid,
            prs: Data(code.utf8),
            serverShare: nil,
            cpace: nil,
            secrets: nil,
            clientConfirmationSent: false
        )
        await retryWindowPairingInit()
    }

    func reconcilePairingWindowAuthorization() async {
        if let reservation = pairingWindowReservation,
           pairingWindowRuntime.initAuthorization.isRevoked(reservation),
           let attemptID = pairingAttemptID {
            await abortPairingAttempt(reason: .userCancelled, attemptID: attemptID)
            return
        }
        if pairingInitRetryClaim != nil {
            pairingInitMissedReconcile = pairingAttemptID
            return
        }
        await retryWindowPairingInit()
    }

    func retryWindowPairingInit() async {
        guard let attemptID = pairingAttemptID, let pairingIndex = pairingAttemptIndex,
              !pairingInitSent, pairingWindowReservation == nil, pairingInitRetryClaim == nil,
              dynamicPairingAttempt != nil || staticPairingAttempt != nil else { return }
        let claim = UUID()
        let dynamic = dynamicPairingAttempt != nil
        pairingInitRetryClaim = claim
        defer {
            if pairingInitRetryClaim == claim {
                pairingInitRetryClaim = nil
                if pairingInitMissedReconcile == attemptID {
                    pairingInitMissedReconcile = nil
                    Task {
                        guard self.pairingAttemptID == attemptID else { return }
                        await self.reconcilePairingWindowAuthorization()
                    }
                }
            }
        }
        func current() -> Bool {
            pairingInitRetryClaim == claim && pairingAttemptID == attemptID && !pairingInitSent
                && pairingWindowReservation == nil && (dynamic ? dynamicPairingAttempt != nil : staticPairingAttempt != nil)
        }
        let advertisement = await livePairingAdvertisement()
        guard current() else { return }
        #if DEBUG
            await pairingInitRetryGate?()
            guard current() else { return }
        #endif
        let requiresHold = dynamic || advertisement.supportedPairMethods[PairMethod.dynamicPairingCode] != nil
        let reservation = await pairingWindowRuntime.reserveInit(connection: admissionID, attempt: attemptID, requiresOutputHold: requiresHold)
        guard current() else {
            if let reservation {
                await pairingWindowRuntime.finishInit(reservation)
            }
            return
        }
        guard let reservation else {
            try? await sendPairingWrapped(
                ClientPairPendingMessage(payload: ClientPairPendingPayload(pairingIndex: pairingIndex)),
                attemptID: attemptID
            )
            return
        }
        pairingWindowReservation = reservation
        pairingInitRetryClaim = nil
        pairingInitMissedReconcile = nil
        if dynamicPairingAttempt != nil {
            await sendDynamicPairInit(attemptID: attemptID)
        } else {
            await sendStaticPairInit(attemptID: attemptID)
        }
    }

    func sendDynamicPairInit(attemptID: PairingAttemptID? = nil) async {
        guard let authorizedAttemptID = attemptID ?? pairingAttemptID,
              pairingAttemptID == authorizedAttemptID,
              var attempt = dynamicPairingAttempt,
              !attempt.pairInitSent
        else { return }
        attempt.serverShare = nil
        attempt.cpace = nil
        attempt.secrets = nil
        attempt.clientConfirmationSent = false
        dynamicPairingAttempt = attempt
        do {
            try await sendPairingWrapped(ClientPairInitMessage(payload: ClientPairInitPayload(
                pairingIndex: attempt.pairingIndex,
                commitB: Base64URL.encode(attempt.commitB)
            )), attemptID: authorizedAttemptID)
            guard pairingAttemptID == authorizedAttemptID, pairingInitSent else { return }
            attempt.pairInitSent = true
            dynamicPairingAttempt = attempt
        } catch PairingInitAuthorizationError.revoked {
            guard pairingAttemptID == authorizedAttemptID else { return }
            let discarded = pairingWindowReservation
            pairingWindowReservation = nil
            if let discarded {
                await pairingWindowRuntime.finishInit(discarded)
            }
            guard pairingAttemptID == authorizedAttemptID else { return }
            await retryWindowPairingInit()
        } catch {
            guard pairingAttemptID == authorizedAttemptID else { return }
            clearPairingAttempt()
        }
    }

    func sendStaticPairInit(attemptID: PairingAttemptID? = nil) async {
        guard attemptID == nil || pairingAttemptID == attemptID,
              var attempt = staticPairingAttempt, attempt.cpace == nil else { return }
        #if DEBUG
            let scalarOverride = pairingScalarBOverride
        #else
            let scalarOverride: Data? = nil
        #endif
        attempt.cpace = try? CPace(
            role: .responder,
            prs: attempt.prs,
            sid: attempt.sid,
            scalarOverride: scalarOverride
        )
        guard attempt.cpace != nil else {
            clearPairingAttempt()
            return
        }
        staticPairingAttempt = attempt
        guard let attemptID = pairingAttemptID else { return }
        do {
            try await sendPairingWrapped(
                ClientPairInitMessage(payload: ClientPairInitPayload(pairingIndex: attempt.pairingIndex, commitB: nil)),
                attemptID: attemptID
            )
        } catch PairingInitAuthorizationError.revoked {
            guard pairingAttemptID == attemptID else { return }
            let discarded = pairingWindowReservation
            pairingWindowReservation = nil
            attempt.cpace = nil
            staticPairingAttempt = attempt
            if let discarded {
                await pairingWindowRuntime.finishInit(discarded)
            }
            guard pairingAttemptID == attemptID else { return }
            await retryWindowPairingInit()
        } catch {
            guard pairingAttemptID == attemptID else { return }
            clearPairingAttempt()
        }
    }

    func cancelPairing(attemptID: PairingAttemptID) async throws {
        guard pairingAttemptID == attemptID, let pairingIndex = pairingAttemptIndex,
              dynamicPairingAttempt != nil || staticPairingAttempt != nil || pendingPairingPsk != nil || pairingAttemptActive else {
            throw SendspinClientError.stalePairingAttempt(attemptID)
        }
        discardingPairingMessages = true
        clearPairingAttempt(reason: .userCancelled)
        guard pairingAttemptID == nil else { return }
        pairingAbortAuthorization = attemptID
        try? await sendPairingWrapped(
            PairAbortMessage(payload: PairAbortPayload(pairingIndex: pairingIndex, reason: .userCancelled)),
            attemptID: attemptID,
            allowClearedAbort: true
        )
    }

    func handleServerPairInit(_ message: ServerPairInitMessage) async throws {
        if discardingPairingMessages {
            return
        }
        guard var attempt = dynamicPairingAttempt, attempt.pairInitSent,
              attempt.cpace == nil, attempt.serverShare == nil
        else { throw PairingProtocolError.invalidSequence }
        guard let authorizedAttemptID = pairingAttemptID else { return }
        if attempt.prs == nil {
            guard let encodedNonceA = message.payload.nonceA,
                  let nonceA = Base64URL.decode(encodedNonceA, count: 32)
            else { throw PairingProtocolError.invalidSequence }
            attempt.nonceA = nonceA
            var input = Data("sendspin-pairing-code-derive-v1".utf8)
            #if DEBUG
                input.append(pairingHandshakeHashOverride ?? channel.handshakeHash)
            #else
                input.append(channel.handshakeHash)
            #endif
            input.append(nonceA); input.append(attempt.nonceB)
            let digest = Data(SHA256.hash(data: input))
            let prs: Data
            let emission: PairingCodeEmission
            switch attempt.format {
            case .digits:
                var value: UInt64 = 0
                for byte in digest {
                    value = (value * 256 + UInt64(byte)) % 1_000_000
                }
                prs = Data(String(format: "%06llu", value).utf8)
                emission = PairingCodeEmission(
                    format: .digits,
                    payload: String(data: prs, encoding: .utf8)!,
                    languages: serverLanguages
                )
            case .qrCode:
                prs = digest.prefix(24)
                emission = PairingCodeEmission(format: .qrCode, payload: PairingToken.dynamicCodeToken(Data(prs)), languages: serverLanguages)
            }
            attempt.prs = prs
            attempt.emission = emission
        } else {
            guard message.payload.nonceA == nil else {
                throw PairingProtocolError.invalidSequence
            }
            attempt.clientConfirmationSent = false
            attempt.serverShare = nil
            attempt.secrets = nil
            attempt.sid = nil
            attempt.cpace = nil
        }
        guard let prs = attempt.prs, var emission = attempt.emission else { throw PairingProtocolError.invalidSequence }
        guard let reservation = pairingWindowReservation,
              let receipt = await pairingWindowRuntime.beginDynamicRound(reservation),
              pairingAttemptID == authorizedAttemptID else { return }
        emission.receipt = receipt
        // Round indices are attempt-local; the authorizing device window owns the round count.
        attempt.round += 1
        enqueuePairingCode(emission)
        #if DEBUG
            let pairingHandshakeHash = pairingHandshakeHashOverride ?? channel.handshakeHash
        #else
            let pairingHandshakeHash = channel.handshakeHash
        #endif
        let sid = CPaceSessionIdentifier.make(
            handshakeHash: pairingHandshakeHash,
            counter: attempt.pairingIndex,
            round: attempt.round
        )
        attempt.sid = sid
        #if DEBUG
            let scalarOverride = pairingScalarBOverride
        #else
            let scalarOverride: Data? = nil
        #endif
        attempt.cpace = try CPace(
            role: .responder,
            prs: prs,
            sid: sid,
            scalarOverride: scalarOverride
        )
        dynamicPairingAttempt = attempt
    }

    func handleServerPairAuth(_ message: ServerPairAuthMessage) async throws {
        if discardingPairingMessages {
            return
        }
        if var attempt = dynamicPairingAttempt, attempt.serverShare == nil,
           let cpace = attempt.cpace,
           let share = Base64URL.decode(message.payload.pakeMsg1, count: 32) {
            attempt.serverShare = share
            attempt.secrets = try cpace.derive(remoteShare: share)
            dynamicPairingAttempt = attempt
            guard let attemptID = pairingAttemptID else { return }
            try await sendPairingWrapped(
                ClientPairAuthMessage(payload: ClientPairAuthPayload(pakeMsg2: Base64URL.encode(cpace.publicShare))),
                attemptID: attemptID
            )
            return
        }
        guard var attempt = staticPairingAttempt, attempt.serverShare == nil,
              let cpace = attempt.cpace,
              let share = Base64URL.decode(message.payload.pakeMsg1, count: 32)
        else { throw PairingProtocolError.invalidSequence }
        guard let attemptID = pairingAttemptID else { return }
        attempt.serverShare = share
        staticPairingAttempt = attempt
        if let reservation = pairingWindowReservation {
            await pairingWindowRuntime.receivedStaticAuth(reservation)
            guard pairingAttemptID == attemptID else { return }
        }
        attempt.secrets = try cpace.derive(remoteShare: share)
        staticPairingAttempt = attempt
        try await sendPairingWrapped(
            ClientPairAuthMessage(payload: ClientPairAuthPayload(pakeMsg2: Base64URL.encode(cpace.publicShare))),
            attemptID: attemptID
        )
    }

    func handleServerPairConfirm(_ message: ServerPairConfirmMessage) async throws {
        if discardingPairingMessages {
            return
        }
        if dynamicPairingAttempt != nil {
            try await handleDynamicServerPairConfirm(message)
        } else {
            try await handleStaticServerPairConfirm(message)
        }
    }

    private func handleStaticServerPairConfirm(_ message: ServerPairConfirmMessage) async throws {
        guard var attempt = staticPairingAttempt,
              !attempt.clientConfirmationSent,
              let cpace = attempt.cpace,
              let secrets = attempt.secrets,
              let serverShare = attempt.serverShare,
              let tag = Base64URL.decode(message.payload.serverKc, count: 64)
        else { throw PairingProtocolError.invalidSequence }
        guard CPaceX25519.constantTimeEqual(
            tag,
            CPaceX25519.mcfTag(isk: secrets.isk, sid: attempt.sid, share: serverShare, associatedData: CPaceX25519.defaultInitiatorAD)
        ) else {
            guard let attemptID = pairingAttemptID else { return }
            if let reservation = pairingWindowReservation {
                pairingWindowReservation = nil
                await pairingWindowRuntime.finishInit(reservation)
                guard pairingAttemptID == attemptID else { return }
            }
            await abortPairingAttempt(reason: .pairingCodeMismatch, attemptID: attemptID)
            return
        }
        guard let authorizedAttemptID = pairingAttemptID else { return }
        let generated = await selectPairingLongTermPsk()
        guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
        pendingPairingPsk = generated
        attempt.clientConfirmationSent = true
        staticPairingAttempt = attempt
        let clientTag = CPaceX25519.mcfTag(
            isk: secrets.isk,
            sid: attempt.sid,
            share: cpace.publicShare,
            associatedData: CPaceX25519.defaultResponderAD
        )
        try await sendPairingWrapped(ClientPairConfirmMessage(
            payload: ClientPairConfirmPayload(
                clientKc: Base64URL.encode(clientTag),
                wrappedNonceB: nil
            )
        ), attemptID: authorizedAttemptID)
        let wrappedPsk = try PairingWrap.wrap(
            plaintext: generated.bytes,
            label: Data("sendspin-pair-psk-wrap-v1".utf8),
            sid: attempt.sid,
            isk: secrets.isk,
            suite: suite
        )
        try await sendPairingWrapped(ClientPairFinalizeMessage(
            payload: ClientPairFinalizePayload(wrappedPsk: Base64URL.encode(wrappedPsk))
        ), attemptID: authorizedAttemptID)
    }

    private func handleDynamicServerPairConfirm(_ message: ServerPairConfirmMessage) async throws {
        guard let authorizedAttemptID = pairingAttemptID else { return }
        guard var attempt = dynamicPairingAttempt,
              !attempt.clientConfirmationSent,
              let sid = attempt.sid,
              let cpace = attempt.cpace,
              let secrets = attempt.secrets,
              let serverShare = attempt.serverShare,
              let tag = Base64URL.decode(message.payload.serverKc, count: 64)
        else { throw PairingProtocolError.invalidSequence }
        let expected = CPaceX25519.mcfTag(isk: secrets.isk, sid: sid, share: serverShare, associatedData: CPaceX25519.defaultInitiatorAD)
        guard CPaceX25519.constantTimeEqual(tag, expected) else {
            guard let reservation = pairingWindowReservation else { return }
            let canRetry = await pairingWindowRuntime.failDynamicRound(reservation)
            guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
            if canRetry {
                attempt.serverShare = nil
                attempt.cpace = nil
                attempt.secrets = nil
                attempt.sid = nil
                dynamicPairingAttempt = attempt
                guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
                try? await sendPairingWrapped(
                    ClientPairRetryMessage(payload: ClientPairRetryPayload()),
                    attemptID: authorizedAttemptID
                )
                guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
                // The server starts the next round; binding values and the timeout stay in place.
            } else {
                guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
                await abortPairingAttempt(reason: .pairingCodeMismatch, attemptID: authorizedAttemptID)
            }
            return
        }
        guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
        let clientTag = CPaceX25519.mcfTag(
            isk: secrets.isk,
            sid: sid,
            share: cpace.publicShare,
            associatedData: CPaceX25519.defaultResponderAD
        )
        let wrappedNonce = try PairingWrap.wrap(
            plaintext: attempt.nonceB,
            label: Data("sendspin-pair-nonce-wrap-v1".utf8),
            sid: sid,
            isk: secrets.isk,
            suite: suite
        )
        let generated = await selectPairingLongTermPsk()
        guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
        pendingPairingPsk = generated
        attempt.clientConfirmationSent = true
        dynamicPairingAttempt = attempt
        try await sendPairingWrapped(ClientPairConfirmMessage(
            payload: ClientPairConfirmPayload(
                clientKc: Base64URL.encode(clientTag),
                wrappedNonceB: Base64URL.encode(wrappedNonce)
            )
        ), attemptID: authorizedAttemptID)
        let wrappedPsk = try PairingWrap.wrap(
            plaintext: generated.bytes,
            label: Data("sendspin-pair-psk-wrap-v1".utf8),
            sid: sid,
            isk: secrets.isk,
            suite: suite
        )
        try await sendPairingWrapped(ClientPairFinalizeMessage(
            payload: ClientPairFinalizePayload(wrappedPsk: Base64URL.encode(wrappedPsk))
        ), attemptID: authorizedAttemptID)
    }

    func pairingAttemptTimedOut(attemptID: PairingAttemptID?) async {
        guard let attemptID, pairingAttemptID == attemptID else { return }
        // A stale wake (its handle was cancelled and replaced by a newer attempt
        // or teardown) must not detach the newer handle or abort the fresh attempt.
        guard !Task.isCancelled, pendingPairingPsk != nil || dynamicPairingAttempt != nil || staticPairingAttempt != nil else { return }
        // Detach this task's handle before clear: clearPairingAttempt cancels the
        // owned task, which would self-cancel the abort send below.
        pairingAttemptTask = nil
        await abortPairingAttempt(reason: .attemptTimeout, attemptID: attemptID)
    }

    private func failPairingStorage(for attemptID: PairingAttemptID) async {
        guard pairingAttemptID == attemptID else { return }
        clearPairingAttempt()
        disconnectReason = .connectionLost(nil)
        await closeTransport()
    }

    private func abortPairingAttempt(reason: PairAbortReason, attemptID: PairingAttemptID) async {
        guard pairingAttemptID == attemptID, let pairingIndex = pairingAttemptIndex else { return }
        pairingAbortAuthorization = attemptID
        discardingPairingMessages = true
        clearPairingAttempt(reason: reason)
        try? await sendPairingWrapped(
            PairAbortMessage(payload: PairAbortPayload(pairingIndex: pairingIndex, reason: reason)),
            attemptID: attemptID,
            allowClearedAbort: true
        )
    }

    func clearPairingAttempt(reason: PairAbortReason? = nil, emitCodeRemoval: Bool = true) {
        pairingInitRetryClaim = nil
        pairingInitMissedReconcile = nil
        if let reservation = pairingWindowReservation {
            pairingWindowRuntime.initAuthorization.invalidateDelivery(reservation)
            let runtime = pairingWindowRuntime
            Task { await runtime.finishInit(reservation) }
        }
        pairingWindowReservation = nil
        pairingInitSent = false
        admissionCoordinator?.endPairingAttempt(id: admissionID)
        if let reason, let id = pairingAttemptID, let peer = pairingAttemptPeer {
            let snapshot = PairingAttemptSnapshot(id: id, peer: peer, phase: .ended(reason.rawValue), code: nil)
            controlSink.enqueue(.pairingAttemptEnded(snapshot))
            controlSink.enqueue(.pairingCodeChanged(snapshot))
        }
        if emitCodeRemoval, reason == nil, pairingAttemptID != nil {
            enqueuePairingCode(nil)
        }
        pairingAttemptActive = false
        pendingPairingPsk = nil
        dynamicPairingAttempt = nil
        staticPairingAttempt = nil
        pairingAttemptTask?.cancel()
        pairingAttemptTask = nil
        pairingAttemptID = nil
        pairingAttemptIndex = nil
        pairingAttemptPeer = nil
    }

    func handleServerPairFinalize(_: ServerPairFinalizeMessage) async throws {
        if discardingPairingMessages {
            return
        }
        guard let generated = pendingPairingPsk, let pairingStore else { throw PairingProtocolError.invalidSequence }
        guard let authorizedAttemptID = pairingAttemptID else { return }
        let successSnapshot: PairingAttemptSnapshot? = if let id = pairingAttemptID, let peer = pairingAttemptPeer {
            PairingAttemptSnapshot(id: id, peer: peer, phase: .succeeded, code: nil)
        } else {
            nil
        }
        let records: [PairingRecord]
        do {
            records = try await pairingStore.listRecords()
        } catch {
            await failPairingStorage(for: authorizedAttemptID)
            return
        }
        guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
        if records.contains(where: { $0.pskId == generated.pskId }) {
            do {
                try await pairingStore.markUsed(pskId: generated.pskId)
            } catch {
                await failPairingStorage(for: authorizedAttemptID)
                return
            }
            guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
            if let reservation = pairingWindowReservation {
                pairingWindowReservation = nil
                await pairingWindowRuntime.finishInit(reservation, success: true)
                guard pairingAttemptID == authorizedAttemptID else { return }
            }
            clearPairingAttempt()
            if let successSnapshot {
                controlSink.enqueue(.paired(successSnapshot))
            }
            return
        }
        do {
            let lease = try await pairingStore.insertOrReplaceAndProtect(
                PairingRecord(psk: generated, serverId: currentServerId)
            )
            guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else {
                try? await pairingStore.releaseProtection(lease)
                return
            }
            if let incumbentLease = pairingProtectionLease {
                try? await pairingStore.releaseProtection(incumbentLease)
            }
            pairingProtectionLease = lease
            if let reservation = pairingWindowReservation {
                pairingWindowReservation = nil
                await pairingWindowRuntime.finishInit(reservation, success: true)
                guard pairingAttemptID == authorizedAttemptID else { return }
            }
            clearPairingAttempt()
            if let successSnapshot {
                controlSink.enqueue(.paired(successSnapshot))
            }
        } catch {
            guard pairingAttemptID == authorizedAttemptID, pairingAttemptActive else { return }
            Log.client.error("Pairing record persistence failed: \(error.localizedDescription)")
            clearPairingAttempt()
            disconnectReason = .connectionLost(nil)
            await closeTransport()
        }
    }

    func handleServerUnpair(_: ServerUnpairMessage) async {
        guard case .longTerm = pskCategory else { return }
        if let pairingStore {
            do {
                let records = try await pairingStore.listRecords()
                if let record = records.first(where: { $0.psk.pskId == matchedPskId }), record.serverId != nil {
                    try await pairingStore.remove(pskId: matchedPskId)
                }
            } catch {
                Log.client.error("Pairing record removal failed: \(error.localizedDescription)")
            }
        }
        try? await sendWrapped(ClientGoodbyeMessage(payload: GoodbyePayload(reason: .unpaired)))
        disconnectReason = .explicit(.unpaired)
        await closeTransport()
    }

    func handleServerTime(
        _ message: ServerTimeMessage,
        clientReceived: Int64
    ) async {
        guard !rehandshakeInProgress, clockBurst.receive(message, clientReceived: clientReceived) else { return }
        clockSyncWake.continuation.yield(())
    }

    func applyClockSample(_ message: ServerTimeMessage, clientReceived: Int64) async {
        await clock.processServerTime(
            clientTransmitted: message.payload.clientTransmitted,
            serverReceived: message.payload.serverReceived,
            serverTransmitted: message.payload.serverTransmitted,
            clientReceived: clientReceived
        )
        if !isClockSynced, await clock.hasSynced {
            isClockSynced = true
            controlSink.enqueue(.clockSyncEstablished)
        }
        // Initial role state needs one accepted measurement, independently of
        // the two-sample synchronization event and operational availability.
        if clientStateDirty {
            try? await publishClientState()
        }

        // Push updated snapshot for sync correction (per-frame cross-boundary).
        if let snapshot = await clock.snapshot() {
            await audioEngine.updateClockSnapshot(snapshot)
        }
    }

    func handleServerState(_ message: ServerStateMessage) async {
        if let metadata = message.payload.metadata {
            let progress = metadata.progress.map { progress in
                PlaybackProgress(
                    trackProgressMs: progress.trackProgress,
                    trackDurationMs: progress.trackDuration,
                    playbackSpeedX1000: progress.playbackSpeed,
                    timestamp: metadata.timestamp
                )
            }

            // A present role object is a complete snapshot; omitted fields clear
            // their prior values. Only omission of the role object preserves state.
            let trackMetadata = TrackMetadata(
                title: metadata.title.map(PlainText.received),
                artist: metadata.artist.map(PlainText.received),
                album: metadata.album.map(PlainText.received),
                albumArtist: metadata.albumArtist.map(PlainText.received),
                track: metadata.track,
                year: metadata.year,
                progress: progress
            )
            let timestamp = metadata.timestamp
            let localTime = await clock.serverTimeToLocal(timestamp)
            if currentMetadata != nil, localTime > scheduleNow() {
                metadataPending = ScheduledMetadata(metadata: trackMetadata, localDisplayTime: localTime)
                metadataScheduleTask?.cancel()
                let sleep = scheduleSleep
                let now = scheduleNow
                metadataScheduleTask = Task { [weak self] in
                    try? await sleep(.microseconds(max(0, localTime - now())))
                    await self?.applyPendingMetadata()
                }
            } else {
                metadataPending = nil
                metadataScheduleTask?.cancel()
                metadataScheduleTask = nil
                currentMetadata = trackMetadata
                controlSink.enqueue(.metadataReceived(trackMetadata))
            }
        }

        if let controller = message.payload.controller {
            let controllerState = ControllerState(
                supportedCommands: Set(controller.supportedCommands),
                volume: controller.volume,
                muted: controller.muted,
                repeatMode: controller.repeat,
                shuffle: controller.shuffle,
                seekMaxMs: controller.seekMaxMs
            )
            currentControllerState = controllerState
            controlSink.enqueue(.controllerStateUpdated(controllerState))
        }

        await handleColorState(message.payload.color)
    }

    private func handleColorState(_ value: ServerColorState?) async {
        if let color = value {
            let localDisplayTime = await clock.serverTimeToLocal(color.timestamp)
            let colorState = ColorState(
                serverTimestamp: color.timestamp,
                localDisplayTime: localDisplayTime,
                backgroundDark: color.backgroundDark,
                backgroundLight: color.backgroundLight,
                primary: color.primary,
                accent: color.accent,
                onDark: color.onDark,
                onLight: color.onLight
            )
            if currentColorState != nil, localDisplayTime > scheduleNow() {
                colorPending = ScheduledColor(color: colorState, localDisplayTime: localDisplayTime)
                colorScheduleTask?.cancel()
                let sleep = scheduleSleep
                let now = scheduleNow
                colorScheduleTask = Task { [weak self] in
                    try? await sleep(.microseconds(max(0, localDisplayTime - now())))
                    await self?.applyPendingColor()
                }
            } else {
                colorPending = nil
                colorScheduleTask?.cancel()
                colorScheduleTask = nil
                currentColorState = colorState
                controlSink.enqueue(.colorStateUpdated(colorState))
            }
        }
    }

    private func applyPendingColor() {
        guard let pending = colorPending, pending.localDisplayTime <= scheduleNow() else { return }
        colorPending = nil
        colorScheduleTask = nil
        currentColorState = pending.color
        controlSink.enqueue(.colorStateUpdated(pending.color))
    }

    /// The announced format and, for FLAC, its normalized stream header. Throws unless the
    /// format is one this session advertised and a FLAC header describes that format.
    private func validatedPlayerStream(_ playerInfo: StreamStartPlayer) throws -> (format: AudioFormatSpec, flacHeader: Data?) {
        guard let codec = AudioCodec(rawValue: playerInfo.codec),
              let format = try? AudioFormatSpec(
                  codec: codec,
                  channels: playerInfo.channels,
                  sampleRate: playerInfo.sampleRate,
                  bitDepth: playerInfo.bitDepth
              ),
              effectivePlayerFormats?.contains(format) == true else {
            throw StreamStartProtocolError.formatNotAdvertised
        }
        guard codec == .flac else { return (format, nil) }
        guard let encodedHeader = playerInfo.codecHeader,
              let decodedHeader = Data(base64Encoded: encodedHeader),
              let flacHeader = FLACStreamHeader.normalized(decodedHeader, matching: format) else {
            throw StreamStartProtocolError.invalidFLACHeader
        }
        return (format, flacHeader)
    }

    /// Throws when the artwork object exceeds the role's channel count or carries a `width` or `height` below 1.
    private func validateArtworkStream(_ artwork: StreamStartArtwork) throws {
        guard artwork.channels.count <= WireValidation.maximumArtworkChannels else {
            throw StreamStartProtocolError.tooManyArtworkChannels
        }
        for channel in artwork.channels {
            guard channel.width.map({ $0 >= 1 }) ?? true, channel.height.map({ $0 >= 1 }) ?? true else {
                throw StreamStartProtocolError.artworkDimensionNotPositive
            }
        }
    }

    /// Throws when the visualizer object carries a `rate_max` below 1 or lacks a field its `types` make required.
    private func validateVisualizerStream(_ visualizer: StreamStartVisualizer) throws {
        guard visualizer.rateMax >= 1 else {
            throw StreamStartProtocolError.visualizerRateNotPositive
        }
        if visualizer.types.contains(.spectrum), visualizer.spectrum == nil {
            throw StreamStartProtocolError.missingVisualizerSpectrum
        }
        if visualizer.types.contains(.beat), visualizer.tracksDownbeats == nil {
            throw StreamStartProtocolError.missingVisualizerDownbeatTracking
        }
    }

    /// Applies an artwork `stream/start`: a channel whose configuration changed loses its pending
    /// image, and one that stops being streamed also has its current image cleared.
    private func applyArtworkStream(_ artworkInfo: StreamStartArtwork) {
        let previous = artworkStreamChannels
        artworkStreamChannels = artworkInfo.channels
        artworkStreamActive = true
        for channel in 0 ..< max(previous.count, artworkInfo.channels.count) {
            let oldConfig = streamedArtworkConfiguration(previous, channel: channel)
            let newConfig = streamedArtworkConfiguration(artworkInfo.channels, channel: channel)
            guard oldConfig != newConfig else { continue }
            // Only the undelivered image is discarded; an image already delivered stays current
            // until a later delivery for the channel replaces or clears it.
            discardUndeliveredArtwork(channel: channel)
            clearPendingArtwork(channel: channel)
            if artworkTransfer?.channel == channel {
                artworkTransfer = nil
            }
            if newConfig == nil {
                deliverArtwork(ArtworkData(channel: channel, data: Data(), localDisplayTime: scheduleNow()))
            }
        }
        controlSink.enqueue(.artworkStreamStarted(artworkInfo.channels))
    }

    /// The channel's configuration when it is streamed; `nil` when it is omitted or its source is `none`.
    private func streamedArtworkConfiguration(_ channels: [StreamArtworkChannelConfig], channel: Int) -> StreamArtworkChannelConfig? {
        guard channels.indices.contains(channel), channels[channel].source != .none else { return nil }
        return channels[channel]
    }

    // swiftlint:disable:next function_body_length
    func handleStreamStart(_ message: StreamStartMessage) async throws {
        // An invalid role object is a protocol error for the whole message, so every
        // included object is checked before any role applies its part.
        let announcedPlayer = try message.payload.player.map(validatedPlayerStream)
        if let artworkInfo = message.payload.artwork {
            try validateArtworkStream(artworkInfo)
        }
        if let visualizerInfo = message.payload.visualizer {
            try validateVisualizerStream(visualizerInfo)
        }

        if let artworkInfo = message.payload.artwork {
            applyArtworkStream(artworkInfo)
        }

        // Handle visualizer stream. The server's configuration is authoritative for
        // decoding each subsequent binary type until stream/end.
        if let visualizerInfo = message.payload.visualizer {
            // A conditional field sent without its type describes nothing streamed and is treated as absent.
            let tracksDownbeats = visualizerInfo.types.contains(.beat) ? visualizerInfo.tracksDownbeats : nil
            let spectrum = visualizerInfo.types.contains(.spectrum) ? visualizerInfo.spectrum : nil
            // The request can change while a `stream/start` derived from the previous one is in
            // flight, so a configuration outside the current request is discarded without closing.
            let matchesRequest = (spectrum.map { $0.nDispBins > 0 && $0.fMin >= 0 && $0.fMax > $0.fMin } ?? true)
                && (visualizerState.map { requested in
                    visualizerInfo.types.allSatisfy { requested.types.contains($0) }
                        && visualizerInfo.rateMax <= requested.rateMax
                        && (spectrum == nil || spectrum == requested.spectrum)
                } ?? false)
            if !matchesRequest {
                Log.client.warning("Discarding visualizer stream configuration outside the current request")
                // The server's stream stays open, so frames buffered under the previous configuration
                // are kept. Later frames have no usable configuration and are discarded on arrival.
                if visualizerStreamConfiguration != nil {
                    controlSink.enqueue(.streamEnded(roles: [StreamRole.visualizer.rawValue]))
                }
                visualizerStreamConfiguration = nil
            } else {
                let startsNewStream = !visualizerStreamActive
                if startsNewStream {
                    resetVisualizerDelivery(resetTimestampFloor: true)
                }
                visualizerStreamConfiguration = VisualizerStreamConfiguration(
                    types: visualizerInfo.types,
                    rateMax: visualizerInfo.rateMax,
                    tracksDownbeats: tracksDownbeats,
                    spectrum: spectrum
                )
                visualizerStreamActive = true
                if let visualizerStreamConfiguration {
                    controlSink.enqueue(.visualizerStreamStarted(visualizerStreamConfiguration))
                }
            }
        }

        // Handle player stream
        guard let playerInfo = message.payload.player, let announcedPlayer else {
            Log.client.info("stream/start: no player payload")
            return
        }

        playerStreamActive = true

        Log.client.info("stream/start: \(playerInfo.codec) \(playerInfo.sampleRate)Hz \(playerInfo.channels)ch \(playerInfo.bitDepth)bit")

        let format = announcedPlayer.format

        var transitionPolicy: AudioFormatTransitionPolicy?
        if outputSampleRatePolicy == .requireCurrentOutput {
            switch await handleOutputFormatStreamStart(format) {
            case .rejected:
                return
            case let .accepted(policy):
                transitionPolicy = policy
            }
        }

        // Only FLAC defines a header; a `codec_header` on another codec is ignored unread.
        let codecHeader = announcedPlayer.flacHeader

        // Classification uses the wire-announced format and header before any await.
        // An identical active-stream announcement preserves the existing audio timeline.
        let previous = announcedPlayerStream
        if previous == nil {
            playerStartedEventEmitted = false
        }
        let isFormatChange = previous.map { $0.format != format || $0.codecHeader != codecHeader } ?? false
        announcedPlayerStream = (format: format, codecHeader: codecHeader)
        if outputSampleRatePolicy != .requireCurrentOutput, previous == nil || isFormatChange || pendingOutputFormatRequest != nil,
           case let .accepted(policy) = await handleOutputFormatStreamStart(format) {
            transitionPolicy = policy
        }

        let failed = if case .failed = playerStartState {
            true
        } else {
            false
        }
        if previous != nil, !isFormatChange, !failed {
            if routeInvalidationPending || transitionPolicy == .routeInvalidated {
                if format.sampleRate == outputSnapshot?.sampleRate {
                    audioEngine.clearRouteInvalidation()
                    routeInvalidationPending = false
                    transitionPolicy = .ordered
                } else if pendingOutputFormatRequest != nil {
                    routeInvalidationPending = true
                    return
                } else {
                    transitionPolicy = .routeInvalidated
                    routeInvalidationPending = false
                }
            }
            if transitionPolicy != .routeInvalidated {
                if case .started = playerStartState, clientOperationalState == .error {
                    clientOperationalState = .synchronized
                    controlSink.enqueue(.operationalState(.synchronized))
                    try? await publishClientState()
                }
                return
            }
        }
        if routeInvalidationPending {
            transitionPolicy = .routeInvalidated
            routeInvalidationPending = false
        }
        // Sibling report and message tasks require identity before enqueue to protect newer starts.
        playerStartGeneration &+= 1
        let generation = playerStartGeneration
        playerStartState = .pending(generation)
        controlSink.enqueue(.streamAccepted(format))
        if previous == nil || failed {
            if clientOperationalState == .error {
                clientOperationalState = .synchronized
                controlSink.enqueue(.operationalState(.synchronized))
                try? await publishClientState()
            }
            audioEngine.enqueueStreamStart(format: format, codecHeader: codecHeader, startGeneration: generation)
        } else if transitionPolicy == .routeInvalidated {
            audioEngine.enqueueRouteInvalidatedFormatChange(format: format, codecHeader: codecHeader, startGeneration: generation)
        } else {
            audioEngine.commands.enqueue(.withStartGeneration(generation, .formatChange(format, codecHeader: codecHeader)))
        }
    }

    func handleStreamClear(_ message: StreamClearMessage) async {
        let roles = message.payload.roles

        if roles == nil || roles?.contains("player") == true {
            audioReceipts.clear(fromTimestamp: message.payload.fromTimestamp)
            audioEngine.commands.enqueue(.streamClear(roles: roles, fromTimestamp: message.payload.fromTimestamp))
        }
        if roles == nil || roles?.contains("visualizer") == true {
            visualizerReceipts.clear(fromTimestamp: message.payload.fromTimestamp)
            if let cutoff = message.payload.fromTimestamp {
                visualizerTimestampFloor = cutoff
                dataDelivery?.discardInvalidVisualizer()
                visualizerDelivery?.discardInvalid()
            } else {
                resetVisualizerDelivery(resetTimestampFloor: true)
            }
        }
        // stream/clear invalidates queued visualizer frames without ending the negotiated stream.

        controlSink.enqueue(.streamCleared(roles: roles, fromTimestamp: message.payload.fromTimestamp))
    }

    func handleStreamEnd(_ message: StreamEndMessage) async {
        let endedRoles = message.payload.roles

        if endedRoles == nil || endedRoles?.contains("player") == true {
            audioReceipts.clear(fromTimestamp: nil)
            playerStreamActive = false
            audioEngine.enqueueStreamEnd(roles: endedRoles)
            announcedPlayerStream = nil
            playerStartState = .none
            playerStartedEventEmitted = false
            resetOutputFormatNegotiationForStreamBoundary()
        }

        if endedRoles == nil || endedRoles?.contains("artwork") == true {
            invalidateArtworkStream()
            artworkStreamActive = false
            artworkStreamChannels = []
            artworkTransfer = nil
            clearPendingArtwork()
        }

        if endedRoles == nil || endedRoles?.contains("visualizer") == true {
            visualizerStreamActive = false
            visualizerStreamConfiguration = nil
            resetVisualizerDelivery(resetTimestampFloor: true)
        }

        // Per spec, entering external_source causes the server to end active streams.
        // That cleanup must not be interpreted as leaving external_source; only the
        // explicit exitExternalSource() path restores synchronized participation.
        if clientOperationalState != .externalSource {
            clientOperationalState = .synchronized
        }

        controlSink.enqueue(.streamEnded(roles: endedRoles))
    }

    func handleServerCommand(_ message: ServerCommandMessage) async {
        if let client = message.payload.client, client.command == "set_name", remoteNamingAllowed {
            await beforeOutputDelayApplication?()
            applyRemoteSettings {
                guard self.remoteNamingAllowed else { return }
                self.settingsRuntime.update(name: PlainText.received(client.name), requireRemoteNaming: true)
            }
        }
        guard let playerCmd = message.payload.player else { return }

        // Apply commands only when advertised and when their argument shape is exact.
        guard effectivePlayerCommands.contains(playerCmd.command) else {
            Log.client.debug("Ignoring server/command: not in advertised supported_commands")
            return
        }

        switch playerCmd.command {
        case .volume:
            guard let volume = playerCmd.volume, (0 ... 100).contains(volume),
                  playerCmd.mute == nil, playerCmd.outputDelayMs == nil else {
                Log.client.debug("Ignoring malformed server/command volume")
                return
            }
            currentVolume = volume
            await audioEngine.setGain(Float(volume) / 100.0)
            controlSink.enqueue(.playerVolumeChanged(volume))
            try? await publishClientState()

        case .mute:
            guard let mute = playerCmd.mute,
                  playerCmd.volume == nil, playerCmd.outputDelayMs == nil else {
                Log.client.debug("Ignoring malformed server/command mute")
                return
            }
            currentMuted = mute
            await audioEngine.setMuted(mute)
            controlSink.enqueue(.playerMutedChanged(mute))
            try? await publishClientState()

        case .setMultichannelGroup:
            guard initialClientStateSent, activeRoles.contains(.playerV1) else { return }
            await beforeOutputDelayApplication?()
            applyRemoteSettings {
                guard self.initialClientStateSent, self.activeRoles.contains(.playerV1),
                      self.effectivePlayerCommands.contains(.setMultichannelGroup) else { return }
                self.settingsRuntime.update(group: .some(playerCmd.multichannelGroup), requireRemoteGroup: true)
            }

        case .setOutputDelay:
            guard let delayMs = playerCmd.outputDelayMs,
                  (0 ... maxOutputDelayMs).contains(delayMs),
                  playerCmd.volume == nil, playerCmd.mute == nil else {
                Log.client.debug("Ignoring malformed server/command set_output_delay")
                return
            }
            await beforeOutputDelayApplication?()
            let apply = {
                self.currentOutputDelayMs = delayMs
                self.audioEngine.commands.enqueue(.setOutputDelay(delayMs))
                self.controlSink.enqueue(.outputDelayChanged(milliseconds: delayMs))
            }
            if let pairingTrust {
                guard pairingTrust.applyIfAllowed(category: pskCategory, pskId: matchedPskId, serverId: currentServerId ?? "", apply) else { return }
            } else {
                apply()
            }
            try? await publishClientState()
        }
    }

    private func applyRemoteSettings(_ apply: () -> Void) {
        if let pairingTrust {
            _ = pairingTrust.applyIfAllowed(
                category: pskCategory,
                pskId: matchedPskId,
                serverId: currentServerId ?? "",
                apply
            )
        } else {
            apply()
        }
    }

    func handleGroupUpdate(_ message: GroupUpdateMessage) async {
        let info = GroupInfo(
            groupId: message.payload.groupId,
            groupName: PlainText.received(message.payload.groupName),
            playbackState: message.payload.playbackState
        )
        currentGroup = info
        controlSink.enqueue(.groupUpdated(info))

        // If group update indicates playback is playing and we have a server ID, emit lastPlayedServerChanged
        if message.payload.playbackState == .playing, let serverId = currentServerId {
            controlSink.enqueue(.lastPlayedServerChanged(serverId: serverId))
        }
    }

    // MARK: - Binary message handlers

    func handleAudioChunk(_ message: BinaryMessage, arrival: Int64 = MonotonicClock.absoluteMicroseconds()) async {
        guard activities.contains(.playback), activeRoles.contains(.playerV1), playerStateSent, playerStreamActive else {
            Log.client.warning("Discarding audio chunk: player state or stream is not active")
            return
        }

        guard publishedAvailability else { return }
        await recordArrivalDelay(message: message, arrival: arrival)

        if emitRawAudio {
            var chunk = AudioChunk(
                data: message.data,
                serverTimestamp: message.timestamp,
                sendAhead: message.sendAhead
            )
            chunk.receiptSegment = audioReceipts.current
            if let dataDelivery {
                dataDelivery.yieldAudioIfValid(chunk, validity: validity)
            } else {
                validity.yieldIfValid(chunk, to: audioSink)
            }
        }

        // Only enqueue to engine if clock is synced. Tag the frame at ingress so a format
        // announcement invalidates chunks already waiting in the FIFO before they are decoded.
        if isClockSynced {
            audioEngine.enqueueAudioChunk(
                data: message.data,
                timestamp: message.timestamp,
                sendAhead: message.sendAhead
            )
        }
    }

    func handleArtworkBinary(_ raw: Data) async throws {
        let message = try ArtworkWireMessage(data: raw)
        // Sequence rules bind only within an active artwork stream; outside one a well-formed message is discarded.
        guard artworkStreamActive else { return }
        if message.isAnnounce {
            guard artworkTransfer == nil else { throw ArtworkTransferError.announceWhileInFlight }
            guard let timestamp = message.timestamp, let totalSize = message.totalSize else { throw ArtworkTransferError.tooShort }
            // A new announce replaces the channel's pending image immediately, even
            // when this transfer is gated and its completed bytes will be discarded.
            clearPendingArtwork(channel: message.channel)
            let deliver = publishedAvailability && artworkStateSent && channelIsEnabled(message.channel)
            artworkTransfer = ArtworkTransfer(channel: message.channel, timestamp: timestamp, totalSize: totalSize, deliver: deliver)
            if totalSize == 0 {
                let result = try completeArtworkTransfer()
                if result.deliver {
                    await receiveCompletedArtwork(result)
                }
            }
        } else if message.isCancel {
            // Cancel discards the in-flight transfer as well as any pending image;
            // the current image remains untouched until a completed image is applied.
            if artworkTransfer?.channel == message.channel {
                artworkTransfer = nil
            }
            clearPendingArtwork(channel: message.channel)
        } else {
            guard var transfer = artworkTransfer else { throw ArtworkTransferError.partWithoutTransfer }
            guard transfer.channel == message.channel else { throw ArtworkTransferError.partWrongChannel }
            if !publishedAvailability {
                // Missing image bytes prevent delivery, but all parts still count toward total_size.
                transfer.deliver = false
                transfer.data.removeAll()
            }
            if let result = try transfer.append(message.data) {
                artworkTransfer = nil
                if result.deliver {
                    await receiveCompletedArtwork(result)
                }
            } else {
                artworkTransfer = transfer
            }
        }
    }

    private func completeArtworkTransfer() throws -> ArtworkTransferResult {
        guard let transfer = artworkTransfer else { throw ArtworkTransferError.partWithoutTransfer }
        guard transfer.received == transfer.totalSize else { throw ArtworkTransferError.partPastTotalSize }
        artworkTransfer = nil
        return ArtworkTransferResult(channel: transfer.channel, timestamp: transfer.timestamp, data: transfer.data, deliver: transfer.deliver)
    }

    private func channelIsEnabled(_ channel: Int) -> Bool {
        guard artworkStateSent, artworkStreamChannels.indices.contains(channel) else { return false }
        return artworkStreamChannels[channel].source != .none
    }

    /// Replaces the channel's token so a completion or scheduled image captured under the old one is dropped.
    private func discardUndeliveredArtwork(channel: Int) {
        artworkPendingValidity[channel] = SessionValidityToken()
    }

    /// Ends the artwork stream's deliveries: queued facade applications are dropped and undelivered images discarded.
    private func invalidateArtworkStream() {
        artworkStreamValidity.invalidate()
        artworkStreamValidity = SessionValidityToken()
        for channel in artworkPendingValidity.indices {
            discardUndeliveredArtwork(channel: channel)
        }
    }

    private func deliverArtwork(_ artwork: ArtworkData) {
        if let dataDelivery {
            dataDelivery.yieldArtworkIfValid(artwork, validity: validity, streamValidity: artworkStreamValidity)
        } else {
            artworkObserver?(artwork)
            validity.yieldIfValid(artwork, to: artworkSink)
        }
    }

    private func receiveCompletedArtwork(_ result: ArtworkTransferResult) async {
        let pendingValidity = artworkPendingValidity[result.channel]
        let localTime = await clock.serverTimeToLocal(result.timestamp)
        guard pendingValidity === artworkPendingValidity[result.channel] else { return }
        let artwork = ArtworkData(channel: result.channel, data: result.data, localDisplayTime: localTime)
        let now = scheduleNow()
        if localTime <= now {
            artworkPending[result.channel] = nil
            artworkScheduleTasks[result.channel]?.cancel()
            artworkScheduleTasks[result.channel] = nil
            deliverArtwork(artwork)
        } else {
            artworkPending[result.channel] = ScheduledArtwork(artwork: artwork, localDisplayTime: localTime)
            artworkScheduleTasks[result.channel]?.cancel()
            let sleep = scheduleSleep
            let now = scheduleNow
            artworkScheduleTasks[result.channel] = Task { [weak self] in
                let delay = Duration.microseconds(localTime - now())
                try? await sleep(delay)
                await self?.applyPendingArtwork(channel: result.channel, pendingValidity: pendingValidity)
            }
        }
    }

    private func applyPendingArtwork(channel: Int, pendingValidity: SessionValidityToken) {
        guard pendingValidity === artworkPendingValidity[channel], let pending = artworkPending[channel],
              pending.localDisplayTime <= scheduleNow() else { return }
        artworkPending[channel] = nil
        artworkScheduleTasks[channel] = nil
        deliverArtwork(pending.artwork)
    }

    private func recordArrivalDelay(message: BinaryMessage, arrival: Int64) async {
        // Samples are meaningful only after the clock filter converges.
        guard message.sendAhead != 0, message.sendAhead != UInt32.max,
              await clock.hasSynced else {
            return
        }
        let (transmitTimestamp, overflow) = message.timestamp.subtractingReportingOverflow(Int64(message.sendAhead))
        guard !overflow else { return }
        let expectedArrival = await clock.serverTimeToLocal(transmitTimestamp)
        let delay = arrival - expectedArrival
        // Negative delay means the message arrived before its advertised transmit time.
        guard delay >= 0 else { return }
        arrivalDelaySamples.append(delay)
        if arrivalDelaySamples.count > 128 {
            arrivalDelaySamples.removeFirst()
        }
        guard arrivalDelaySamples.count >= 16 else {
            return
        }
        let sorted = arrivalDelaySamples.sorted()
        let index = min(sorted.count - 1, (sorted.count * 95) / 100)
        let estimateMs = max(0, Int((sorted[index] + 999) / 1_000))
        let target = min(maxMinBufferMs, max(minBufferMs, estimateMs))
        if target == lastPublishedMinBufferMs {
            minBufferPersistenceCount = 0
            return
        }
        minBufferPersistenceCount += 1
        guard minBufferPersistenceCount >= 4 else { return }
        minBufferPersistenceCount = 0
        derivedMinBufferMs = target
        lastPublishedMinBufferMs = target
        try? await publishClientState()
    }

    private func applyPendingMetadata() {
        guard let pending = metadataPending, pending.localDisplayTime <= scheduleNow() else { return }
        metadataPending = nil
        metadataScheduleTask = nil
        currentMetadata = pending.metadata
        controlSink.enqueue(.metadataReceived(pending.metadata))
    }

    private func clearPendingArtwork(channel: Int) {
        artworkPending[channel] = nil
        artworkScheduleTasks[channel]?.cancel()
        artworkScheduleTasks[channel] = nil
    }

    private func clearPendingArtwork() {
        for channel in artworkPending.keys {
            clearPendingArtwork(channel: channel)
        }
    }

    func handleVisualizerBinary(_ message: BinaryMessage, arrival: Int64 = MonotonicClock.absoluteMicroseconds()) async {
        guard activities.contains(.playback), visualizerStateSent, visualizerStreamActive,
              activeRoles.contains(.visualizerV1),
              let configuration = visualizerStreamConfiguration,
              let type = message.type.visualizerType,
              configuration.types.contains(type) else {
            Log.client.warning("Discarding visualizer binary: visualizer state, stream, role, or type is not active")
            return
        }

        guard VisualizerBinaryPayloadValidator.isValid(
            type: type,
            data: message.data,
            configuration: configuration
        ) else {
            Log.client.warning("Discarding malformed visualizer binary payload for \(type.rawValue, privacy: .public)")
            return
        }

        guard isClockSynced else {
            Log.client.warning("Discarding visualizer binary: clock is not synced")
            return
        }

        let localDisplayTime = await clock.serverTimeToLocal(message.timestamp)
        guard localDisplayTime > arrival else {
            Log.client.warning("Discarding stale visualizer binary")
            return
        }
        if let floor = visualizerTimestampFloor, message.timestamp < floor {
            Log.client.warning("Discarding out-of-order visualizer binary")
            return
        }
        visualizerTimestampFloor = message.timestamp
        guard publishedAvailability else { return }
        var visualizerData = VisualizerFrame(
            type: type,
            data: message.data,
            presentationTime: PresentationInstant(rawMicroseconds: localDisplayTime),
            serverTimestamp: message.timestamp,
            configuration: configuration,
            validity: visualizerFrameValidity
        )
        visualizerData.receiptSegment = visualizerReceipts.current
        if let dataDelivery {
            dataDelivery.offerVisualizerIfValid(visualizerData, validity: validity)
        } else if let visualizerDelivery {
            validity.offerIfValid(visualizerData, to: visualizerDelivery)
        } else {
            validity.yieldIfValid(visualizerData, to: visualizerSink)
        }
    }

    private func resetVisualizerDelivery(resetTimestampFloor: Bool) {
        visualizerReceipts.clear(fromTimestamp: nil)
        visualizerFrameValidity.invalidate()
        visualizerFrameValidity = VisualizerFrameValidity()
        if let dataDelivery {
            dataDelivery.clearVisualizer()
        } else {
            visualizerDelivery?.clear()
        }
        if resetTimestampFloor {
            visualizerTimestampFloor = nil
        }
    }
}

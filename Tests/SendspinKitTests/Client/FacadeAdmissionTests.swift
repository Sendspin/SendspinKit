import Foundation
@testable import SendspinKit
import Testing

@MainActor
@Suite("Facade every-activation admission")
struct FacadeAdmissionTests {
    @Test(arguments: [false, true])
    func registrationCannotInstallAfterDisconnect(replace: Bool) async throws {
        let psk = Psk.generate()
        let client = try SendspinClient(
            identity: .generate(), name: "Registration ownership", roles: [.metadataV1],
            pairing: PairingConfiguration(
                pairingPsk: psk, store: InMemoryPairingRecordStore(pairingPsk: psk),
                enabled: false, dynamicPairingCodeEnabled: true
            ),
            audioOutputCapabilityProvider: makeInertAudioOutputCapabilityProvider()
        )
        let barrier = AdmissionSuspensionGate()
        client.outputRegistrationDidComplete = { await barrier.wait() }
        client.audioOutputFactory = { _, _ in NoOpAudioOutput() }
        _ = try await client.openPairingWindow()
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        let oldSetup = Task { try await client.acceptConnection(transport) }
        try await server.establishSession(activities: [.playback], activeRoles: [.metadataV1])
        try #require(await waitUntil { await barrier.entered })
        #expect(client.connection == nil)
        await client.disconnect()
        client.outputRegistrationDidComplete = nil
        var replacement: SendspinConnection?
        var replacementValidity: SessionValidityToken?
        if replace {
            client.audioOutputFactory = { _, _ in NoOpAudioOutput() }
            _ = try await connectClient(client, activeRoles: [.metadataV1], activities: [.playback])
            replacement = client.connection
            replacementValidity = client.sessionValidity
        }
        await barrier.release()
        try await oldSetup.value
        #expect(client.connection === replacement)
        #expect(client.sessionValidity === replacementValidity)
        #expect(client.pairingConnection == nil)
        if replace {
            #expect(replacementValidity?.isValid == true)
            #expect(client.connectionState == .connected)
            #expect(client.drainConnectionEventsTask != nil)
        } else {
            #expect(client.connectionState == .disconnected)
            #expect(client.drainConnectionEventsTask == nil)
        }
        await client.disconnect()
    }

    @Test func directDeviceGestureBeforeConnectionSurvivesSequentialOwner() async throws {
        let device = SendspinDevice.ephemeral()
        let first = try SendspinClient(
            device: device, name: "First", roles: [.metadataV1], pairing: .display, access: .allowUnpaired
        )
        let window = try await device.openPairingWindow()
        let hold = try #require(await device.pairingOutputHold)
        await first.close()
        let second = try SendspinClient(
            device: device, name: "Second", roles: [.metadataV1], pairing: .display, access: .allowUnpaired
        )
        second.audioOutputFactory = { _, _ in NoOpAudioOutput() }
        _ = try await connectClient(second, activeRoles: [.metadataV1], activities: [.playback])
        let primary = try #require(second.connection)
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        async let accepted: Void = second.acceptConnection(transport)
        try await server.establishSession(activities: [], activeRoles: [])
        try await accepted
        let side = try #require(second.pairingConnection)
        #expect(await device.pairingWindow?.id == window)
        #expect(await device.pairingOutputHold?.id == hold.id)
        #expect(await primary.audioEngineForTesting.outputSuppressed)
        #expect(await side.audioEngineForTesting.outputSuppressed)
        #expect(second.pairingPresentationGate.isHeld)
        #expect(second.currentMetadata == nil)
        await second.close()
    }

    @Test func windowWithoutDynamicOfferingDoesNotSuppressOutput() async throws {
        let client = try makeTestClient()
        _ = try await connectClient(client)
        let connection = try #require(client.connection)
        _ = try await client.openPairingWindow()
        #expect(await connection.audioEngineForTesting.outputSuppressed == false)
        #expect(!client.pairingPresentationGate.isHeld)
        await client.disconnect()
    }

    @Test func publicWindowSuppressesBothAdmittedEnginesBeforeReturning() async throws {
        let pairingPsk = Psk.generate()
        let client = try SendspinClient(
            identity: .generate(), name: "Dynamic output hold", roles: [.playerV1, .controllerV1, .metadataV1],
            playerConfig: PlayerConfiguration(bufferCapacity: 1_024, supportedFormats: [
                AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
            ]),
            pairing: PairingConfiguration(
                pairingPsk: pairingPsk,
                store: InMemoryPairingRecordStore(pairingPsk: pairingPsk),
                enabled: false,
                dynamicPairingCodeEnabled: true
            ),
            audioOutputCapabilityProvider: makeInertAudioOutputCapabilityProvider(),
            audioOutputFactory: { _, _ in NoOpAudioOutput() }
        )
        let primaryServer = try await connectClient(client, activities: [.playback])
        let primary = try #require(client.connection)
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        async let accepted: Void = client.acceptConnection(transport)
        try await server.establishSession(activities: [], activeRoles: [])
        try await accepted
        let side = try #require(client.pairingConnection)
        _ = try await client.openPairingWindow()
        #expect(await primary.audioEngineForTesting.outputSuppressed)
        #expect(await side.audioEngineForTesting.outputSuppressed)
        #expect(client.currentMetadata == nil)
        #expect(client.currentArtwork == nil)
        #expect(client.currentGroup == nil)
        #expect(client.pairingPresentationGate.isHeld)
        let title = "Held authenticated metadata"
        let message = ServerStateMessage(payload: ServerStatePayload(
            metadata: ServerMetadataState(title: .value(title))
        ))
        try await primaryServer.sendJSON(#require(String(data: JSONEncoder().encode(message), encoding: .utf8)))
        try #require(await waitUntil {
            await primary.projectionSnapshot().metadata?.title == title
        })
        #expect(client.currentMetadata == nil)
        await client.disconnect()
    }

    @Test func heldPresentationRetainsControlLifecycle() throws {
        let client = try makeTestClient()
        client.pairingPresentationGate.transition(to: PairingOutputHoldID())
        client.applyConnectionEvent(ControlEventReceipt(
            event: .serverActivated(activities: [.playback], activeRoles: [.metadataV1]),
            presentationValidity: nil
        ))
        client.applyConnectionEvent(ControlEventReceipt(event: .clockSyncEstablished, presentationValidity: nil))
        #expect(client.currentActivities == [.playback])
        #expect(client.isClockSynced)
        #expect(client.currentMetadata == nil)
    }

    @Test func queuedEncryptedContentCannotCrossPresentationGeneration() async throws {
        let client = try makeTestClient()
        let server = try await connectClient(client)
        let connection = try #require(client.connection)
        try #require(await waitUntil { connection.controlSink.depth == 0 })
        let events = client.events()
        let observed = Task { @MainActor in
            var titles: [String] = []
            for await event in events {
                if case let .metadataReceived(metadata) = event, let title = metadata.title {
                    titles.append(title)
                }
                if case .disconnected = event {
                    return titles
                }
            }
            return titles
        }
        let gate = AdmissionSuspensionGate()
        client.controlEventWillApply = { await gate.wait() }
        func sendTitle(_ title: String) async throws {
            let message = ServerStateMessage(payload: ServerStatePayload(
                metadata: ServerMetadataState(title: .value(title))
            ))
            try await server.sendJSON(#require(String(data: JSONEncoder().encode(message), encoding: .utf8)))
        }
        try await sendTitle("Queued old content")
        try #require(await waitUntil { await gate.entered })
        client.pairingPresentationGate.transition(to: PairingOutputHoldID())
        client.applyPairingPresentationHold()
        try await sendTitle("Latest protocol content")
        try #require(await waitUntil {
            await connection.projectionSnapshot().metadata?.title == "Latest protocol content"
        })
        client.pairingPresentationGate.transition(to: nil)
        await client.restorePairingPresentation()
        #expect(client.currentMetadata?.title == "Latest protocol content")
        client.controlEventWillApply = nil
        await gate.release()
        try #require(await waitUntil { connection.controlSink.depth == 0 })
        #expect(client.currentMetadata?.title == "Latest protocol content")
        try await sendTitle("Fresh content")
        try #require(await waitUntil { await MainActor.run { client.currentMetadata?.title == "Fresh content" } })
        await client.disconnect()
        #expect(client.connectionState == .disconnected)
        #expect(await observed.value == ["Fresh content"])
    }

    @Test("An initially empty side escalates, promotes and retains its gate for later declarations")
    func emptySideEscalatesAndDeescalates() async throws {
        let client = try makeTestClient()
        let first = try await connectClient(client, activities: [.playback])
        let incumbent = try #require(client.connection)
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        async let accepted: Void = client.acceptConnection(transport)
        try await server.establishSession(activities: [], activeRoles: [])
        try await accepted
        let side = try #require(client.pairingConnection)
        try await server.sendActivation(activities: [.playback], activeRoles: [])
        try #require(await waitUntil { await MainActor.run { client.connection === side } })
        #expect(await waitUntil { await first.disconnectCalled })
        #expect(client.pairingConnection == nil)
        #expect(!client.admissionCoordinator.contains(id: incumbent.admissionID))
        try await server.sendActivation(activities: [], activeRoles: [])
        #expect(await waitUntil { await side.activities.isEmpty })
        try await server.sendActivation(activities: [.playback], activeRoles: [])
        #expect(await waitUntil { await side.activities == [.playback] })
        #expect(client.connection === side)
        #expect(await transport.disconnectCalled == false)
        await client.disconnect()
    }

    @Test("A combined declaration displaces both unprotected holders and remains live after deescalation")
    func combinedDeclarationDisplacesBoth() async throws {
        let client = try SendspinClient(
            identity: .generate(), name: "Combined admission", roles: [],
            unpairedAccessEnabled: true,
            pairing: PairingConfiguration(
                pairingPsk: .generate(),
                enabled: false,
                staticPairingCode: "12345678",
                staticPairingCodeEnabled: true
            ),
            audioOutputCapabilityProvider: makeInertAudioOutputCapabilityProvider(),
            handshakeTimeout: .seconds(3),
            audioOutputFactory: { _, _ in NoOpAudioOutput() }
        )
        let firstTransport = MockTransport()
        let first = MockNoiseServer(transport: firstTransport, psk: .sentinel)
        async let firstAccepted: Void = client.acceptConnection(firstTransport)
        try await first.establishSession(activities: [.playback], activeRoles: [])
        try await firstAccepted
        try await waitForState(client, expected: .connected, timeout: .seconds(3))
        let secondTransport = MockTransport()
        let second = MockNoiseServer(transport: secondTransport, psk: .sentinel)
        async let secondAccepted: Void = client.acceptConnection(secondTransport)
        try await second.beginAdmission()
        try await sendPairingActivation(second, activities: [.pairing])
        try await secondAccepted
        let pairingHolder = try #require(client.pairingConnection)
        try #require(await waitUntil { await second.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).count == 1 })
        #expect(await pairingHolder.pairingInitSent == false)
        let thirdTransport = MockTransport()
        let third = MockNoiseServer(transport: thirdTransport, psk: .sentinel)
        async let thirdAccepted: Void = client.acceptConnection(thirdTransport)
        try await third.beginAdmission()
        try await sendPairingActivation(third, activities: [.playback, .pairing])
        try await thirdAccepted
        let winner = try #require(client.connection)
        #expect(await waitUntil { await first.disconnectCalled })
        #expect(await waitUntil { await secondTransport.disconnectCalled })
        #expect(client.pairingConnection == nil)
        #expect(await winner.activities == [.playback, .pairing])
        try await sendPairingActivation(third, activities: [.pairing])
        #expect(await waitUntil { await winner.activities == [.pairing] })
        try await sendPairingActivation(third, activities: [.playback, .pairing])
        #expect(await waitUntil { await winner.activities == [.playback, .pairing] })
        #expect(await thirdTransport.disconnectCalled == false)
        await client.disconnect()
    }

    @Test(
        "An admitted pairing side survives primary loss or rejection and retains its activation gate",
        arguments: [(false, false), (true, false), (true, true)]
    )
    func pairingSideSurvivesPrimaryTermination(_ scenario: (Bool, Bool)) async throws {
        let (protect, rejectPrimary) = scenario
        let client = try SendspinClient(
            identity: .generate(), name: "Survivor", roles: [], unpairedAccessEnabled: true,
            pairing: PairingConfiguration(
                pairingPsk: .generate(),
                enabled: false,
                staticPairingCode: "12345678",
                staticPairingCodeEnabled: true
            ),
            audioOutputCapabilityProvider: makeInertAudioOutputCapabilityProvider(),
            handshakeTimeout: .seconds(3), audioOutputFactory: { _, _ in NoOpAudioOutput() }
        )
        let primaryTransport = MockTransport()
        let primaryServer = MockNoiseServer(transport: primaryTransport, psk: .sentinel)
        async let primaryAccepted: Void = client.acceptConnection(primaryTransport)
        try await primaryServer.establishSession(activities: [.playback], activeRoles: [])
        try await primaryAccepted
        try await waitForState(client, expected: .connected, timeout: .seconds(3))
        let sideTransport = MockTransport()
        let sideServer = MockNoiseServer(transport: sideTransport, psk: .sentinel)
        async let sideAccepted: Void = client.acceptConnection(sideTransport)
        try await sideServer.beginAdmission()
        try await sendPairingActivation(sideServer, activities: [.pairing])
        try await sideAccepted
        let side = try #require(client.pairingConnection)
        let validity = try #require(client.pairingSessionValidity)
        let gate = try #require(client.pairingActivationGate)
        try #require(await waitUntil { await sideServer.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).count == 1 })
        let attempt = try #require(await side.pairingAttemptSnapshot()?.id)
        if protect {
            try await side.openAuthorizedPairingWindowForTesting(attemptID: attempt)
            try #require(await waitUntil { await sideServer.clientJSONMessages(ofType: ClientPairInitMessage.typeString).count == 1 })
        }
        if rejectPrimary {
            try await sendPairingActivation(primaryServer, activities: [.playback, .pairing])
        } else {
            await primaryTransport.disconnect()
        }
        try #require(await waitUntil { await MainActor.run { client.connection === side } })
        #expect(client.sessionValidity === validity)
        #expect(client.primaryActivationGate === gate)
        #expect(await sideTransport.disconnectCalled == false)
        #expect(await side.pairingAttemptSnapshot()?.id == attempt)
        try await sideServer.sendActivation(activities: [.playback], activeRoles: [])
        try #require(await waitUntil { await side.activities == [.playback] })
        try #require(await waitUntil { await MainActor.run { client.currentActivities == [.playback] } })
        #expect(client.connection === side)
        #expect(client.currentActivities == [.playback])
        await client.disconnect()
        #expect(await sideTransport.disconnectCalled)
    }

    @Test("Suspended initial publication cannot overwrite close or replacement ownership", arguments: [false, true])
    func suspendedInitialPublication(_ replace: Bool) async throws {
        let client = try makeTestClient()
        let gate = AdmissionSuspensionGate()
        client.initialStateWillPublish = { await gate.wait() }
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        let accepting = Task { try await client.acceptConnection(transport) }
        try await server.establishSession(activities: [.playback], activeRoles: [.metadataV1])
        try #require(await waitUntil { await gate.entered })
        let old = try #require(client.connection)
        let oldValidity = try #require(client.sessionValidity)
        client.initialStateWillPublish = nil
        if replace {
            let replacementTransport = MockTransport()
            let replacementServer = MockNoiseServer(transport: replacementTransport, psk: .sentinel)
            async let replacementAccepted: Void = client.acceptConnection(replacementTransport)
            try await replacementServer.establishSession(activities: [.playback], activeRoles: [.metadataV1])
            try await replacementAccepted
            let replacement = try #require(client.connection)
            #expect(replacement !== old)
            let drain = try #require(client.drainConnectionEventsTask)
            let validity = client.sessionValidity
            await gate.release()
            try await accepting.value
            #expect(client.connection === replacement)
            #expect(client.sessionValidity === validity)
            #expect(client.drainConnectionEventsTask == drain)
            #expect(client.connectionState == .connected)
            #expect(await replacementTransport.disconnectCalled == false)
            await client.disconnect()
        } else {
            await client.close()
            await gate.release()
            do {
                try await accepting.value
                Issue.record("Closed admission must report termination")
            } catch is TerminatedError {}
            #expect(client.connection == nil)
            #expect(client.drainConnectionEventsTask == nil)
            #expect(client.connectionState == .disconnected)
        }
        #expect(!oldValidity.isValid)
        #expect(await transport.disconnectCallCount == 1)
        #expect(await old.lifecycle == .stopped)
    }

    @Test(
        "Suspended side setup follows retained ownership across promotion and demotion",
        arguments: [(false, false), (true, false), (false, true)]
    )
    func suspendedSideSetupFollowsOwnership(_ scenario: (Bool, Bool)) async throws {
        let (demote, activateWhileHeld) = scenario
        let client = try makeTestClient()
        let primaryServer = try await connectClient(client, activities: demote || activateWhileHeld ? [] : [.playback])
        let originalPrimary = try #require(client.connection)
        let suspension = AdmissionSuspensionGate()
        client.initialStateWillPublish = { await suspension.wait() }
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        let accepting = Task { try await client.acceptConnection(transport) }
        try await server.establishSession(activities: [], activeRoles: [.metadataV1])
        try #require(await waitUntil { await suspension.entered })
        let side = try #require(client.pairingConnection)
        let validity = try #require(client.pairingSessionValidity)
        let activationGate = try #require(client.pairingActivationGate)
        let drain = try #require(client.pairingConnectionDrainTask)
        if demote || activateWhileHeld {
            try await server.sendActivation(activities: [.playback], activeRoles: [.metadataV1])
        } else {
            await primaryServer.transport.disconnect()
        }
        try #require(await waitUntil { await MainActor.run { client.connection === side } })
        if activateWhileHeld {
            try #require(await waitUntil { await MainActor.run { client.currentActivities == [.playback] } })
        }
        client.initialStateWillPublish = nil
        var replacementDrain: Task<Void, Never>?
        if demote {
            try await server.sendActivation(activities: [], activeRoles: [.metadataV1])
            try #require(await waitUntil { await side.activities.isEmpty })
            try await primaryServer.sendActivation(activities: [.playback], activeRoles: [])
            try #require(await waitUntil { await MainActor.run { client.connection === originalPrimary } })
            replacementDrain = client.drainConnectionEventsTask
            #expect(client.pairingConnection === side)
        }
        await suspension.release()
        try await accepting.value
        #expect(validity.isValid)
        #expect(client.admissionCoordinator.contains(id: side.admissionID))
        #expect(await transport.disconnectCalled == false)
        if demote {
            #expect(client.connection === originalPrimary)
            #expect(client.drainConnectionEventsTask == replacementDrain)
            #expect(client.pairingConnectionDrainTask == drain)
            #expect(client.pairingSessionValidity === validity)
            #expect(client.pairingActivationGate === activationGate)
            #expect(client.currentActivities == [.playback])
        } else {
            #expect(client.connection === side)
            #expect(client.drainConnectionEventsTask == drain)
            #expect(client.sessionValidity === validity)
            #expect(client.primaryActivationGate === activationGate)
        }
        if !activateWhileHeld {
            try await server.sendActivation(activities: [.playback], activeRoles: [.metadataV1])
            try #require(await waitUntil { await side.activities == [.playback] })
        }
        #expect(client.connection === side)
        #expect(await waitUntil { await MainActor.run { client.currentActivities == [.playback] } })
        await client.disconnect()
    }

    @Test("Failed survivor promotion finalizes only an ownerless facade", arguments: [false, true])
    func failedSurvivorPromotionFinalizesDisconnection(_ replace: Bool) async throws {
        let client = try makeTestClient()
        let events = Task { () -> [ClientEvent] in
            var collected: [ClientEvent] = []
            for await event in client.events() {
                collected.append(event)
            }
            return collected
        }
        let primaryServer = try await connectClient(client, activities: [.playback])
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        async let accepted: Void = client.acceptConnection(transport)
        try await server.establishSession(activities: [], activeRoles: [])
        try await accepted
        let side = try #require(client.pairingConnection)
        let validity = try #require(client.pairingSessionValidity)
        client.playerStreamActive = true
        client.artworkStreamActive = true
        let suspension = AdmissionSuspensionGate()
        client.survivorSnapshotWillRead = { await suspension.wait() }
        let completed = AdmissionSuspensionGate()
        client.survivorPromotionDidFinish = { await completed.release() }
        await primaryServer.transport.disconnect()
        try #require(await waitUntil { await suspension.entered })
        await transport.disconnect()
        let peerCloseCount = await transport.disconnectCallCount
        try #require(await waitUntil { await MainActor.run { client.pairingConnection == nil } })
        if replace {
            _ = try await connectClient(client, activities: [.playback])
            let replacement = try #require(client.connection)
            let replacementDrain = client.drainConnectionEventsTask
            let replacementValidity = client.sessionValidity
            await suspension.release()
            await completed.wait()
            #expect(client.connection === replacement)
            #expect(client.drainConnectionEventsTask == replacementDrain)
            #expect(client.sessionValidity === replacementValidity)
            #expect(client.connectionState == .connected)
            #expect(client.currentActivities == [.playback])
            await client.close()
            let terminal = await events.value.filter {
                if case .disconnected = $0 {
                    true
                } else {
                    false
                }
            }
            #expect(terminal.isEmpty)
            return
        }
        await suspension.release()
        await completed.wait()
        try #require(await waitUntil { await MainActor.run { client.connectionState == .disconnected } })
        #expect(client.connection == nil)
        #expect(client.pairingConnection == nil)
        #expect(client.currentServerId == nil)
        #expect(client.currentActivities.isEmpty)
        #expect(client.currentStreamFormat == nil)
        #expect(!client.playerStreamActive)
        #expect(!client.artworkStreamActive)
        #expect(client.drainConnectionEventsTask == nil)
        #expect(client.pairingConnectionDrainTask == nil)
        #expect(!validity.isValid)
        #expect(await side.lifecycle == .stopped)
        #expect(await transport.disconnectCallCount == peerCloseCount + 1)
        await client.close()
        let terminal = await events.value.filter {
            if case .disconnected = $0 {
                true
            } else {
                false
            }
        }
        #expect(terminal.count == 1)
    }

    @Test("First activation is bounded at thirty seconds and expiry releases the provisional slot")
    func firstActivationDeadlineReleasesCandidate() async throws {
        let client = try makeTestClient(handshakeTimeout: HandshakeDriver.firstActivationTimeout * 2)
        _ = try await connectClient(client, activities: [.playback])
        let incumbent = client.connection
        let gate = AdmissionSuspensionGate()
        client.activationSleep = { try await gate.sleep($0) }
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        let accepting = Task { try await client.acceptConnection(transport) }
        try await server.beginAdmission()
        try #require(await waitUntil { await gate.entered })
        let requested = try #require(await gate.requestedDuration)
        #expect(requested <= HandshakeDriver.firstActivationTimeout)
        #expect(requested > HandshakeDriver.firstActivationTimeout / 2)
        #expect(client.arbitrationInProgress)
        await gate.release()
        do { try await accepting.value } catch {
            #expect(error as? HandshakeError == .timeout || error as? HandshakeError == .transportClosed)
        }
        #expect(!client.arbitrationInProgress)
        #expect(await transport.disconnectCalled)
        #expect(client.connection === incumbent)
        client.activationSleep = { try await Task.sleep(for: $0) }
        let nextTransport = MockTransport()
        let next = MockNoiseServer(transport: nextTransport, psk: .sentinel)
        async let nextAccepted: Void = client.acceptConnection(nextTransport)
        try await next.establishSession(activities: [], activeRoles: [])
        try await nextAccepted
        #expect(client.pairingConnection != nil)
        #expect(await nextTransport.disconnectCalled == false)
        await client.disconnect()
    }

    private nonisolated func sendPairingActivation(_ server: MockNoiseServer, activities: Set<Activity>) async throws {
        let message = ServerActivateMessage(payload: ServerActivatePayload(
            activities: Array(activities), activeRoles: [],
            pairing: PairingDirective(method: PairMethod.staticPairingCode)
        ))
        let data = try JSONEncoder().encode(message)
        let text = try #require(String(bytes: data, encoding: .utf8))
        try await server.sendJSON(text)
    }

    @Test("At capacity a playback candidate wins against every empty holder")
    func capacityEmptyHolderFallback() async throws {
        let client = try makeTestClient()
        let first = try await connectClient(client, activities: [])
        let firstConnection = try #require(client.connection)
        let secondTransport = MockTransport()
        let second = MockNoiseServer(transport: secondTransport, psk: .sentinel)
        async let secondAccepted: Void = client.acceptConnection(secondTransport)
        try await second.establishSession(activities: [], activeRoles: [])
        try await secondAccepted
        #expect(client.pairingConnection != nil)
        let thirdTransport = MockTransport()
        let third = MockNoiseServer(transport: thirdTransport, psk: .sentinel)
        async let thirdAccepted: Void = client.acceptConnection(thirdTransport)
        try await third.establishSession(activities: [.playback], activeRoles: [])
        try await thirdAccepted
        #expect(await waitUntil { await first.disconnectCalled })
        #expect(await waitUntil { await secondTransport.disconnectCalled })
        #expect(client.connection !== firstConnection)
        #expect(client.pairingConnection == nil)
        #expect(await thirdTransport.disconnectCalled == false)
        await client.disconnect()
    }

    @Test("At capacity an empty candidate without last-playback priority loses without displacement")
    func capacityEmptyCandidateLoses() async throws {
        let client = try makeTestClient()
        let first = try await connectClient(client, activities: [])
        let incumbent = client.connection
        let secondTransport = MockTransport()
        let second = MockNoiseServer(transport: secondTransport, psk: .sentinel)
        async let secondAccepted: Void = client.acceptConnection(secondTransport)
        try await second.establishSession(activities: [], activeRoles: [])
        try await secondAccepted
        let side = client.pairingConnection
        let thirdTransport = MockTransport()
        let third = MockNoiseServer(transport: thirdTransport, psk: .sentinel)
        async let thirdAccepted: Void = client.acceptConnection(thirdTransport)
        try await third.establishSession(activities: [], activeRoles: [])
        try await thirdAccepted
        #expect(await thirdTransport.disconnectCalled)
        let messages = await third.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString)
        #expect(try JSONDecoder().decode(ClientGoodbyeMessage.self, from: #require(messages.last)).payload.reason == .concurrentAttempt)
        #expect(client.connection === incumbent)
        #expect(client.pairingConnection === side)
        #expect(await first.disconnectCalled == false)
        #expect(await secondTransport.disconnectCalled == false)
        await client.disconnect()
    }
}

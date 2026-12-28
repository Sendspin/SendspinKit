import CryptoKit
import Foundation
import os
@testable import SendspinKit
import Testing

private struct StaticFixtureResource: Decodable {
    let staticTranscript: StaticFixture

    enum CodingKeys: String, CodingKey { case staticTranscript = "static_transcript" }
}

private struct StaticFixture: Decodable {
    let provenance: String
    let handshakeHash: String
    let counter: UInt32
    let sid: String
    let code: String
    let scalarA: String
    let scalarB: String
    let generator: String
    let pakeMsg1: String
    let pakeMsg2: String
    let isk: String
    let serverKc: String
    let clientKc: String
    let wrappedPsk: String

    enum CodingKeys: String, CodingKey {
        case provenance
        case handshakeHash = "handshake_hash"
        case counter
        case sid
        case code
        case scalarA = "scalar_A"
        case scalarB = "scalar_B"
        case generator
        case pakeMsg1 = "pake_msg_1"
        case pakeMsg2 = "pake_msg_2"
        case isk
        case serverKc = "server_kc"
        case clientKc = "client_kc"
        case wrappedPsk = "wrapped_psk"
    }
}

private enum StaticTestError: Error { case missingMessage(String) }

private func staticFixture() throws -> StaticFixture {
    let url = try #require(Bundle.module.url(
        forResource: "cpace-mcf-known-answer",
        withExtension: "json",
        subdirectory: "Resources"
    ))
    return try JSONDecoder().decode(StaticFixtureResource.self, from: Data(contentsOf: url)).staticTranscript
}

private func pairingRecords(_ store: any PairingRecordStore) async -> [PairingRecord] {
    do {
        return try await store.listRecords()
    } catch {
        Issue.record("Pairing record listing failed: \(error)")
        return []
    }
}

private actor PairingRetryGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var entries = 0
    var isReleased: Bool {
        released
    }

    func wait() async {
        entries += 1
        await withTaskCancellationHandler {
            if !released {
                await withCheckedContinuation { waiters.append($0) }
            }
        } onCancel: {
            Task { await self.release() }
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private struct StaticTestSession {
    let client: SendspinClient
    let server: MockNoiseServer
    let transport: MockTransport
    let store: any PairingRecordStore
    let events: AsyncStream<ClientEvent>
}

@MainActor
private func makeStaticTestSession(
    store: (any PairingRecordStore)? = nil,
    primary: Bool = false,
    attemptTimeout: Duration = .seconds(120),
    windowLifetime: Duration = .seconds(300),
    pairingHandshakeHashOverride: Data? = nil,
    pairingScalarBOverride: Data? = nil
) async throws -> StaticTestSession {
    let pairingPsk = Psk.generate()
    let resolvedStore: any PairingRecordStore = store ?? InMemoryPairingRecordStore(pairingPsk: pairingPsk)
    let client = try SendspinClient(
        identity: .generate(),
        name: "Static Pairing Test Client",
        roles: primary ? [.playerV1, .controllerV1] : [],
        playerConfig: primary ? PlayerConfiguration(
            bufferCapacity: 65_536,
            supportedFormats: [AudioFormatSpec(codec: .pcm, channels: 1, sampleRate: 8_000, bitDepth: 16)],
            volumeMode: .none,
            emitRawAudioEvents: true
        ) : nil,
        pairing: PairingConfiguration(
            pairingPsk: pairingPsk,
            store: resolvedStore,
            enabled: false,
            staticPairingCode: "12345678",
            staticPairingCodeEnabled: true
        ),
        audioOutputCapabilityProvider: AudioOutputCapabilityService(),
        pairingAttemptTimeout: attemptTimeout,
        pairingWindowLifetime: windowLifetime,
        pairingHandshakeHashOverride: pairingHandshakeHashOverride,
        pairingScalarBOverride: pairingScalarBOverride,
        audioOutputFactory: { _, _ in NoOpAudioOutput() }
    )
    let transport = MockTransport()
    let server = MockNoiseServer(transport: transport, psk: .sentinel)
    let events = client.events()
    async let accepted: Void = client.acceptConnection(transport)
    try await server.establishSession(
        activities: primary ? [.playback] : [],
        activeRoles: primary ? [.playerV1, .controllerV1] : []
    )
    try await accepted
    #expect(await waitUntil { await MainActor.run { client.connectionState == .connected } })
    if primary {
        let sideTransport = MockTransport()
        let side = MockNoiseServer(transport: sideTransport, psk: .sentinel)
        async let sideAccepted: Void = client.acceptConnection(sideTransport)
        try await side.beginAdmission(name: "Static Pairing Side")
        try await activateStatic(side)
        try await sideAccepted
        return StaticTestSession(client: client, server: side, transport: sideTransport, store: resolvedStore, events: events)
    }
    return StaticTestSession(client: client, server: server, transport: transport, store: resolvedStore, events: events)
}

private func activateStatic(_ server: MockNoiseServer, waitForResponse: Bool = true) async throws {
    let previousMessages = await server.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).count
        + server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).count
        + server.clientJSONMessages(ofType: PairAbortMessage.typeString).count
    let activation = ServerActivateMessage(payload: ServerActivatePayload(
        activities: [.pairing],
        activeRoles: [],
        pairing: PairingDirective(method: PairMethod.staticPairingCode)
    ))
    let data = try JSONEncoder().encode(activation)
    let text = try #require(String(data: data, encoding: .utf8))
    try await server.sendJSON(text)
    guard waitForResponse else { return }
    try #require(await waitUntil {
        await server.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).count
            + server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).count
            + server.clientJSONMessages(ofType: PairAbortMessage.typeString).count > previousMessages
    })
}

private func waitForStaticClientMessage(
    _ server: MockNoiseServer,
    type: String,
    count: Int = 1
) async throws -> Data {
    #expect(await waitUntil(timeout: .seconds(3)) {
        await server.clientJSONMessages(ofType: type).count >= count
    })
    guard let message = await server.clientJSONMessages(ofType: type).last else {
        throw StaticTestError.missingMessage(type)
    }
    return message
}

@MainActor
private func pairingWireBarrier(_ session: StaticTestSession) async throws {
    let marker = Base64URL.encode(Psk.generate().bytes)
    try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(GroupUpdateMessage(
        payload: GroupUpdatePayload(playbackState: .stopped, groupId: marker, groupName: marker)
    )), encoding: .utf8)))
    #expect(await waitUntil { await MainActor.run { session.client.currentGroup?.groupId == marker } })
}

private func pairingTypes(_ server: MockNoiseServer) async -> [String] {
    await server.decryptedMessages.compactMap { message in
        guard message.first == NoiseFrameType.json else { return nil }
        return SendspinEncoding.messageType(of: Data(message.dropFirst()))
    }
}

private func pairingWireTypes(_ server: MockNoiseServer) async -> [String] {
    await pairingTypes(server).filter {
        [ClientPairPendingMessage.typeString, ClientPairInitMessage.typeString, PairAbortMessage.typeString].contains($0)
    }
}

private func staticServerTranscript(_ session: StaticTestSession, operatorOpen: Bool = false) async throws -> (Data, Data) {
    let fixture = try staticFixture()
    let initData: Data
    if operatorOpen {
        let attemptID = try #require(await MainActor.run { session.client.currentPairing?.id })
        try await session.client.openAuthorizedPairingWindowForTesting(for: attemptID)
        initData = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
    } else {
        initData = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
    }
    let initMessage = try JSONDecoder().decode(ClientPairInitMessage.self, from: initData)
    #expect(initMessage.payload.pairingIndex == fixture.counter)
    #expect(initMessage.payload.commitB == nil)

    let sid = dataFromHex(fixture.sid)
    let cpace = try CPace(
        role: .initiator,
        prs: Data(fixture.code.utf8),
        sid: sid,
        scalarOverride: dataFromHex(fixture.scalarA)
    )
    #expect(cpace.publicShare == dataFromHex(fixture.pakeMsg1))
    try await session.server.sendJSON(String(data: JSONEncoder().encode(ServerPairAuthMessage(
        payload: ServerPairAuthPayload(pakeMsg1: Base64URL.encode(cpace.publicShare))
    )), encoding: .utf8)!)
    let clientAuthData = try await waitForStaticClientMessage(session.server, type: ClientPairAuthMessage.typeString)
    let clientAuth = try JSONDecoder().decode(ClientPairAuthMessage.self, from: clientAuthData)
    #expect(clientAuth.payload.pakeMsg2 == Base64URL.encode(dataFromHex(fixture.pakeMsg2)))
    let clientShare = try #require(Base64URL.decode(clientAuth.payload.pakeMsg2, count: 32))
    let secrets = try cpace.derive(remoteShare: clientShare)
    #expect(secrets.isk == dataFromHex(fixture.isk))
    #expect(CPaceX25519.mcfTag(
        isk: secrets.isk,
        sid: sid,
        share: cpace.publicShare,
        associatedData: CPaceX25519.defaultInitiatorAD
    ) == dataFromHex(fixture.serverKc))

    try await session.server.sendJSON(String(data: JSONEncoder().encode(ServerPairConfirmMessage(
        payload: ServerPairConfirmPayload(serverKc: Base64URL.encode(dataFromHex(fixture.serverKc)))
    )), encoding: .utf8)!)
    let confirmData = try await waitForStaticClientMessage(session.server, type: ClientPairConfirmMessage.typeString)
    let finalizeData = try await waitForStaticClientMessage(session.server, type: ClientPairFinalizeMessage.typeString)
    return (confirmData, finalizeData)
}

@MainActor
@Suite("Static pairing windows", .timeLimit(.minutes(1)))
struct StaticPairingWindowTests {
    @Test("static authentication counts once even when the attempt is cancelled")
    func staticAuthCountsBeforeCancellation() async throws {
        let session = try await makeStaticTestSession()
        try await session.client.openAuthorizedPairingWindowForTesting()
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        let fixture = try staticFixture()
        let auth = ServerPairAuthMessage(payload: ServerPairAuthPayload(pakeMsg1: Base64URL.encode(dataFromHex(fixture.pakeMsg1))))
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(auth), encoding: .utf8)))
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairAuthMessage.typeString)
        #expect(await session.client.pairingWindow?.staticAttempts == 1)
        let attemptID = try #require(session.client.currentPairing?.id)
        try await session.client.cancelPairing(attemptID: attemptID)
        let abortData = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        let abort = try JSONDecoder().decode(PairAbortMessage.self, from: abortData)
        #expect(abort.payload.pairingIndex == fixture.counter)
        #expect(abort.payload.reason == .userCancelled)
        #expect(await session.client.pairingWindow?.staticAttempts == 1)
        #expect(await session.transport.disconnectCalled == false)
        await session.client.disconnect()
    }

    @Test("malformed pairing payload is ignored during client abort discard")
    func malformedPairingFrameDuringDiscardIsIgnored() async throws {
        let session = try await makeStaticTestSession()
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        let id = try #require(session.client.currentPairing?.id)
        try await session.client.cancelPairing(attemptID: id)
        _ = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        try await session.server.sendJSON("{\"type\":\"\(ServerPairAuthMessage.typeString)\",\"payload\":{\"pake_msg1\":false}}")
        try await pairingWireBarrier(session)
        #expect(session.client.connectionState == .connected)
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).count == 1)
        #expect(await session.server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString).isEmpty)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString, count: 2)
        #expect(session.client.connectionState == .connected)
        await session.client.disconnect()
    }

    @Test("idle finalize closes without an application response")
    func idleFinalizeClosesSilently() async throws {
        let session = try await makeStaticTestSession()
        _ = try await waitForStaticClientMessage(session.server, type: ClientHelloMessage.typeString)
        try await session.server.sendJSON("{\"type\":\"\(ServerPairFinalizeMessage.typeString)\",\"payload\":{}}")
        #expect(await waitUntil { await MainActor.run { session.client.connectionState == .disconnected } })
        let outboundPairingTypes: Set<String> = [
            ClientPairPendingMessage.typeString, ClientPairInitMessage.typeString,
            ClientPairAuthMessage.typeString, ClientPairRetryMessage.typeString,
            ClientPairConfirmMessage.typeString, ClientPairFinalizeMessage.typeString, PairAbortMessage.typeString
        ]
        #expect(await pairingTypes(session.server).filter { outboundPairingTypes.contains($0) }.isEmpty)
        #expect(await session.server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString).isEmpty)
        await session.client.disconnect()
    }

    @Test("server abort does not authorize later pairing messages")
    func serverAbortThenAuthClosesSilently() async throws {
        let fixture = try staticFixture()
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerPairAbortMessage(
            payload: ServerPairAbortPayload(reason: PairAbortReason.userCancelled.rawValue)
        )), encoding: .utf8)))
        #expect(await waitUntil { await connection.pairingAttemptID == nil })
        let responseTypes: Set<String> = [
            ClientPairPendingMessage.typeString, ClientPairInitMessage.typeString,
            ClientPairAuthMessage.typeString, ClientPairRetryMessage.typeString,
            ClientPairConfirmMessage.typeString, ClientPairFinalizeMessage.typeString, PairAbortMessage.typeString
        ]
        let before = await pairingTypes(session.server).filter { responseTypes.contains($0) }
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerPairAuthMessage(
            payload: ServerPairAuthPayload(pakeMsg1: Base64URL.encode(dataFromHex(fixture.pakeMsg1)))
        )), encoding: .utf8)))
        #expect(await waitUntil { await MainActor.run { session.client.connectionState == .disconnected } })
        #expect(await pairingTypes(session.server).filter { responseTypes.contains($0) } == before)
        await session.client.disconnect()
    }

    @Test("method rejection discards in-flight messages until activation")
    func methodNotSupportedAbortDiscardsLateServerMessages() async throws {
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerActivateMessage(
            payload: ServerActivatePayload(
                activities: [.pairing],
                activeRoles: [],
                pairing: PairingDirective(method: PairMethod.dynamicPairingCode, format: PairingCodeFormat.digits.rawValue)
            )
        )), encoding: .utf8)))
        _ = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerPairInitMessage(
            payload: ServerPairInitPayload(nonceA: Base64URL.encode(Psk.generate().bytes))
        )), encoding: .utf8)))
        try await pairingWireBarrier(session)
        #expect(await connection.discardingPairingMessages)
        #expect(session.client.connectionState == .connected)
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).count == 1)
        #expect(await session.server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString).isEmpty)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        #expect(await !(connection.discardingPairingMessages))
        await session.client.disconnect()
    }

    @Test("late abort after client cancellation has no effect")
    func lateAbortAfterClientEndedIsNoOp() async throws {
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        let id = try #require(await connection.pairingAttemptID)
        try await session.client.cancelPairing(attemptID: id)
        _ = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerPairAbortMessage(
            payload: ServerPairAbortPayload(reason: PairAbortReason.userCancelled.rawValue)
        )), encoding: .utf8)))
        try await pairingWireBarrier(session)
        #expect(await connection.pairingAttemptID == nil)
        #expect(await connection.discardingPairingMessages)
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).count == 1)
        #expect(await session.server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString).isEmpty)
        #expect(session.client.connectionState == .connected)
        await session.client.disconnect()
    }

    @Test("device window cancellation aborts its active encrypted attempt")
    func cancelWindowAbortsActiveAttempt() async throws {
        let session = try await makeStaticTestSession()
        let window = try await session.client.openPairingWindow()
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        try await session.client.cancelPairingWindow(window)
        let data = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        let abort = try JSONDecoder().decode(PairAbortMessage.self, from: data)
        #expect(abort.payload.reason == .userCancelled)
        #expect(await session.client.pairingWindow == nil)
        #expect(await waitUntil { await MainActor.run { session.client.currentPairing?.phase == .ended(PairAbortReason.userCancelled.rawValue) } })
        #expect(session.client.currentPairing?.code == nil)
        await session.client.disconnect()
    }

    @Test("window revocation aborts committed init before transport completion", arguments: [false, true])
    func committedInitRevocation(replace: Bool) async throws {
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        await session.transport.holdNextOutboundCompletion()
        let window = try await session.client.openPairingWindow()
        try #require(await waitUntil { await session.transport.isOutboundCompletionHeld })
        #expect(await connection.pairingAttemptTask != nil)
        let runtime = await connection.pairingWindowRuntime
        #expect(runtime.initAuthorization.hasCommittedAttempts)
        if replace {
            _ = try await session.client.openPairingWindow()
        } else {
            try await session.client.cancelPairingWindow(window)
        }
        await session.transport.releaseOutboundCompletion()
        try #require(await waitUntil { await MainActor.run { session.client.currentPairing?.phase == .ended(PairAbortReason.userCancelled.rawValue) }
        })
        #expect(await connection.pairingAttemptID == nil)
        let data = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        #expect(try JSONDecoder().decode(PairAbortMessage.self, from: data).payload.reason == .userCancelled)
        #expect(await pairingWireTypes(session.server) == [
            ClientPairPendingMessage.typeString, ClientPairInitMessage.typeString, PairAbortMessage.typeString
        ])
        #expect(await waitUntil { !runtime.initAuthorization.hasCommittedAttempts })
        #expect(await connection.pairingAttemptTask == nil)
        if let current = await session.client.pairingWindow {
            try await session.client.cancelPairingWindow(current.id)
        }
        #expect(await waitUntil { await session.client.pairingOutputHold == nil })
        await session.client.disconnect()
    }

    @Test("window opening during pending completion is replayed once")
    func pendingCompletionReplaysAuthorization() async throws {
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        try await pairingWireBarrier(session)
        let gate = PairingRetryGate()
        await connection.setPairingInitRetryGate { await gate.wait() }
        try await activateStatic(session.server, waitForResponse: false)
        try #require(await waitUntil { await gate.entries == 1 })
        await session.transport.holdNextOutboundCompletion()
        await connection.setPairingInitRetryGate(nil)
        await gate.release()
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        try #require(await waitUntil { await session.transport.isOutboundCompletionHeld })
        let attempt = try #require(await connection.pairingAttemptID)
        #expect(await connection.pairingInitRetryClaim != nil)
        #expect(await connection.pairingAttemptTask == nil)
        let window = try await session.client.openPairingWindow()
        try #require(await waitUntil { await connection.pairingInitMissedReconcile == attempt })
        #expect(await connection.pairingWindowReservation == nil)
        await session.transport.releaseOutboundCompletion()
        let initialized = await waitUntil {
            await session.server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).count == 1
        }
        #expect(initialized)
        if initialized {
            try await pairingWireBarrier(session)
            #expect(await connection.pairingAttemptTask != nil)
            #expect(await session.client.pairingWindow?.staticAttempts == 0)
            #expect(await session.client.pairingWindow?.dynamicRounds == 0)
            #expect(await pairingWireTypes(session.server) == [
                ClientPairPendingMessage.typeString, ClientPairInitMessage.typeString
            ])
        }
        try await session.client.cancelPairingWindow(window)
        await session.client.disconnect()
    }

    @Test("clearing held pending attempt discards its missed authorization wake")
    func clearedPendingCompletionDiscardsWake() async throws {
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        try await pairingWireBarrier(session)
        let gate = PairingRetryGate()
        await connection.setPairingInitRetryGate { await gate.wait() }
        try await activateStatic(session.server, waitForResponse: false)
        try #require(await waitUntil { await gate.entries == 1 })
        await session.transport.holdNextOutboundCompletion()
        await connection.setPairingInitRetryGate(nil)
        await gate.release()
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        let attempt = try #require(await connection.pairingAttemptID)
        let window = try await session.client.openPairingWindow()
        try #require(await waitUntil { await connection.pairingInitMissedReconcile == attempt })
        let cancelling = Task { try await session.client.cancelPairing(attemptID: attempt) }
        try #require(await waitUntil { await connection.pairingAttemptID == nil })
        #expect(await connection.pairingInitMissedReconcile == nil)
        await session.transport.releaseOutboundCompletion()
        try await cancelling.value
        _ = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        try await pairingWireBarrier(session)
        #expect(await session.server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).isEmpty)
        try await session.client.cancelPairingWindow(window)
        await session.client.disconnect()
    }

    @Test("unauthorized pending completion does not retry without a window transition")
    func pendingCompletionWithoutAuthorizationDoesNotStorm() async throws {
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        try await pairingWireBarrier(session)
        let gate = PairingRetryGate()
        await connection.setPairingInitRetryGate { await gate.wait() }
        try await activateStatic(session.server, waitForResponse: false)
        try #require(await waitUntil { await gate.entries == 1 })
        await session.transport.holdNextOutboundCompletion()
        await connection.setPairingInitRetryGate(nil)
        await gate.release()
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        try #require(await waitUntil { await session.transport.isOutboundCompletionHeld })
        await session.transport.releaseOutboundCompletion()
        try #require(await waitUntil { await connection.pairingInitRetryClaim == nil })
        try await pairingWireBarrier(session)
        try await pairingWireBarrier(session)
        #expect(await pairingWireTypes(session.server) == [ClientPairPendingMessage.typeString])
        #expect(await connection.pairingAttemptTask == nil)
        #expect(await connection.pairingWindowReservation == nil)
        #expect(await session.client.pairingWindow == nil)
        await session.client.disconnect()
    }

    @Test("queued init loses cancelled window and uses replacement at FIFO commitment")
    func queuedInitCancelReopen() async throws {
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        await session.transport.holdNextOutboundCompletion()
        let blocking = Task { try await connection.sendWrapped(ClientTimeMessage(payload: ClientTimePayload(clientTransmitted: -1))) }
        try #require(await waitUntil { await session.transport.isOutboundCompletionHeld })
        let oldWindow = try await session.client.openPairingWindow()
        try #require(await waitUntil { await connection.pairingWindowReservation != nil })
        let oldReservation = try #require(await connection.pairingWindowReservation)
        let runtime = await connection.pairingWindowRuntime
        #expect(!runtime.initAuthorization.isCommitted(oldReservation))
        #expect(await connection.pairingAttemptTask == nil)
        try await session.client.cancelPairingWindow(oldWindow)
        let newWindow = try await session.client.openPairingWindow()
        await session.transport.releaseOutboundCompletion()
        try await blocking.value
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        let replacement = try #require(await connection.pairingWindowReservation)
        #expect(replacement.window == newWindow)
        #expect(replacement != oldReservation)
        #expect(!runtime.initAuthorization.isCommitted(oldReservation))
        #expect(await connection.pairingAttemptTask != nil)
        #expect(await session.client.pairingWindow?.staticAttempts == 0)
        try await session.client.cancelPairingWindow(newWindow)
        let data = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        #expect(try JSONDecoder().decode(PairAbortMessage.self, from: data).payload.reason == .userCancelled)
        #expect(await pairingWireTypes(session.server) == [
            ClientPairPendingMessage.typeString, ClientPairInitMessage.typeString, PairAbortMessage.typeString
        ])
        #expect(await waitUntil { !runtime.initAuthorization.hasCommittedAttempts })
        #expect(await waitUntil { await session.client.pairingOutputHold == nil })
        #expect(await connection.pairingAttemptTask == nil)
        await session.client.disconnect()
    }

    @Test("competing retries cannot replace a committed reservation")
    func competingRetriesRetainReservation() async throws {
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        let gate = PairingRetryGate()
        await connection.setPairingInitRetryGate { await gate.wait() }
        await session.transport.holdNextOutboundCompletion()
        let window = try await session.client.openPairingWindow()
        try #require(await waitUntil { await gate.entries == 1 })
        let claim = try #require(await connection.pairingInitRetryClaim)
        await connection.setPairingInitRetryGate(nil)
        let completed = PairingRetryGate()
        let competitor = Task {
            await connection.retryWindowPairingInit()
            await completed.release()
        }
        #expect(await waitUntil { await completed.isReleased })
        #expect(await connection.pairingInitRetryClaim == claim)
        #expect(await connection.pairingWindowReservation == nil)
        await gate.release()
        try #require(await waitUntil { await session.transport.isOutboundCompletionHeld })
        let reservation = try #require(await connection.pairingWindowReservation)
        let runtime = await connection.pairingWindowRuntime
        await connection.retryWindowPairingInit()
        #expect(await connection.pairingWindowReservation == reservation)
        await session.transport.releaseOutboundCompletion()
        await competitor.value
        try await session.client.cancelPairingWindow(window)
        _ = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        #expect(await waitUntil { !runtime.initAuthorization.hasCommittedAttempts })
        #expect(await waitUntil { await session.client.pairingOutputHold == nil })
        #expect(await pairingWireTypes(session.server) == [
            ClientPairPendingMessage.typeString, ClientPairInitMessage.typeString, PairAbortMessage.typeString
        ])
        await session.client.disconnect()
    }

    @Test("operator can close a surviving window by its published identity")
    func cancelSurvivingWindowAfterTimeout() async throws {
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        let id = try #require(session.client.currentPairing?.id)
        try await session.client.openAuthorizedPairingWindowForTesting(for: id)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        await connection.pairingAttemptTimedOut(attemptID: connection.pairingAttemptID)
        #expect(await session.client.pairingWindow?.state == .open)
        let windowID = try #require(await session.client.pairingWindow?.id)
        try await session.client.cancelPairingWindow(windowID)
        #expect(await session.client.pairingWindow == nil)
        await session.client.disconnect()
    }

    @Test("side drop preserves the device window", arguments: [false, true])
    func pairingSideDropClearsWindow(primaryWindow: Bool) async throws {
        let session = try await makeStaticTestSession(primary: true)
        let side = try #require(session.client.pairingConnection)
        let owner = try #require(primaryWindow ? session.client.connection : side)
        if primaryWindow {
            await owner.admitCountedPairingAttemptForTesting()
        }
        let id = try #require(await owner.pairingAttemptID)
        try await session.client.openAuthorizedPairingWindowForTesting(for: id)
        let window = try #require(await session.client.pairingWindow)
        session.client.dropPairingConnection(side)
        #expect(await session.client.pairingWindow == window)
        #expect(session.client.connectionState == .connected)
        await session.client.disconnect()
    }

    @Test("valid auth on a fresh idle session closes silently")
    func freshIdleAuthClosesSilently() async throws {
        let fixture = try staticFixture()
        let session = try await makeStaticTestSession()
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerPairAuthMessage(
            payload: ServerPairAuthPayload(pakeMsg1: Base64URL.encode(dataFromHex(fixture.pakeMsg1)))
        )), encoding: .utf8)))
        #expect(await waitUntil { await MainActor.run { session.client.connectionState == .disconnected } })
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).isEmpty)
        #expect(await session.server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString).isEmpty)
        await session.client.disconnect()
    }

    @Test("window expiry leaves its active attempt running")
    func lifetimeExpiryPreservesActiveAttempt() async throws {
        let session = try await makeStaticTestSession(windowLifetime: .milliseconds(100))
        let connection = try #require(session.client.connection)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        let id = try #require(await connection.pairingAttemptID)
        try await session.client.openAuthorizedPairingWindowForTesting(for: id)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        #expect(await waitUntil { await session.client.pairingWindow == nil })
        #expect(await connection.pairingAttemptID == id)
        #expect(await connection.staticPairingAttempt?.cpace != nil)
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).isEmpty)
        await session.client.disconnect()
    }

    @Test("timeout and server cancellation preserve the connection window")
    func windowSurvivesTimeoutAndServerCancellation() async throws {
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        let reservedID = try #require(session.client.currentPairing?.id)
        try await session.client.openAuthorizedPairingWindowForTesting(for: reservedID)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        let firstID = try #require(await connection.pairingAttemptID)
        await connection.pairingAttemptTimedOut(attemptID: firstID)
        #expect(await session.client.pairingWindow?.state == .open)
        #expect(await session.client.pairingWindow != nil)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString, count: 2)
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerPairAbortMessage(
            payload: ServerPairAbortPayload(reason: PairAbortReason.userCancelled.rawValue)
        )), encoding: .utf8)))
        #expect(await waitUntil { await connection.staticPairingAttempt == nil })
        #expect(await session.client.pairingWindow?.state == .open)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString, count: 3)
        let currentID = try #require(await connection.pairingAttemptID)
        try await session.client.cancelPairing(attemptID: currentID)
        #expect(await session.client.pairingWindow?.state == .open)
        await session.client.disconnect()
    }

    @Test("supersession replaces CPace and pending PSK while preserving the window")
    func supersedingActivationStartsFreshAttempt() async throws {
        let fixture = try staticFixture()
        let session = try await makeStaticTestSession(
            pairingHandshakeHashOverride: dataFromHex(fixture.handshakeHash),
            pairingScalarBOverride: dataFromHex(fixture.scalarB)
        )
        let connection = try #require(session.client.connection)
        let reservedID = try #require(session.client.currentPairing?.id)
        try await session.client.openAuthorizedPairingWindowForTesting(for: reservedID)
        try await activateStatic(session.server)
        _ = try await staticServerTranscript(session)
        #expect(await connection.pendingPairingPsk != nil)
        _ = try await session.store.reserveDynamicPairingRound(limit: dynamicPairingRoundLimit)
        let budget = try await session.store.dynamicPairingRoundCount()
        let oldID = try #require(await connection.pairingAttemptID)
        let oldTask = try #require(await connection.pairingAttemptTask)
        try await activateStatic(session.server)
        let data = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString, count: 2)
        let message = try JSONDecoder().decode(ClientPairInitMessage.self, from: data)
        #expect(message.payload.pairingIndex == fixture.counter + 1)
        #expect(await connection.pairingAttemptID != oldID)
        #expect(oldTask.isCancelled)
        #expect(await connection.staticPairingAttempt?.sid == CPaceSessionIdentifier.make(
            handshakeHash: dataFromHex(fixture.handshakeHash), counter: fixture.counter + 1, round: 1
        ))
        #expect(await connection.staticPairingAttempt?.serverShare == nil)
        #expect(await connection.pendingPairingPsk == nil)
        #expect(await pairingRecords(session.store).isEmpty)
        #expect(try await session.store.dynamicPairingRoundCount() == budget)
        #expect(await session.client.pairingWindow?.state == .open)
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).isEmpty)
        #expect(session.client.connectionState == .connected)
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerActivateMessage(
            payload: ServerActivatePayload(activities: [], activeRoles: [])
        )), encoding: .utf8)))
        #expect(await waitUntil { await connection.staticPairingAttempt == nil })
        #expect(await session.client.pairingWindow?.state == .open)
        #expect(await connection.pairingAttemptID == nil)
        #expect(await waitUntil { await MainActor.run { session.client.currentPairing == nil } })
        #expect(await collectClientEvent(from: session.events) {
            if case let .pairingAttemptSuperseded(id) = $0 {
                return id == oldID
            }
            return false
        } != nil)
        await session.client.disconnect()
    }

    @Test("the fifth failed static confirmation exhausts the device window across disconnect")
    func fifthFailedConfirmationExhaustsWindow() async throws {
        let fixture = try staticFixture()
        let hash = dataFromHex(fixture.handshakeHash)
        let session = try await makeStaticTestSession(pairingHandshakeHashOverride: hash)
        let windowID = try await session.client.openPairingWindow()
        for index in 1 ... staticPairingAttemptLimit {
            try await activateStatic(session.server)
            _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString, count: index)
            let cpace = try CPace(role: .initiator, prs: Data(fixture.code.utf8), sid: CPaceSessionIdentifier.make(
                handshakeHash: hash, counter: UInt32(index), round: 1
            ))
            try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerPairAuthMessage(
                payload: ServerPairAuthPayload(pakeMsg1: Base64URL.encode(cpace.publicShare))
            )), encoding: .utf8)))
            _ = try await waitForStaticClientMessage(session.server, type: ClientPairAuthMessage.typeString, count: index)
            let authenticatedWindow = try #require(await session.client.pairingWindow)
            #expect(authenticatedWindow.staticAttempts == index)
            #expect(authenticatedWindow.state == (index < staticPairingAttemptLimit ? .open : .exhausted))
            try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerPairConfirmMessage(
                payload: ServerPairConfirmPayload(serverKc: Base64URL.encode(Data(repeating: 0, count: dataFromHex(fixture.serverKc).count)))
            )), encoding: .utf8)))
            _ = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString, count: index)
            let window = try #require(await session.client.pairingWindow)
            #expect(window.id == windowID)
            #expect(window.staticAttempts == index)
            #expect(window.state == (index < staticPairingAttemptLimit ? .open : .exhausted))
        }
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        #expect(await session.server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).count == staticPairingAttemptLimit)
        await session.client.disconnect()
        #expect(await session.client.pairingWindow?.id == windowID)
        #expect(await session.client.pairingWindow?.state == .exhausted)
    }

    @Test("the fifth static attempt exhausts the window on receipt and still confirms, finalizes and persists")
    func fifthAttemptCompletesAfterExhaustingWindow() async throws {
        let fixture = try staticFixture()
        let hash = dataFromHex(fixture.handshakeHash)
        let session = try await makeStaticTestSession(pairingHandshakeHashOverride: hash)
        _ = try await session.client.openPairingWindow()
        for index in 1 ... staticPairingAttemptLimit {
            try await activateStatic(session.server)
            _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString, count: index)
            let sid = CPaceSessionIdentifier.make(handshakeHash: hash, counter: UInt32(index), round: 1)
            let cpace = try CPace(role: .initiator, prs: Data(fixture.code.utf8), sid: sid)
            try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerPairAuthMessage(
                payload: ServerPairAuthPayload(pakeMsg1: Base64URL.encode(cpace.publicShare))
            )), encoding: .utf8)))
            let authData = try await waitForStaticClientMessage(session.server, type: ClientPairAuthMessage.typeString, count: index)
            var serverKc = Data(repeating: 0, count: dataFromHex(fixture.serverKc).count)
            if index == staticPairingAttemptLimit {
                #expect(await session.client.pairingWindow?.state == .exhausted)
                let clientAuth = try JSONDecoder().decode(ClientPairAuthMessage.self, from: authData)
                let clientShare = try #require(Base64URL.decode(clientAuth.payload.pakeMsg2, count: 32))
                let secrets = try cpace.derive(remoteShare: clientShare)
                serverKc = CPaceX25519.mcfTag(
                    isk: secrets.isk, sid: sid, share: cpace.publicShare, associatedData: CPaceX25519.defaultInitiatorAD
                )
            }
            try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerPairConfirmMessage(
                payload: ServerPairConfirmPayload(serverKc: Base64URL.encode(serverKc))
            )), encoding: .utf8)))
            if index < staticPairingAttemptLimit {
                _ = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString, count: index)
            }
        }
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairConfirmMessage.typeString)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairFinalizeMessage.typeString)
        #expect(await session.client.pairingWindow?.staticAttempts == staticPairingAttemptLimit)
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).count == staticPairingAttemptLimit - 1)
        try await session.server.sendJSON(#"{"type":"server/pair-finalize","payload":{}}"#)
        let serverID = await session.server.serverId
        #expect(await waitUntil { await pairingRecords(session.store).contains { $0.serverId == serverID } })
        #expect(await waitUntil { await session.client.pairingWindow == nil })
        await session.client.disconnect()
    }

    @Test("idle auth closes silently outside the client abort discard interval")
    func idleAuthAndAbortDiscard() async throws {
        let fixture = try staticFixture()
        let session = try await makeStaticTestSession()
        let connection = try #require(session.client.connection)
        let auth = ServerPairAuthMessage(payload: ServerPairAuthPayload(pakeMsg1: Base64URL.encode(dataFromHex(fixture.pakeMsg1))))
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        let id = try #require(await connection.pairingAttemptID)
        try await session.client.cancelPairing(attemptID: id)
        _ = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        #expect(await waitUntil { await connection.discardingPairingMessages })
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(auth), encoding: .utf8)))
        try await pairingWireBarrier(session)
        #expect(session.client.connectionState == .connected)
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).count == 1)
        #expect(await session.server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString).isEmpty)
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(ServerActivateMessage(
            payload: ServerActivatePayload(activities: [], activeRoles: [])
        )), encoding: .utf8)))
        #expect(await waitUntil { await !(connection.discardingPairingMessages) })
        try await session.server.sendJSON(#require(String(data: JSONEncoder().encode(auth), encoding: .utf8)))
        #expect(await waitUntil { await MainActor.run { session.client.connectionState == .disconnected } })
        #expect(await session.server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString).isEmpty)
        await session.client.disconnect()
    }

    @Test("static attempt is pending until the window opens, without starting its timeout")
    func staticAttemptWaitsForWindow() async throws {
        let session = try await makeStaticTestSession(attemptTimeout: .milliseconds(100))
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).isEmpty)
        #expect(await session.server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).isEmpty)
        let attemptID = try #require(session.client.currentPairing?.id)
        try await session.client.openAuthorizedPairingWindowForTesting(for: attemptID)
        let initData = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        let pairInit = try JSONDecoder().decode(ClientPairInitMessage.self, from: initData)
        #expect(pairInit.payload.commitB == nil)
        await session.client.disconnect()
    }

    @Test("a pre-opened window admits static activation directly")
    func preOpenedWindowSendsInitDirectly() async throws {
        let session = try await makeStaticTestSession()
        let attemptID = try #require(session.client.currentPairing?.id)
        try await session.client.openAuthorizedPairingWindowForTesting(for: attemptID)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        #expect(await session.server.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).isEmpty)
        await session.client.disconnect()
    }

    @Test("an expired window makes a later static activation pending")
    func expiredWindowGatesStaticActivation() async throws {
        let session = try await makeStaticTestSession(windowLifetime: .milliseconds(100))
        let attemptID = try #require(session.client.currentPairing?.id)
        try await session.client.openAuthorizedPairingWindowForTesting(for: attemptID)
        try await Task.sleep(for: .milliseconds(150))
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        #expect(await session.server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).isEmpty)
        await session.client.disconnect()
    }

    @Test("a rejected static activation cancels its attempt and allows a fresh activation")
    func rejectedStaticActivationCleansUpAttempt() async throws {
        let session = try await makeStaticTestSession()
        let attemptID = try #require(session.client.currentPairing?.id)
        try await session.client.openAuthorizedPairingWindowForTesting(for: attemptID)
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        let connection = try #require(await MainActor.run { session.client.connection })
        let attemptTask = try #require(await connection.pairingAttemptTask)
        #expect(!attemptTask.isCancelled)

        let runtime = try #require(await MainActor.run { session.client.pairingConfiguration?.runtime })
        let pairingPsk = await runtime.snapshot().pairingPsk
        try await runtime.update(PairingManagementConfiguration(
            pairingPsk: pairingPsk,
            pairingPskEnabled: false,
            unpairedAccessEnabled: true,
            staticPairingCodeEnabled: true,
            staticPairingCode: nil
        ))
        try await activateStatic(session.server)
        let firstAbort = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        #expect(try JSONDecoder().decode(PairAbortMessage.self, from: firstAbort).payload.reason == .methodNotSupported)
        #expect(attemptTask.isCancelled)
        #expect(await connection.pairingAttemptTask == nil)
        // Clean up even when the cancellation assertion fails.
        attemptTask.cancel()
        if case .timedOut = await observeTask(attemptTask, timeout: .seconds(2)) {
            Issue.record("cancelled pairing timer did not finish")
        }
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).count == 1)

        try await runtime.update(PairingManagementConfiguration(
            pairingPsk: pairingPsk,
            pairingPskEnabled: false,
            unpairedAccessEnabled: true,
            staticPairingCodeEnabled: true,
            staticPairingCode: "12345678"
        ))
        try await activateStatic(session.server)
        #expect(await waitUntil { await MainActor.run {
            guard let current = session.client.currentPairing else { return false }
            return current.id != attemptID && current.phase == .pending
        } })
        #expect(await session.client.pairingWindow?.state == .open)
        let refreshedInit = try await waitForStaticClientMessage(
            session.server,
            type: ClientPairInitMessage.typeString,
            count: 2
        )
        let refreshedPairInit = try JSONDecoder().decode(ClientPairInitMessage.self, from: refreshedInit)
        #expect(refreshedPairInit.payload.commitB == nil)
        let replacementTask = try #require(await connection.pairingAttemptTask)
        #expect(!replacementTask.isCancelled)
        #expect(await MainActor.run { session.client.connectionState == .connected })
        await session.client.disconnect()
    }
}

@MainActor
@Suite("Static pairing transcripts", .timeLimit(.minutes(1)))
struct StaticPairingTranscriptTests {
    @Test("static code validation uses exactly eight configured ASCII digits")
    func staticCodeValidation() async throws {
        let fixture = try staticFixture()
        #expect(fixture.code.utf8.count == 8)
        #expect(fixture.code.utf8.allSatisfy { (48 ... 57).contains($0) })
        let session = try await makeStaticTestSession()
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        let codeEvent = await collectClientEvent(from: session.events, timeout: .milliseconds(200)) {
            if case .pairingCodeChanged = $0 {
                return true
            }
            return false
        }
        #expect(codeEvent == nil)
        await session.client.disconnect()
    }

    @Test("parked static pairing succeeds after operator authorization")
    func parkedSideHappyPath() async throws {
        let fixture = try staticFixture()
        let session = try await makeStaticTestSession(
            primary: true,
            pairingHandshakeHashOverride: dataFromHex(fixture.handshakeHash),
            pairingScalarBOverride: dataFromHex(fixture.scalarB)
        )
        let deviceEvents = session.client.pairingEvents
        let windowEventsTask = Task { () -> [PairingDeviceEvent] in
            var events = [PairingDeviceEvent]()
            for await event in deviceEvents {
                if case let .windowChanged(window) = event {
                    guard window != nil || !events.isEmpty else { continue }
                    events.append(event)
                    if window == nil {
                        return events
                    }
                }
            }
            return events
        }
        _ = try await staticServerTranscript(session, operatorOpen: true)
        try await session.server.sendJSON(#"{"type":"server/pair-finalize","payload":{}}"#)
        let serverID = await session.server.serverId
        #expect(await waitUntil { await pairingRecords(session.store).contains { $0.serverId == serverID } })
        #expect(await waitUntil { await session.client.pairingWindow == nil })
        let windowEvents = await observeTask(windowEventsTask, timeout: .seconds(2))
        guard case let .completed(events) = windowEvents else {
            Issue.record("parked static pairing window did not emit open then nil")
            await session.client.disconnect()
            return
        }
        #expect(events.count == 3)
        guard case .windowChanged(.some) = events.first,
              case let .windowChanged(.some(counted)) = events.dropFirst().first,
              counted.staticAttempts == 1,
              case .windowChanged(nil) = events.last else {
            Issue.record("parked static pairing window did not emit open then nil")
            await session.client.disconnect()
            return
        }
        #expect(await session.client.pairingWindow == nil)
        await session.client.disconnect()
    }

    @Test("static transcript sends fixture-exact CPace bytes and wrapped finalize shape")
    func messageShape() async throws {
        let fixture = try staticFixture()
        let session = try await makeStaticTestSession(
            pairingHandshakeHashOverride: dataFromHex(fixture.handshakeHash),
            pairingScalarBOverride: dataFromHex(fixture.scalarB)
        )
        _ = try await session.store.reserveDynamicPairingRound(limit: dynamicPairingRoundLimit)
        _ = try await session.store.reserveDynamicPairingRound(limit: dynamicPairingRoundLimit)
        let priorDynamicCount = try await session.store.dynamicPairingRoundCount()
        try await activateStatic(session.server)
        let (confirmData, finalizeData) = try await staticServerTranscript(session, operatorOpen: true)
        #expect(try await session.store.dynamicPairingRoundCount() == priorDynamicCount)
        #expect(await session.client.pairingWindow != nil)
        let confirm = try JSONDecoder().decode(ClientPairConfirmMessage.self, from: confirmData)
        let finalize = try JSONDecoder().decode(ClientPairFinalizeMessage.self, from: finalizeData)
        #expect(confirm.payload.clientKc == Base64URL.encode(dataFromHex(fixture.clientKc)))
        #expect(confirm.payload.wrappedNonceB == nil)
        #expect(finalize.payload.longTermPsk.isEmpty)
        let wrapped = try #require(finalize.payload.wrappedPsk)
        #expect(wrapped.count == Base64URL.encode(dataFromHex(fixture.wrappedPsk)).count)
        #expect(Base64URL.decode(wrapped, count: 48) != nil)
        #expect(await pairingRecords(session.store).filter { $0.serverId != nil }.isEmpty)
        let types = await pairingTypes(session.server).filter {
            $0 == ClientPairInitMessage.typeString || $0 == ClientPairAuthMessage.typeString
                || $0 == ClientPairConfirmMessage.typeString || $0 == ClientPairFinalizeMessage.typeString
        }
        #expect(types == [
            ClientPairInitMessage.typeString,
            ClientPairAuthMessage.typeString,
            ClientPairConfirmMessage.typeString,
            ClientPairFinalizeMessage.typeString
        ])
        try await session.server.sendJSON(#"{"type":"server/pair-finalize","payload":{}}"#)
        #expect(await waitUntil {
            let records = await pairingRecords(session.store)
            let serverId = await session.server.serverId
            return records.contains { $0.serverId == serverId }
        })
        #expect(await waitUntil { await session.client.pairingWindow == nil })
        await session.client.disconnect()
    }

    @Test("attempt-free device window authorizes actual encrypted static init")
    func deviceWindowAuthorizesStaticInit() async throws {
        let session = try await makeStaticTestSession()
        try await activateStatic(session.server)
        #expect(await session.server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).isEmpty)
        let window = try await session.client.openPairingWindow()
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        let connection = try #require(session.client.connection)
        #expect(await connection.admissionSnapshot().isPairingAttempt)
        try await session.client.cancelPairingWindow(window)
        await session.client.disconnect()
    }

    @Test("reserved PSK candidate never reaches wrapped finalize or storage")
    func reservedPSKCandidateNeverReachesFinalizeOrStore() async throws {
        let fixture = try staticFixture()
        let session = try await makeStaticTestSession(
            pairingHandshakeHashOverride: dataFromHex(fixture.handshakeHash),
            pairingScalarBOverride: dataFromHex(fixture.scalarB)
        )
        let accepted = Psk.generate()
        let candidates = OSAllocatedUnfairLock(initialState: [Psk.sentinel, accepted])
        let connection = try #require(session.client.connection)
        await connection.setPairingPskCandidateGenerator {
            candidates.withLock { $0.isEmpty ? accepted : $0.removeFirst() }
        }
        try await activateStatic(session.server)
        let (_, finalizeData) = try await staticServerTranscript(session, operatorOpen: true)
        let finalize = try JSONDecoder().decode(ClientPairFinalizeMessage.self, from: finalizeData)
        let wrapped = try #require(finalize.payload.wrappedPsk)
        let ciphertext = try #require(Base64URL.decode(wrapped, count: PairingWrap.ciphertextLength))
        let plaintext = try PairingWrap.unwrap(
            ciphertext: ciphertext,
            label: Data("sendspin-pair-psk-wrap-v1".utf8),
            sid: dataFromHex(fixture.sid),
            isk: dataFromHex(fixture.isk),
            suite: .chaChaPoly
        )
        #expect(plaintext == accepted.bytes)
        #expect(candidates.withLock { $0.isEmpty })
        try await session.server.sendJSON(#"{"type":"server/pair-finalize","payload":{}}"#)
        #expect(await waitUntil { await pairingRecords(session.store).contains { $0.psk == accepted } })
        #expect(await pairingRecords(session.store).allSatisfy { $0.psk != .sentinel })
        await session.client.disconnect()
    }

    @Test("static confirmation mismatch does not touch dynamic counter")
    func mismatchDoesNotTouchDynamicCounter() async throws {
        let store = InMemoryPairingRecordStore()
        let fixture = try staticFixture()
        let handshakeHash = dataFromHex(fixture.handshakeHash)
        let scalarB = dataFromHex(fixture.scalarB)
        let session = try await makeStaticTestSession(
            store: store,
            pairingHandshakeHashOverride: handshakeHash,
            pairingScalarBOverride: scalarB
        )
        try await activateStatic(session.server)
        let attemptID = try #require(session.client.currentPairing?.id)
        try await session.client.openAuthorizedPairingWindowForTesting(for: attemptID)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        let cpace = try CPace(
            role: .initiator,
            prs: Data(fixture.code.utf8),
            sid: dataFromHex(fixture.sid),
            scalarOverride: dataFromHex(fixture.scalarA)
        )
        let auth = ServerPairAuthMessage(
            payload: ServerPairAuthPayload(pakeMsg1: Base64URL.encode(cpace.publicShare))
        )
        let authData = try JSONEncoder().encode(auth)
        guard let authText = String(data: authData, encoding: .utf8) else {
            throw StaticTestError.missingMessage("server/pair-auth")
        }
        try await session.server.sendJSON(authText)
        let clientAuth = try await waitForStaticClientMessage(session.server, type: ClientPairAuthMessage.typeString)
        let clientAuthMessage = try JSONDecoder().decode(ClientPairAuthMessage.self, from: clientAuth)
        let clientShare = try #require(Base64URL.decode(clientAuthMessage.payload.pakeMsg2, count: 32))
        _ = try cpace.derive(remoteShare: clientShare)
        var wrong = dataFromHex(fixture.serverKc)
        wrong[wrong.startIndex] ^= 1
        let confirm = ServerPairConfirmMessage(
            payload: ServerPairConfirmPayload(serverKc: Base64URL.encode(wrong))
        )
        let confirmData = try JSONEncoder().encode(confirm)
        guard let confirmText = String(data: confirmData, encoding: .utf8) else {
            throw StaticTestError.missingMessage("server/pair-confirm")
        }
        try await session.server.sendJSON(confirmText)
        let abortData = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        let abort = try JSONDecoder().decode(PairAbortMessage.self, from: abortData)
        #expect(abort.payload.reason == .pairingCodeMismatch)
        #expect(try await store.dynamicPairingRoundCount() == 0)
        #expect(await pairingRecords(store).allSatisfy { $0.serverId == nil })
        #expect(await MainActor.run { session.client.connectionState == .connected })
        await session.client.disconnect()
    }
}

@MainActor
@Suite("Static pairing protocol errors", .timeLimit(.minutes(1)))
struct StaticPairingProtocolErrorTests {
    @Test("static activation with a format aborts as unsupported and keeps connection open")
    func staticFormatAbortsWithoutClosing() async throws {
        let session = try await makeStaticTestSession()
        let activation = ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.pairing],
            activeRoles: [],
            pairing: PairingDirective(method: PairMethod.staticPairingCode, format: "digits")
        ))
        let data = try JSONEncoder().encode(activation)
        let text = try #require(String(data: data, encoding: .utf8))
        try await session.server.sendJSON(text)
        let abortData = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        #expect(try JSONDecoder().decode(PairAbortMessage.self, from: abortData).payload.reason == .methodNotSupported)
        #expect(await !session.server.disconnectCalled)
        #expect(await MainActor.run { session.client.connectionState == .connected })
        await session.client.disconnect()
    }

    @Test("server pair-init during static attempt silently closes")
    func serverPairInitClosesSilently() async throws {
        let session = try await makeStaticTestSession()
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        let attemptID = try #require(session.client.currentPairing?.id)
        try await session.client.openAuthorizedPairingWindowForTesting(for: attemptID)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        try await session.server.sendJSON(#"{"type":"server/pair-init","payload":{"nonce_A":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}}"#)
        #expect(await waitUntil { await session.server.disconnectCalled })
        #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).isEmpty)
        #expect(await pairingRecords(session.store).allSatisfy { $0.serverId == nil })
        #expect(try await session.store.dynamicPairingRoundCount() == 0)
        await session.client.disconnect()
    }

    @Test("malformed and low-order static shares silently close")
    func malformedAndLowOrderSharesCloseSilently() async throws {
        for share in ["AA", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"] {
            let session = try await makeStaticTestSession()
            try await activateStatic(session.server)
            let attemptID = try #require(session.client.currentPairing?.id)
            try await session.client.openAuthorizedPairingWindowForTesting(for: attemptID)
            _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
            try await session.server.sendJSON(#"{"type":"server/pair-auth","payload":{"pake_msg_1":"\#(share)"}}"#)
            #expect(await waitUntil { await session.server.disconnectCalled })
            #expect(await session.server.clientJSONMessages(ofType: PairAbortMessage.typeString).isEmpty)
            #expect(await pairingRecords(session.store).allSatisfy { $0.serverId == nil })
            #expect(try await session.store.dynamicPairingRoundCount() == 0)
            await session.client.disconnect()
        }
    }
}

@MainActor
@Suite("Static pairing cancellation", .timeLimit(.minutes(1)))
struct PairingCancellationTests {
    @Test("cancelling static activate discards state without changing counter")
    func cancellingActivateDiscardsState() async throws {
        let session = try await makeStaticTestSession()
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        try await session.server.sendJSON(#"{"type":"server/activate","payload":{"activities":[],"active_roles":[]}}"#)
        #expect(try await session.store.dynamicPairingRoundCount() == 0)
        #expect(await pairingRecords(session.store).allSatisfy { $0.serverId == nil })
        await session.client.disconnect()
    }

    @Test("server user cancellation surfaces attempt-ended")
    func serverAbortUserCancelledSurfaces() async throws {
        let session = try await makeStaticTestSession()
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        try await session.server.sendJSON(#"{"type":"pair/abort","payload":{"reason":"user_cancelled"}}"#)
        #expect(await collectClientEvent(from: session.events) {
            if case let .pairingAttemptEnded(snapshot) = $0, snapshot.phase == .ended(PairAbortReason.userCancelled.rawValue) {
                return true
            }
            return false
        } != nil)
        #expect(try await session.store.dynamicPairingRoundCount() == 0)
        await session.client.disconnect()
    }

    @Test("static attempt timeout sends attempt_timeout")
    func attemptTimeout() async throws {
        let session = try await makeStaticTestSession(attemptTimeout: .milliseconds(100))
        await session.server.transport.setHonorCancellationSends(true)
        try await activateStatic(session.server)
        let attemptID = try #require(session.client.currentPairing?.id)
        try await session.client.openAuthorizedPairingWindowForTesting(for: attemptID)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairInitMessage.typeString)
        let abortData = try await waitForStaticClientMessage(session.server, type: PairAbortMessage.typeString)
        let abort = try JSONDecoder().decode(PairAbortMessage.self, from: abortData)
        #expect(abort.payload.reason == .attemptTimeout)
        #expect(try await session.store.dynamicPairingRoundCount() == 0)
        #expect(await pairingRecords(session.store).allSatisfy { $0.serverId == nil })
        await session.client.disconnect()
    }
}

@MainActor
@Suite("Pairing index sequence", .timeLimit(.minutes(1)))
struct PairingIndexSequenceTests {
    @Test("successive static activations carry increasing pairing indexes")
    func successiveStaticActivationsCarryIncreasingIndexes() async throws {
        let fixture = try staticFixture()
        let session = try await makeStaticTestSession(
            pairingHandshakeHashOverride: dataFromHex(fixture.handshakeHash),
            pairingScalarBOverride: dataFromHex(fixture.scalarB)
        )
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        let pendingMessages = await session.server.clientJSONMessages(ofType: ClientPairPendingMessage.typeString)
        let firstPendingData = try #require(pendingMessages.last)
        let firstPending = try JSONDecoder().decode(ClientPairPendingMessage.self, from: firstPendingData)
        #expect(firstPending.payload.pairingIndex == fixture.counter)
        try await session.server.sendJSON(#"{"type":"pair/abort","payload":{"reason":"user_cancelled"}}"#)
        try await activateStatic(session.server)
        let secondPendingData = try await waitForStaticClientMessage(
            session.server,
            type: ClientPairPendingMessage.typeString,
            count: 2
        )
        let secondPending = try JSONDecoder().decode(ClientPairPendingMessage.self, from: secondPendingData)
        #expect(secondPending.payload.pairingIndex == fixture.counter + 1)
        await session.client.disconnect()
    }

    @Test("static pairing index resets after a Noise re-handshake")
    func staticIndexResetsAfterRehandshake() async throws {
        let fixture = try staticFixture()
        let session = try await makeStaticTestSession(
            pairingHandshakeHashOverride: dataFromHex(fixture.handshakeHash),
            pairingScalarBOverride: dataFromHex(fixture.scalarB)
        )
        try await activateStatic(session.server)
        _ = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString)
        try await session.server.sendJSON(#"{"type":"pair/abort","payload":{"reason":"user_cancelled"}}"#)
        try await session.server.beginRehandshake(to: .sentinel)
        #expect(await waitUntil { await session.server.rehandshakeComplete })
        try await activateStatic(session.server)
        let pendingData = try await waitForStaticClientMessage(session.server, type: ClientPairPendingMessage.typeString, count: 2)
        let pending = try JSONDecoder().decode(ClientPairPendingMessage.self, from: pendingData)
        #expect(pending.payload.pairingIndex == fixture.counter)
        await session.client.disconnect()
    }
}

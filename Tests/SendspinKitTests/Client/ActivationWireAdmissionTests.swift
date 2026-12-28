import Foundation
@testable import SendspinKit
import Testing

@MainActor
@Suite("Activation admission on the wire", .timeLimit(.minutes(1)))
struct ActivationWireAdmissionTests {
    @Test("an activation rejected during the handshake still counts toward the admitted attempt's index")
    func rejectedInitialActivationCountsTowardHandoffIndex() async throws {
        let pairingPsk = Psk.generate()
        let client = try SendspinClient(
            identity: .generate(),
            name: "Handoff Index Client",
            roles: [],
            pairing: PairingConfiguration(
                pairingPsk: pairingPsk,
                store: InMemoryPairingRecordStore(pairingPsk: pairingPsk),
                enabled: false,
                staticPairingCode: "12345678",
                staticPairingCodeEnabled: true
            ),
            audioOutputCapabilityProvider: makeInertAudioOutputCapabilityProvider(),
            audioOutputFactory: { _, _ in NoOpAudioOutput() }
        )
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        async let accepted: Void = client.acceptConnection(transport)
        try await server.beginAdmission()
        try await server.sendJSON(pairingActivation(method: "unsupported_method"))
        try #require(await waitUntil { await server.clientJSONMessages(ofType: PairAbortMessage.typeString).count == 1 })
        try await server.sendJSON(pairingActivation(method: PairMethod.staticPairingCode))
        try await accepted

        let abortData = try #require(await server.clientJSONMessages(ofType: PairAbortMessage.typeString).first)
        let rejectedIndex = try JSONDecoder().decode(PairAbortMessage.self, from: abortData).payload.pairingIndex
        let firstActivationIndex: UInt32 = 1
        #expect(rejectedIndex == firstActivationIndex)
        try #require(await waitUntil { await server.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).count == 1 })
        let pendingData = try #require(await server.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).first)
        #expect(try JSONDecoder().decode(ClientPairPendingMessage.self, from: pendingData).payload.pairingIndex == rejectedIndex + 1)

        try await client.openAuthorizedPairingWindowForTesting()
        try #require(await waitUntil { await server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).count == 1 })
        let initData = try #require(await server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).first)
        #expect(try JSONDecoder().decode(ClientPairInitMessage.self, from: initData).payload.pairingIndex == rejectedIndex + 1)
        await client.disconnect()
    }

    @Test("an initial activation naming a valid role the client did not list is unauthorized")
    func initialUnlistedRoleIsUnauthorized() async throws {
        let client = try makeTestClient(roles: [.playerV1])
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        let accepting = Task { try await client.acceptConnection(transport) }
        try await server.beginAdmission()
        try await server.sendActivation(activities: [.playback], activeRoles: [.playerV1, .metadataV1])
        await #expect(throws: (any Error).self) { try await accepting.value }
        try await expectUnauthorizedGoodbye(server: server, transport: transport)
        #expect(client.connection == nil)
        await client.disconnect()
    }

    @Test("a live activation naming a valid role the client did not list is unauthorized")
    func liveUnlistedRoleIsUnauthorized() async throws {
        let fixture = try await makeEstablishedConnection(roles: [.playerV1])
        try await fixture.server.sendActivation(activities: [.playback], activeRoles: [.playerV1, .metadataV1])
        try await expectUnauthorizedGoodbye(server: fixture.server, transport: fixture.transport)
        await fixture.connection.shutdown()
    }

    private func expectUnauthorizedGoodbye(server: MockNoiseServer, transport: MockTransport) async throws {
        try #require(await waitUntil { await transport.disconnectCalled })
        try #require(await waitUntil { await server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString).count == 1 })
        let goodbyeData = try #require(await server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString).first)
        #expect(try JSONDecoder().decode(ClientGoodbyeMessage.self, from: goodbyeData).payload.reason == .unauthorized)
        #expect(await server.clientJSONMessages(ofType: PairAbortMessage.typeString).isEmpty)
    }

    private func pairingActivation(method: String) throws -> String {
        let message = ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.pairing], activeRoles: [], pairing: PairingDirective(method: method)
        ))
        return try #require(String(data: JSONEncoder().encode(message), encoding: .utf8))
    }
}

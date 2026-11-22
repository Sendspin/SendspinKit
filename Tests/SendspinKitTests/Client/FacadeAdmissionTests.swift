import Foundation
@testable import SendspinKit
import Testing

@MainActor
@Suite("Facade every-activation admission")
struct FacadeAdmissionTests {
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

import Foundation
@testable import SendspinKit
import Testing

@Suite("Pairing attempt index and round accounting", .timeLimit(.minutes(1)))
struct PairingAttemptIndexTests {
    enum AttemptEnd: CaseIterable { case cancel, timeout }

    @Test("a preallocated attempt aborts with its own index while a later activation is suspended", arguments: AttemptEnd.allCases)
    func preallocatedAttemptAbortKeepsItsIndex(_ end: AttemptEnd) async throws {
        let coordinator = SessionAdmissionCoordinator()
        let gate = ConnectionActivationGate()
        let fixture = try await makeEstablishedConnection(
            admissionCoordinator: coordinator, activities: [], activeRoles: [],
            pairingConfigurationRuntime: staticRuntime(), activationGate: gate, roles: []
        )
        let connection = fixture.connection
        try #require(await waitUntil { coordinator.contains(id: connection.admissionID) })
        let preallocated = try #require(await connection.pairingAttemptID)
        var proposals = gate.requests.makeAsyncIterator()

        try await fixture.server.sendJSON(activation(method: PairMethod.staticPairingCode))
        let first = try #require(await proposals.next())
        gate.resolve(first.token, verdict: .admit)
        let firstPending = try await pending(fixture.server, count: 1)
        #expect(await connection.pairingAttemptID == preallocated)
        #expect(await connection.pairingActivateCounter == firstPending.pairingIndex)

        try await fixture.server.sendJSON(activation(method: PairMethod.staticPairingCode))
        let second = try #require(await proposals.next())
        #expect(await connection.pairingActivateCounter == firstPending.pairingIndex + 1)
        switch end {
        case .cancel:
            try await connection.cancelPairing(attemptID: preallocated)
        case .timeout:
            await connection.pairingAttemptTimedOut(attemptID: preallocated)
        }
        try #require(await waitUntil { await fixture.server.clientJSONMessages(ofType: PairAbortMessage.typeString).count == 1 })
        let abortData = try #require(await fixture.server.clientJSONMessages(ofType: PairAbortMessage.typeString).first)
        let abort = try JSONDecoder().decode(PairAbortMessage.self, from: abortData).payload
        #expect(abort.pairingIndex == firstPending.pairingIndex)
        #expect(abort.reason == (end == .cancel ? .userCancelled : .attemptTimeout))

        gate.resolve(second.token, verdict: .admit)
        let secondPending = try await pending(fixture.server, count: 2)
        #expect(secondPending.pairingIndex == firstPending.pairingIndex + 1)
        await connection.shutdown()
    }

    @Test("server/pair-init counts its round with no host consuming the code")
    func pairInitCountsRoundWithoutDelivery() async throws {
        let fixture = try await makeEstablishedConnection(
            activities: [], activeRoles: [], pairingStore: InMemoryPairingRecordStore(),
            pairingConfigurationRuntime: dynamicRuntime(), roles: []
        )
        let connection = fixture.connection
        let window = await connection.pairingWindowRuntime
        try await window.setDynamicOffered(true)
        try await fixture.server.sendJSON(activation(
            method: PairMethod.dynamicPairingCode, format: PairingCodeFormat.digits.rawValue
        ))
        _ = try await pending(fixture.server, count: 1)
        let attempt = try #require(await connection.pairingAttemptID)
        try await connection.openAuthorizedPairingWindowForTesting(attemptID: attempt)
        try #require(await waitUntil { await fixture.server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).count == 1 })
        #expect(await window.window?.dynamicRounds == 0)

        // No facade drains this connection, so the round's code is never delivered to a host.
        let pairInit = ServerPairInitMessage(payload: ServerPairInitPayload(nonceA: Base64URL.encode(Psk.generate().bytes)))
        try await fixture.server.sendJSON(#require(String(data: JSONEncoder().encode(pairInit), encoding: .utf8)))
        #expect(await waitUntil { await window.window?.dynamicRounds == 1 })
        #expect(await window.window?.state == .open)
        await connection.shutdown()
    }

    private func pending(_ server: MockNoiseServer, count: Int) async throws -> ClientPairPendingPayload {
        try #require(await waitUntil { await server.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).count == count })
        let data = try #require(await server.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).last)
        return try JSONDecoder().decode(ClientPairPendingMessage.self, from: data).payload
    }

    private func staticRuntime() -> PairingConfigurationRuntime {
        PairingConfigurationRuntime(configuration: PairingManagementConfiguration(
            pairingPsk: .generate(), pairingPskEnabled: true, unpairedAccessEnabled: true,
            presentation: .staticCode, staticPairingCode: "12345678"
        ))
    }

    private func dynamicRuntime() -> PairingConfigurationRuntime {
        PairingConfigurationRuntime(configuration: PairingManagementConfiguration(
            pairingPsk: .generate(), pairingPskEnabled: true, unpairedAccessEnabled: true, presentation: .display
        ))
    }

    private func activation(method: String, format: String? = nil) throws -> String {
        let message = ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.pairing], activeRoles: [], pairing: PairingDirective(method: method, format: format)
        ))
        return try #require(String(data: JSONEncoder().encode(message), encoding: .utf8))
    }
}

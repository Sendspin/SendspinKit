import Foundation
@testable import SendspinKit
import Testing

private actor ActivationDeadlineWaits {
    let first = AdmissionSuspensionGate()
    let second = AdmissionSuspensionGate()
    private var count = 0

    func sleep(_ duration: Duration) async throws {
        count += 1
        if count == 1 {
            try await first.sleep(duration)
        } else {
            try await second.sleep(duration)
        }
    }
}

@MainActor
@Suite("Pairing provisional activation deadline")
struct PairingAdmissionDeadlineTests {
    @Test func rejectedPairingRetainsAbsoluteDeadline() async throws {
        let client = try makeTestClient(handshakeTimeout: HandshakeDriver.firstActivationTimeout * 2)
        let waits = ActivationDeadlineWaits()
        client.activationSleep = { try await waits.sleep($0) }
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        let accepting = Task { try await client.acceptConnection(transport) }
        try await server.beginAdmission()
        try #require(await waitUntil { await waits.first.entered })
        let firstDuration = try #require(await waits.first.requestedDuration)
        let elapsedFloor: Duration = .milliseconds(50)
        try await Task.sleep(for: elapsedFloor)
        let activation = ServerActivateMessage(payload: ServerActivatePayload(
            activities: [.pairing], activeRoles: [],
            pairing: PairingDirective(method: "unsupported_method")
        ))
        try await server.sendJSON(#require(String(data: JSONEncoder().encode(activation), encoding: .utf8)))
        try #require(await waitUntil { await waits.second.entered })
        let secondDuration = try #require(await waits.second.requestedDuration)
        // A deadline restarted for each activation would leave both waits equal to within scheduling noise.
        #expect(firstDuration - secondDuration >= elapsedFloor)
        #expect(secondDuration <= HandshakeDriver.firstActivationTimeout)
        let abortData = try #require(await server.clientJSONMessages(ofType: PairAbortMessage.typeString).first)
        let abort = try JSONDecoder().decode(PairAbortMessage.self, from: abortData)
        #expect(abort.payload.reason == .methodNotSupported)
        #expect(abort.payload.pairingIndex == 1)
        await waits.second.release()
        do { try await accepting.value } catch {
            #expect(error as? HandshakeError == .timeout || error as? HandshakeError == .transportClosed)
        }
        #expect(await transport.disconnectCalled)
        #expect(client.connection == nil)
        await client.disconnect()
    }
}

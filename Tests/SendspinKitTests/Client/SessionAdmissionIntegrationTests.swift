import Foundation
@testable import SendspinKit
import Testing

@MainActor
@Suite("Connection admission coordinator integration")
struct SessionAdmissionIntegrationTests {
    @Test("Encrypted later playback escalation displaces only the conflicting holder")
    func encryptedLaterEscalation() async throws {
        let coordinator = SessionAdmissionCoordinator()
        let incumbent = try await makeEstablishedConnection(admissionCoordinator: coordinator, activeRoles: [], roles: [])
        try #require(await waitUntil { coordinator.contains(id: incumbent.connection.admissionID) })
        let candidate = try await makeEstablishedConnection(admissionCoordinator: coordinator, activities: [], activeRoles: [], roles: [])
        try #require(await waitUntil { coordinator.contains(id: candidate.connection.admissionID) })
        try await candidate.server.sendJSON(activation([.playback]))
        try #require(await waitUntil { await incumbent.transport.disconnectCalled })
        #expect(await waitUntil { await candidate.connection.activities == [.playback] })
        #expect(coordinator.contains(id: candidate.connection.admissionID))
        #expect(!coordinator.contains(id: incumbent.connection.admissionID))
        let goodbyes = await incumbent.server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString)
        #expect(try JSONDecoder().decode(ClientGoodbyeMessage.self, from: #require(goodbyes.last)).payload.reason == .anotherServer)
        await incumbent.connection.shutdown()
        await candidate.connection.shutdown()
    }

    @Test("Rejected later pairing activation preserves the combined incumbent")
    func rejectionPreservesIncumbent() async throws {
        let coordinator = SessionAdmissionCoordinator()
        let incumbent = try await makeEstablishedConnection(
            admissionCoordinator: coordinator, activities: [.playback, .pairing], activeRoles: [], roles: []
        )
        try #require(await waitUntil { coordinator.contains(id: incumbent.connection.admissionID) })
        let candidate = try await makeEstablishedConnection(
            admissionCoordinator: coordinator, activities: [], activeRoles: [],
            pairingConfigurationRuntime: runtime(), roles: []
        )
        try #require(await waitUntil { coordinator.contains(id: candidate.connection.admissionID) })
        try await candidate.server.sendJSON(activation([.pairing], pairing: true))
        try #require(await waitUntil { await candidate.transport.disconnectCalled })
        #expect(coordinator.contains(id: incumbent.connection.admissionID))
        #expect(await incumbent.transport.disconnectCalled == false)
        #expect(await incumbent.connection.activities == [.playback, .pairing])
        let aborts = await candidate.server.clientJSONMessages(ofType: PairAbortMessage.typeString)
        let abort = try JSONDecoder().decode(PairAbortMessage.self, from: #require(aborts.last)).payload
        #expect(abort.reason == .concurrentAttempt)
        let rejectedActivationIndex: UInt32 = 1
        #expect(abort.pairingIndex == rejectedActivationIndex)
        await incumbent.connection.shutdown()
        await candidate.connection.shutdown()
    }

    @Test("A provisional connection from its own server displaces a protected pairing holder with goodbye, not abort")
    func sameServerReplacesProtectedHolder() async throws {
        let coordinator = SessionAdmissionCoordinator()
        let holder = try await makeEstablishedConnection(
            admissionCoordinator: coordinator, activities: [], activeRoles: [],
            pairingConfigurationRuntime: runtime(), roles: []
        )
        try #require(await waitUntil { coordinator.contains(id: holder.connection.admissionID) })
        try await holder.server.sendJSON(activation([.pairing], pairing: true))
        try #require(await waitUntil { await holder.connection.pairingAttemptSnapshot() != nil })
        let attempt = try #require(await holder.connection.pairingAttemptSnapshot()?.id)
        try await holder.connection.openAuthorizedPairingWindowForTesting(attemptID: attempt)
        try #require(await waitUntil { await holder.connection.admissionSnapshot().isPairingAttempt })
        #expect(coordinator.admit(id: UUID(), serverId: "another-server", activities: [.pairing]) == .reject)

        let holderServerId = await holder.connection.admissionSnapshot().serverId
        let displaced: Set<UUID> = [holder.connection.admissionID]
        #expect(coordinator.admit(id: UUID(), serverId: holderServerId, activities: []) == .admit(displacing: displaced))
        await coordinator.disconnectRetired(displaced)
        try #require(await waitUntil { await holder.server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString).count == 1 })
        let goodbyes = await holder.server.clientJSONMessages(ofType: ClientGoodbyeMessage.typeString)
        #expect(try JSONDecoder().decode(ClientGoodbyeMessage.self, from: #require(goodbyes.last)).payload.reason == .anotherServer)
        #expect(await holder.server.clientJSONMessages(ofType: PairAbortMessage.typeString).isEmpty)
        try #require(await waitUntil { await holder.transport.disconnectCalled })
        await holder.connection.shutdown()
    }

    @Test("Pending static pairing is displaceable but sent init protects the holder", arguments: [false, true])
    func pendingVersusStarted(protect: Bool) async throws {
        let coordinator = SessionAdmissionCoordinator()
        let holder = try await makeEstablishedConnection(
            admissionCoordinator: coordinator, activities: [], activeRoles: [],
            pairingConfigurationRuntime: runtime(), roles: []
        )
        try #require(await waitUntil { coordinator.contains(id: holder.connection.admissionID) })
        try await holder.server.sendJSON(activation([.pairing], pairing: true))
        try #require(await waitUntil { await holder.server.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).count == 1 })
        #expect(await holder.connection.admissionSnapshot().isPairingAttempt == false)
        if protect {
            let id = try #require(await holder.connection.pairingAttemptSnapshot()?.id)
            try await holder.connection.openAuthorizedPairingWindowForTesting(attemptID: id)
            try #require(await waitUntil { await holder.server.clientJSONMessages(ofType: ClientPairInitMessage.typeString).count == 1 })
            #expect(await holder.connection.admissionSnapshot().isPairingAttempt)
        }
        let candidate = try await makeEstablishedConnection(
            admissionCoordinator: coordinator, activities: [], activeRoles: [],
            pairingConfigurationRuntime: runtime(), roles: []
        )
        try #require(await waitUntil { coordinator.contains(id: candidate.connection.admissionID) })
        try await candidate.server.sendJSON(activation([.playback, .pairing], pairing: true))
        if protect {
            try #require(await waitUntil { await candidate.transport.disconnectCalled })
            #expect(await holder.transport.disconnectCalled == false)
            #expect(coordinator.contains(id: holder.connection.admissionID))
        } else {
            try #require(await waitUntil { await holder.transport.disconnectCalled })
            #expect(coordinator.contains(id: candidate.connection.admissionID))
        }
        await holder.connection.shutdown()
        await candidate.connection.shutdown()
    }

    @Test("Losing protected second conflict never displaces playback")
    func noPartialDisplacement() async throws {
        let coordinator = SessionAdmissionCoordinator()
        let playback = try await makeEstablishedConnection(admissionCoordinator: coordinator, activeRoles: [], roles: [])
        try #require(await waitUntil { coordinator.contains(id: playback.connection.admissionID) })
        let pairing = try await makeEstablishedConnection(
            admissionCoordinator: coordinator, activities: [], activeRoles: [],
            pairingConfigurationRuntime: runtime(), roles: []
        )
        try #require(await waitUntil { coordinator.contains(id: pairing.connection.admissionID) })
        try await pairing.server.sendJSON(activation([.pairing], pairing: true))
        try #require(await waitUntil { await pairing.connection.pairingAttemptSnapshot() != nil })
        let attempt = try #require(await pairing.connection.pairingAttemptSnapshot()?.id)
        try await pairing.connection.openAuthorizedPairingWindowForTesting(attemptID: attempt)
        try #require(await waitUntil { await pairing.connection.admissionSnapshot().isPairingAttempt })
        let candidateID = UUID()
        #expect(coordinator.admit(id: candidateID, serverId: "candidate", activities: [.playback, .pairing]) == .reject)
        #expect(coordinator.contains(id: playback.connection.admissionID))
        #expect(coordinator.contains(id: pairing.connection.admissionID))
        #expect(await playback.transport.disconnectCalled == false)
        #expect(await pairing.transport.disconnectCalled == false)
        await playback.connection.shutdown()
        await pairing.connection.shutdown()
    }

    @Test("Retired identity cannot reactivate or begin pairing")
    func retiredIdentityCannotReturn() {
        let coordinator = SessionAdmissionCoordinator()
        let first = UUID()
        let second = UUID()
        #expect(coordinator.admit(id: first, serverId: "first", activities: [.playback]) == .admit(displacing: []))
        #expect(coordinator.admit(id: second, serverId: "second", activities: [.playback]) == .admit(displacing: [first]))
        #expect(coordinator.admit(id: first, serverId: "first", activities: [.playback, .pairing]) == .reject)
        #expect(!coordinator.beginPairingInit(id: first))
        #expect(coordinator.contains(id: second))
    }

    @Test("Concurrent init reservation and conflicting activation have one winner")
    func initAndActivationAreSerialized() async {
        for _ in 0 ..< 32 {
            let coordinator = SessionAdmissionCoordinator()
            let holder = UUID()
            let candidate = UUID()
            #expect(coordinator.admit(id: holder, serverId: "holder", activities: [.pairing]) == .admit(displacing: []))
            async let began = Task.detached { coordinator.beginPairingInit(id: holder) }.value
            async let decision = Task.detached {
                coordinator.admit(id: candidate, serverId: "candidate", activities: [.playback, .pairing])
            }.value
            let (protected, result) = await (began, decision)
            if protected {
                #expect(result == .reject)
                #expect(coordinator.contains(id: holder))
            } else {
                #expect(result == .admit(displacing: [holder]))
                #expect(!coordinator.contains(id: holder))
                #expect(coordinator.contains(id: candidate))
            }
        }
    }

    enum InitCompletion: CaseIterable { case cleared, failed, superseded }

    @Test("Clearing an attempt retains in-flight init protection until its stale completion resolves", arguments: InitCompletion.allCases)
    func clearedInFlightInitRetainsReservation(_ completion: InitCompletion) async throws {
        let coordinator = SessionAdmissionCoordinator()
        let holder = try await makeEstablishedConnection(
            admissionCoordinator: coordinator, activities: [], activeRoles: [],
            pairingConfigurationRuntime: runtime(), roles: []
        )
        try #require(await waitUntil { coordinator.contains(id: holder.connection.admissionID) })
        try await holder.server.sendJSON(activation([.pairing], pairing: true))
        try #require(await waitUntil { await holder.connection.pairingAttemptSnapshot() != nil })
        let attempt = try #require(await holder.connection.pairingAttemptSnapshot()?.id)
        try #require(await waitUntil { await holder.server.clientJSONMessages(ofType: ClientPairPendingMessage.typeString).count == 1 })
        try #require(await waitUntil { await holder.connection.clockSyncTask != nil })
        await holder.connection.clockSyncTask?.cancel()
        await holder.connection.clockSyncTask?.value
        try #require(await waitUntil { await !holder.connection.outboundInFlight })
        if completion == .failed {
            await holder.transport.holdNextOutboundCompletion()
        } else {
            await holder.transport.parkNextOutboundFrame()
        }
        let sending = Task { try await holder.connection.openAuthorizedPairingWindowForTesting(attemptID: attempt) }
        try #require(await waitUntil {
            if completion == .failed {
                return await holder.transport.isOutboundCompletionHeld
            }
            return await holder.transport.isOutboundFrameParked
        })
        await holder.connection.clearPairingAttempt()
        if completion == .superseded {
            await holder.connection.admitCountedPairingAttemptForTesting()
        }
        let newerAttempt = await holder.connection.pairingAttemptSnapshot()?.id
        let rival = UUID()
        #expect(coordinator.admit(id: rival, serverId: "rival", activities: [.playback, .pairing]) == .reject)
        if completion == .failed {
            await holder.transport.failOutboundCompletion()
            try await sending.value
            #expect(await waitUntil { await holder.connection.lifecycle == .stopped })
        } else {
            await holder.transport.releaseOutboundFrame()
            try await sending.value
        }
        #expect(await holder.connection.pairingInitSent == false)
        #expect(await holder.connection.pairingAttemptSnapshot()?.id == newerAttempt)
        if completion == .superseded {
            #expect(newerAttempt != nil)
            #expect(newerAttempt != attempt)
        }
        let decision = coordinator.admit(id: rival, serverId: "rival", activities: [.playback, .pairing])
        if completion == .failed {
            #expect(decision != .reject)
        } else {
            #expect(decision == .admit(displacing: [holder.connection.admissionID]))
        }
        await holder.connection.shutdown()
    }

    private func runtime() -> PairingConfigurationRuntime {
        PairingConfigurationRuntime(configuration: PairingManagementConfiguration(
            pairingPsk: .generate(), pairingPskEnabled: true, unpairedAccessEnabled: true,
            presentation: .staticCode, staticPairingCode: "12345678"
        ))
    }

    private func activation(_ activities: [Activity], pairing: Bool = false) throws -> String {
        let message = ServerActivateMessage(payload: ServerActivatePayload(
            activities: activities, activeRoles: [],
            pairing: pairing ? PairingDirective(method: PairMethod.staticPairingCode) : nil
        ))
        return try #require(String(data: JSONEncoder().encode(message), encoding: .utf8))
    }
}

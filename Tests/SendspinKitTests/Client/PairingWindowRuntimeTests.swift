import Foundation
@testable import SendspinKit
import Testing

@Suite("Device pairing window runtime")
struct PairingWindowRuntimeTests {
    @Test("hold precedes window and acknowledgement never substitutes for internal barriers")
    func holdOrderingAndReadiness() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        var events = runtime.events.makeAsyncIterator()
        let id = await runtime.open()
        let hold = try #require(await runtime.hold)
        #expect(await events.next() == .outputHoldChanged(hold))
        #expect(await events.next() == .windowChanged(runtime.window))
        #expect(await runtime.admit(connection: UUID(), requiresOutputHold: true) == nil)
        try await runtime.acknowledge(hold.id)
        try await runtime.acknowledge(hold.id)
        #expect(await runtime.hold?.acknowledged == true)
        #expect(await runtime.admit(connection: UUID(), requiresOutputHold: true) == nil)
        try await runtime.cancel(id)
        #expect(await runtime.window == nil)
        #expect(await runtime.hold == nil)
    }

    @Test("static fifth and dynamic twentieth failure exhaust without closing", arguments: [false, true])
    func failureLimits(dynamic: Bool) async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let id = await runtime.open()
        let connection = UUID()
        let limit = dynamic ? Int(dynamicPairingRoundLimit) : staticPairingWindowFailureLimit
        for count in 1 ... limit {
            let lease = try #require(await runtime.admit(connection: connection, requiresOutputHold: false))
            await runtime.failed(lease, flow: dynamic ? .dynamicCode : .staticCode)
            await runtime.end(lease, reason: .cancelled)
            let window = try #require(await runtime.window)
            #expect(window.id == id)
            #expect(window.state == (count == limit ? .exhausted : .open))
            #expect(dynamic ? window.failedDynamicRounds == count : window.failedStaticAttempts == count)
        }
        await runtime.disconnect(connection)
        #expect(await runtime.window?.state == .exhausted)
        #expect(await runtime.admit(connection: UUID(), requiresOutputHold: false) == nil)
        #expect(await runtime.hold != nil)
        try await runtime.cancel(id)
    }

    @Test("expiry revokes queued init but preserves committed hold until completion")
    func initCommitAndExpiry() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let id = await runtime.open()
        let committed = try #require(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(committed, admission: { true }))
        let queued = try #require(await runtime.reserveInit(connection: committed.connection, attempt: PairingAttemptID(), requiresOutputHold: false))
        await runtime.expire(id)
        #expect(!runtime.initAuthorization.commit(queued, admission: { true }))
        #expect(runtime.initAuthorization.isCommitted(committed))
        #expect(await runtime.hold != nil)
        await runtime.finishInit(committed)
        #expect(await runtime.hold == nil)
    }

    @Test("code publication permits synchronous validity observation")
    func publicationValidityReentrancy() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let reservation = try #require(await runtime.reserveInit(
            connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false
        ))
        #expect(runtime.initAuthorization.commit(reservation, admission: { true }))
        let receipt = try #require(runtime.initAuthorization.prepareRound(reservation))
        var delivered = false
        receipt.deliver {
            #expect(receipt.isValid)
            delivered = true
        }
        #expect(delivered)
        await runtime.finishInit(reservation)
    }

    @Test("committed static fifth failure exhausts and survives disconnect")
    func committedStaticFailureLimit() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let id = await runtime.open()
        let connection = UUID()
        for count in 1 ... staticPairingWindowFailureLimit {
            let reservation = try #require(await runtime.reserveInit(
                connection: connection, attempt: PairingAttemptID(), requiresOutputHold: false
            ))
            #expect(runtime.initAuthorization.commit(reservation, admission: { true }))
            await runtime.finishInit(reservation, failedStatic: true)
            await runtime.finishInit(reservation, failedStatic: true)
            #expect(await runtime.window?.failedStaticAttempts == count)
        }
        await runtime.disconnect(connection)
        #expect(await runtime.window?.id == id)
        #expect(await runtime.window?.state == .exhausted)
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false) == nil)
    }

    @Test("committed cancellation retains window and success closes only its own window")
    func committedStaticCompletion() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let first = await runtime.open()
        let connection = UUID()
        let cancelled = try #require(await runtime.reserveInit(connection: connection, attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(cancelled, admission: { true }))
        await runtime.finishInit(cancelled)
        #expect(await runtime.window?.id == first)
        #expect(await runtime.window?.failedStaticAttempts == 0)
        let old = try #require(await runtime.reserveInit(connection: connection, attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(old, admission: { true }))
        let replacement = await runtime.open()
        await runtime.finishInit(old, success: true)
        #expect(await runtime.window?.id == replacement)
        let current = try #require(await runtime.reserveInit(connection: connection, attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(current, admission: { true }))
        await runtime.finishInit(current, success: true)
        #expect(await runtime.window == nil)
        #expect(await runtime.hold == nil)
    }

    @Test("committed dynamic rounds count failures rather than emissions and exhaust at twenty")
    func committedDynamicFailureLimit() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let connection = UUID()
        let reservation = try #require(await runtime.reserveInit(connection: connection, attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(reservation, admission: { true }))
        for count in 1 ... Int(dynamicPairingRoundLimit) {
            #expect(await runtime.beginDynamicRound(reservation))
            let receipt = try #require(runtime.initAuthorization.prepareRound(reservation))
            receipt.deliver {}
            #expect(await runtime.window?.failedDynamicRounds == count - 1)
            #expect(await runtime.failDynamicRound(reservation) == (count < Int(dynamicPairingRoundLimit)))
            #expect(await runtime.window?.failedDynamicRounds == count)
        }
        await runtime.finishInit(reservation)
        await runtime.disconnect(connection)
        #expect(await runtime.window?.state == .exhausted)
        #expect(await runtime.window?.failedDynamicRounds == Int(dynamicPairingRoundLimit))
    }

    @Test("only an outstanding emitted dynamic round counts when an attempt ends")
    func committedDynamicCancellation() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let connection = UUID()
        let pending = try #require(await runtime.reserveInit(connection: connection, attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(pending, admission: { true }))
        #expect(await runtime.beginDynamicRound(pending))
        let queued = try #require(runtime.initAuthorization.prepareRound(pending))
        runtime.initAuthorization.invalidateDelivery(pending)
        var delivered = false
        queued.deliver { delivered = true }
        await runtime.finishInit(pending)
        #expect(!delivered)
        #expect(!queued.isValid)
        #expect(await runtime.window?.failedDynamicRounds == 0)
        let emitting = try #require(await runtime.reserveInit(connection: connection, attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(emitting, admission: { true }))
        #expect(await runtime.beginDynamicRound(emitting))
        let receipt = try #require(runtime.initAuthorization.prepareRound(emitting))
        receipt.deliver {}
        await runtime.disconnect(connection)
        #expect(await runtime.window?.failedDynamicRounds == 1)
        await runtime.finishInit(emitting)
        #expect(await runtime.window?.failedDynamicRounds == 1)
    }

    @Test("queued code is fenced at facade delivery after cancellation or replacement", arguments: [false, true])
    @MainActor
    func queuedCodeRevocation(replace: Bool) async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let window = await runtime.open()
        let reservation = try #require(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(reservation, admission: { true }))
        #expect(await runtime.beginDynamicRound(reservation))
        var code = PairingCodeEmission(format: .digits, payload: "123456")
        code.receipt = runtime.initAuthorization.prepareRound(reservation)
        let snapshot = PairingAttemptSnapshot(id: reservation.attempt, peer: PairingPeer(id: "peer", name: "peer"), phase: .codeReady, code: code)
        if replace {
            _ = await runtime.open()
        } else {
            try await runtime.cancel(window)
        }
        let client = try SendspinClient(clientId: "receipt-test", name: "receipt-test", roles: [])
        client.applyConnectionEvent(.pairingCodeChanged(snapshot))
        #expect(client.currentPairing == nil)
        #expect(!code.isValid)
        #expect(await runtime.window?.failedDynamicRounds ?? 0 == 0)
    }

    @Test("new gesture revokes code from an expired active attempt")
    func expiredActiveReplacement() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let window = await runtime.open()
        let reservation = try #require(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(reservation, admission: { true }))
        #expect(await runtime.beginDynamicRound(reservation))
        let receipt = try #require(runtime.initAuthorization.prepareRound(reservation))
        await runtime.expire(window)
        #expect(receipt.isValid)
        _ = await runtime.open()
        var delivered = false
        receipt.deliver { delivered = true }
        #expect(!delivered)
        #expect(!receipt.isValid)
        #expect(runtime.initAuthorization.isRevoked(reservation))
    }

    @Test("disconnect transfers ownership without resetting failure budget")
    func disconnectReleasesOnlyOwnership() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let id = await runtime.open()
        let first = UUID()
        let second = UUID()
        let lease = try #require(await runtime.admit(connection: first, requiresOutputHold: false))
        await runtime.failed(lease, flow: .staticCode)
        #expect(await runtime.admit(connection: second, requiresOutputHold: false) == nil)
        await runtime.disconnect(first)
        let replacement = try #require(await runtime.admit(connection: second, requiresOutputHold: false))
        #expect(await runtime.window?.failedStaticAttempts == 1)
        await runtime.failed(lease, flow: .staticCode)
        await runtime.end(lease, reason: .success)
        #expect(await runtime.window?.id == id)
        #expect(await runtime.window?.failedStaticAttempts == 1)
        await runtime.end(replacement, reason: .timeout)
        #expect(await runtime.window?.id == id)
        try await runtime.cancel(id)
    }

    @Test("virtual lifetime expiry preserves admitted attempt and hold until completion")
    func virtualExpiryPreservesAttempt() async throws {
        let clock = ManualClockSyncTime()
        let runtime = PairingWindowRuntime(time: PairingWindowTime(
            now: { PresentationInstant(rawMicroseconds: clock.now) },
            sleepUntil: { try await clock.sleep(until: $0.rawMicroseconds) }
        ))
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let lease = try #require(await runtime.admit(connection: UUID(), requiresOutputHold: false))
        let deadline = try #require(await runtime.window?.expiresAt)
        #expect(await waitUntil { clock.waiterCount == 1 })
        clock.advance(to: deadline.rawMicroseconds)
        #expect(await waitUntil { await runtime.window == nil })
        #expect(await runtime.contains(lease))
        #expect(await runtime.hold != nil)
        #expect(await runtime.admit(connection: UUID(), requiresOutputHold: false) == nil)
        await runtime.end(lease, reason: .timeout)
        #expect(await runtime.hold == nil)
        #expect(clock.waiterCount == 0)
    }

    @Test("replacement fences old expiry, success, failures and acknowledgements")
    func staleCallbacksCannotChangeReplacement() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let oldID = await runtime.open()
        let oldHold = try #require(await runtime.hold)
        let oldLease = try #require(await runtime.admit(connection: UUID(), requiresOutputHold: false))
        let newID = await runtime.open()
        let newHold = try #require(await runtime.hold)
        await runtime.expire(oldID)
        await runtime.failed(oldLease, flow: .dynamicCode)
        await runtime.end(oldLease, reason: .success)
        #expect(await runtime.window?.id == newID)
        #expect(await runtime.window?.failedDynamicRounds == 0)
        #expect(await runtime.hold == newHold)
        await #expect(throws: SendspinDeviceError.stalePairingWindow(oldID)) { try await runtime.cancel(oldID) }
        await #expect(throws: SendspinDeviceError.stalePairingOutputHold(oldHold.id)) { try await runtime.acknowledge(oldHold.id) }
        try await runtime.cancel(newID)
        #expect(await runtime.hold == nil)
    }

    @Test("cancelled pending rounds consume no failures and success closes authorization")
    func cancellationAndSuccess() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let connection = UUID()
        let cancelled = try #require(await runtime.admit(connection: connection, requiresOutputHold: false))
        await runtime.end(cancelled, reason: .cancelled)
        #expect(await runtime.window?.failedStaticAttempts == 0)
        #expect(await runtime.window?.failedDynamicRounds == 0)
        let emitting = try #require(await runtime.admit(connection: connection, requiresOutputHold: false))
        await runtime.beganEmittingRound(emitting)
        await runtime.end(emitting, reason: .cancelled)
        #expect(await runtime.window?.failedDynamicRounds == 1)
        await runtime.end(emitting, reason: .cancelled)
        #expect(await runtime.window?.failedDynamicRounds == 1)
        let success = try #require(await runtime.admit(connection: connection, requiresOutputHold: false))
        await runtime.end(success, reason: .success)
        #expect(await runtime.window == nil)
        #expect(await runtime.hold == nil)
    }

    @MainActor
    @Test("retained closed standalone client finishes existing and future pairing subscriptions")
    func standaloneCloseFinishesEvents() async throws {
        let client = try SendspinClient(identity: .generate(), name: "Terminal", roles: [])
        try await client.pairingWindowRuntime.setDynamicOffered(true)
        let events = client.pairingEvents
        _ = try await client.openPairingWindow()
        await client.close()
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        #expect(await iterator.next() != nil)
        #expect(await iterator.next() == .windowChanged(nil))
        #expect(await iterator.next() == .outputHoldChanged(nil))
        #expect(await iterator.next() == nil)
        var late = client.pairingEvents.makeAsyncIterator()
        #expect(await late.next() == nil)
    }

    @MainActor
    @Test("cancelled host subscription recovers current state without stealing device or internal events")
    func subscriptionsRecoverAcrossOwners() async throws {
        let device = SendspinDevice.ephemeral()
        let first = try SendspinClient(device: device, name: "First", roles: [], pairing: .display, access: .pairedOnly)
        let cancelledStream = first.pairingEvents
        let cancelled = Task { for await _ in cancelledStream {} }
        cancelled.cancel()
        await cancelled.value
        var durable = device.pairingEvents.makeAsyncIterator()
        var internalObserver = device.pairingWindowRuntime.events.makeAsyncIterator()
        let id = try await first.openPairingWindow()
        let hold = try #require(await device.pairingOutputHold)
        let window = try #require(await device.pairingWindow)
        #expect(await durable.next() == .outputHoldChanged(hold))
        #expect(await durable.next() == .windowChanged(window))
        #expect(await internalObserver.next() == .outputHoldChanged(hold))
        #expect(await internalObserver.next() == .windowChanged(window))
        await first.close()
        let second = try SendspinClient(device: device, name: "Second", roles: [], pairing: .display, access: .pairedOnly)
        var recovered = second.pairingEvents.makeAsyncIterator()
        #expect(await recovered.next() == .outputHoldChanged(hold))
        #expect(await recovered.next() == .windowChanged(window))
        try await second.cancelPairingWindow(id)
        #expect(await durable.next() == .windowChanged(nil))
        #expect(await durable.next() == .outputHoldChanged(nil))
        #expect(await recovered.next() == .windowChanged(nil))
        #expect(await recovered.next() == .outputHoldChanged(nil))
        await second.close()
    }

    @MainActor
    @Test("standalone gestures share only their client-owned runtime")
    func standaloneForwarding() async throws {
        let first = try SendspinClient(identity: .generate(), name: "First", roles: [])
        try await first.pairingWindowRuntime.setDynamicOffered(true)
        let second = try SendspinClient(identity: .generate(), name: "Second", roles: [])
        let id = try await first.openPairingWindow()
        #expect(await first.pairingWindow?.id == id)
        #expect(await second.pairingWindow == nil)
        let hold = try #require(await first.pairingOutputHold)
        try await first.acknowledgePairingOutputSuppressed(hold.id)
        #expect(await first.pairingOutputHold?.acknowledged == true)
        let runtime = first.pairingWindowRuntime
        await first.close()
        #expect(await runtime.window == nil)
        #expect(await runtime.hold == nil)
        await second.close()
    }

    @MainActor
    @Test("public preconnection window survives sequential device owners and rejects a second live client")
    func publicSequentialOwners() async throws {
        let device = SendspinDevice.ephemeral()
        let first = try SendspinClient(device: device, name: "First", roles: [], pairing: .display, access: .pairedOnly)
        let id = try await device.openPairingWindow()
        #expect(await first.pairingWindow?.id == id)
        #expect(first.pairingWindowRuntime === device.pairingWindowRuntime)
        #expect(throws: SendspinDeviceError.deviceAlreadyOwned) {
            _ = try SendspinClient(device: device, name: "Rejected", roles: [], pairing: .display, access: .pairedOnly)
        }
        let connection = UUID()
        let lease = try #require(await device.pairingWindowRuntime.admit(connection: connection, requiresOutputHold: false))
        for _ in 0 ..< staticPairingWindowFailureLimit {
            await device.pairingWindowRuntime.failed(lease, flow: .staticCode)
        }
        await device.pairingWindowRuntime.disconnect(connection)
        await first.close()
        let second = try SendspinClient(device: device, name: "Second", roles: [], pairing: .display, access: .pairedOnly)
        #expect(await second.pairingWindow?.id == id)
        #expect(await second.pairingWindow?.state == .exhausted)
        #expect(await second.pairingWindow?.failedStaticAttempts == staticPairingWindowFailureLimit)
        #expect(await second.pairingOutputHold?.acknowledged == false)
        try await second.cancelPairingWindow(id)
        #expect(await device.pairingWindow == nil)
        await second.close()
    }
}

import Foundation
@testable import SendspinKit
import Testing

@Suite("Device pairing window runtime")
struct PairingWindowRuntimeTests {
    private func commitInit(
        _ runtime: PairingWindowRuntime, connection: UUID = UUID()
    ) async throws -> PairingInitAuthorization.Reservation {
        let reservation = try #require(await runtime.reserveInit(
            connection: connection, attempt: PairingAttemptID(), requiresOutputHold: false
        ))
        #expect(runtime.initAuthorization.commit(reservation, admission: { true }))
        return reservation
    }

    @Test("hold precedes window and acknowledgement never substitutes for internal barriers")
    func holdOrderingAndReadiness() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        var events = runtime.events.makeAsyncIterator()
        let id = await runtime.open()
        let hold = try #require(await runtime.hold)
        #expect(await events.next() == .outputHoldChanged(hold))
        #expect(await events.next() == .windowChanged(runtime.window))
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true) == nil)
        try await runtime.acknowledge(hold.id)
        try await runtime.acknowledge(hold.id)
        #expect(await runtime.hold?.acknowledged == true)
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true) == nil)
        try await runtime.cancel(id)
        #expect(await runtime.window == nil)
        #expect(await runtime.hold == nil)
    }

    @Test("fifth static attempt and twentieth dynamic round exhaust without closing", arguments: [false, true])
    func countLimits(dynamic: Bool) async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let id = await runtime.open()
        let connection = UUID()
        let limit = dynamic ? Int(dynamicPairingRoundLimit) : staticPairingAttemptLimit
        for count in 1 ... limit {
            if dynamic {
                let reservation = try await commitInit(runtime, connection: connection)
                #expect(await runtime.beginDynamicRound(reservation) != nil)
                await runtime.finishInit(reservation)
            } else {
                #expect(await runtime.countStaticAttemptForTesting(connection: connection))
            }
            let window = try #require(await runtime.window)
            #expect(window.id == id)
            #expect(window.state == (count == limit ? .exhausted : .open))
            #expect(dynamic ? window.dynamicRounds == count : window.staticAttempts == count)
        }
        await runtime.disconnect(connection)
        #expect(await runtime.window?.state == .exhausted)
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false) == nil)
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

    @Test("committed static fifth attempt exhausts and survives disconnect")
    func committedStaticAttemptLimit() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let id = await runtime.open()
        let connection = UUID()
        for count in 1 ... staticPairingAttemptLimit {
            let reservation = try #require(await runtime.reserveInit(
                connection: connection, attempt: PairingAttemptID(), requiresOutputHold: false
            ))
            #expect(runtime.initAuthorization.commit(reservation, admission: { true }))
            await runtime.receivedStaticAuth(reservation)
            await runtime.receivedStaticAuth(reservation)
            await runtime.finishInit(reservation)
            await runtime.finishInit(reservation)
            #expect(await runtime.window?.staticAttempts == count)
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
        #expect(await runtime.window?.staticAttempts == 0)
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

    @Test("committed dynamic rounds count when they begin, without host delivery, and exhaust at twenty")
    func committedDynamicRoundLimit() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let connection = UUID()
        let limit = Int(dynamicPairingRoundLimit)
        let reservation = try await commitInit(runtime, connection: connection)
        for count in 1 ... limit {
            #expect(await runtime.window?.dynamicRounds == count - 1)
            let receipt = try #require(await runtime.beginDynamicRound(reservation))
            #expect(await runtime.window?.dynamicRounds == count)
            #expect(await runtime.window?.state == (count < limit ? .open : .exhausted))
            #expect(receipt.isValid)
            #expect(await runtime.failDynamicRound(reservation) == (count < limit))
            #expect(!receipt.isValid)
            #expect(await runtime.window?.dynamicRounds == count)
        }
        #expect(await runtime.beginDynamicRound(reservation) == nil)
        #expect(await runtime.window?.dynamicRounds == limit)
        await runtime.finishInit(reservation)
        await runtime.disconnect(connection)
        #expect(await runtime.window?.state == .exhausted)
        #expect(await runtime.window?.dynamicRounds == limit)
    }

    @Test("the round that exhausts the window still delivers its code and can succeed")
    func exhaustingRoundCompletes() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let reservation = try await commitInit(runtime)
        for _ in 1 ..< Int(dynamicPairingRoundLimit) {
            #expect(await runtime.beginDynamicRound(reservation) != nil)
            #expect(await runtime.failDynamicRound(reservation))
        }
        let receipt = try #require(await runtime.beginDynamicRound(reservation))
        #expect(await runtime.window?.state == .exhausted)
        var delivered = false
        receipt.deliver { delivered = true }
        #expect(delivered)
        await runtime.finishInit(reservation, success: true)
        #expect(await runtime.window == nil)
    }

    @Test("a begun round stays counted once whether its code is withheld, delivered or abandoned")
    func begunRoundCountsOnceAcrossAbandonment() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let connection = UUID()
        let withheld = try await commitInit(runtime, connection: connection)
        let queued = try #require(await runtime.beginDynamicRound(withheld))
        #expect(await runtime.window?.dynamicRounds == 1)
        runtime.initAuthorization.invalidateDelivery(withheld)
        var delivered = false
        queued.deliver { delivered = true }
        await runtime.finishInit(withheld)
        #expect(!delivered)
        #expect(!queued.isValid)
        #expect(await runtime.window?.dynamicRounds == 1)
        let emitting = try await commitInit(runtime, connection: connection)
        let receipt = try #require(await runtime.beginDynamicRound(emitting))
        receipt.deliver {}
        #expect(await runtime.window?.dynamicRounds == 2)
        await runtime.disconnect(connection)
        #expect(await runtime.window?.dynamicRounds == 2)
        await runtime.finishInit(emitting)
        #expect(await runtime.window?.dynamicRounds == 2)
    }

    @Test("queued code is fenced at facade delivery after cancellation or replacement", arguments: [false, true])
    @MainActor
    func queuedCodeRevocation(replace: Bool) async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let window = await runtime.open()
        let reservation = try #require(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(reservation, admission: { true }))
        var code = PairingCodeEmission(format: .digits, payload: "123456")
        let receipt = try #require(await runtime.beginDynamicRound(reservation))
        code.receipt = receipt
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
        #expect(await runtime.window?.dynamicRounds ?? 0 == 0)
    }

    @Test("new gesture revokes code from an expired active attempt")
    func expiredActiveReplacement() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let window = await runtime.open()
        let reservation = try #require(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false))
        #expect(runtime.initAuthorization.commit(reservation, admission: { true }))
        let receipt = try #require(await runtime.beginDynamicRound(reservation))
        await runtime.expire(window)
        #expect(receipt.isValid)
        _ = await runtime.open()
        var delivered = false
        receipt.deliver { delivered = true }
        #expect(!delivered)
        #expect(!receipt.isValid)
        #expect(runtime.initAuthorization.isRevoked(reservation))
    }

    @Test("disconnect transfers ownership without resetting counts")
    func disconnectReleasesOnlyOwnership() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let id = await runtime.open()
        let first = UUID()
        let second = UUID()
        let dropped = try await commitInit(runtime, connection: first)
        await runtime.receivedStaticAuth(dropped)
        #expect(await runtime.reserveInit(connection: second, attempt: PairingAttemptID(), requiresOutputHold: false) == nil)
        await runtime.disconnect(first)
        let replacement = try await commitInit(runtime, connection: second)
        #expect(await runtime.window?.staticAttempts == 1)
        await runtime.receivedStaticAuth(dropped)
        await runtime.finishInit(dropped, success: true)
        #expect(await runtime.window?.id == id)
        #expect(await runtime.window?.staticAttempts == 1)
        await runtime.finishInit(replacement)
        #expect(await runtime.window?.id == id)
        try await runtime.cancel(id)
    }

    @Test("virtual lifetime expiry preserves committed attempt and hold until completion")
    func virtualExpiryPreservesAttempt() async throws {
        let clock = ManualClockSyncTime()
        let runtime = PairingWindowRuntime(time: PairingWindowTime(
            now: { PresentationInstant(rawMicroseconds: clock.now) },
            sleepUntil: { try await clock.sleep(until: $0.rawMicroseconds) }
        ))
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let committed = try await commitInit(runtime)
        let deadline = try #require(await runtime.window?.expiresAt)
        #expect(await waitUntil { clock.waiterCount == 1 })
        clock.advance(to: deadline.rawMicroseconds)
        #expect(await waitUntil { await runtime.window == nil })
        #expect(runtime.initAuthorization.isCommitted(committed))
        #expect(await runtime.hold != nil)
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false) == nil)
        await runtime.finishInit(committed)
        #expect(await runtime.hold == nil)
        #expect(clock.waiterCount == 0)
    }

    private func makeVirtualTimeRuntime() -> (runtime: PairingWindowRuntime, clock: ManualClockSyncTime) {
        let clock = ManualClockSyncTime()
        let runtime = PairingWindowRuntime(time: PairingWindowTime(
            now: { PresentationInstant(rawMicroseconds: clock.now) },
            sleepUntil: { try await clock.sleep(until: $0.rawMicroseconds) }
        ))
        return (runtime, clock)
    }

    private func expireByVirtualTime(_ runtime: PairingWindowRuntime, clock: ManualClockSyncTime) async throws {
        let deadline = try #require(await runtime.window?.expiresAt)
        try #require(await waitUntil { clock.waiterCount == 1 })
        clock.advance(to: deadline.rawMicroseconds)
        try #require(await waitUntil { await runtime.window == nil })
    }

    @Test("an expired window keeps counting its committed attempt's rounds against the same limit", arguments: [false, true])
    func expiredWindowKeepsRoundLimit(twentiethSucceeds: Bool) async throws {
        let (runtime, clock) = makeVirtualTimeRuntime()
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let limit = Int(dynamicPairingRoundLimit)
        let roundsBeforeExpiry = 3
        let reservation = try await commitInit(runtime)
        for _ in 1 ... roundsBeforeExpiry {
            #expect(await runtime.beginDynamicRound(reservation) != nil)
            #expect(await runtime.failDynamicRound(reservation))
        }
        try await expireByVirtualTime(runtime, clock: clock)
        #expect(runtime.initAuthorization.isCommitted(reservation))
        #expect(await runtime.closedWindow?.id == reservation.window)
        #expect(await runtime.closedWindow?.dynamicRounds == roundsBeforeExpiry)

        for count in roundsBeforeExpiry + 1 ..< limit {
            let receipt = try #require(await runtime.beginDynamicRound(reservation))
            #expect(receipt.isValid)
            #expect(await runtime.closedWindow?.dynamicRounds == count)
            #expect(await runtime.closedWindow?.state == .open)
            #expect(await runtime.failDynamicRound(reservation))
        }
        let twentieth = try #require(await runtime.beginDynamicRound(reservation))
        #expect(await runtime.closedWindow?.dynamicRounds == limit)
        #expect(await runtime.closedWindow?.state == .exhausted)
        var delivered = false
        twentieth.deliver { delivered = true }
        #expect(delivered)
        if !twentiethSucceeds {
            #expect(await runtime.failDynamicRound(reservation) == false)
            #expect(await runtime.beginDynamicRound(reservation) == nil)
            #expect(await runtime.closedWindow?.dynamicRounds == limit)
        }
        #expect(await runtime.hold != nil)
        await runtime.finishInit(reservation, success: twentiethSucceeds)
        #expect(await runtime.closedWindow == nil)
        #expect(await runtime.window == nil)
        #expect(await runtime.hold == nil)
    }

    @Test("a new window neither lends its count to an expired attempt nor inherits that attempt's rounds")
    func newWindowIsIndependentOfExpiredAttempt() async throws {
        let (runtime, clock) = makeVirtualTimeRuntime()
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let connection = UUID()
        let old = try await commitInit(runtime, connection: connection)
        #expect(await runtime.beginDynamicRound(old) != nil)
        try await expireByVirtualTime(runtime, clock: clock)
        #expect(await runtime.beginDynamicRound(old) != nil)
        #expect(await runtime.closedWindow?.dynamicRounds == 2)

        let newID = await runtime.open()
        #expect(await runtime.closedWindow == nil)
        #expect(runtime.initAuthorization.isRevoked(old))
        #expect(await runtime.beginDynamicRound(old) == nil)
        #expect(await runtime.failDynamicRound(old) == false)
        #expect(await runtime.window?.id == newID)
        #expect(await runtime.window?.dynamicRounds == 0)
        #expect(await runtime.window?.state == .open)

        let current = try await commitInit(runtime, connection: connection)
        #expect(await runtime.beginDynamicRound(current) != nil)
        await runtime.finishInit(old, success: true)
        #expect(await runtime.window?.id == newID)
        #expect(await runtime.window?.dynamicRounds == 1)
        #expect(await runtime.closedWindow == nil)
        try await runtime.cancel(newID)
    }

    @Test("a closed window's count is kept only for an attempt it committed that is still in progress")
    func closedWindowCountEndsWithItsAttempt() async throws {
        let (runtime, clock) = makeVirtualTimeRuntime()
        _ = await runtime.open()
        try await expireByVirtualTime(runtime, clock: clock)
        #expect(await runtime.closedWindow == nil)

        let cancelledID = await runtime.open()
        let cancelled = try await commitInit(runtime)
        #expect(await runtime.beginDynamicRound(cancelled) != nil)
        try await runtime.cancel(cancelledID)
        #expect(await runtime.closedWindow == nil)
        #expect(await runtime.beginDynamicRound(cancelled) == nil)
        #expect(await runtime.failDynamicRound(cancelled) == false)

        _ = await runtime.open()
        let connection = UUID()
        let dropped = try await commitInit(runtime, connection: connection)
        #expect(await runtime.beginDynamicRound(dropped) != nil)
        try await expireByVirtualTime(runtime, clock: clock)
        #expect(await runtime.closedWindow?.dynamicRounds == 1)
        await runtime.disconnect(connection)
        #expect(await runtime.closedWindow == nil)
        #expect(await runtime.beginDynamicRound(dropped) == nil)
    }

    @Test("replacement fences old expiry, success, rounds and acknowledgements")
    func staleCallbacksCannotChangeReplacement() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let oldID = await runtime.open()
        let oldHold = try #require(await runtime.hold)
        let old = try await commitInit(runtime)
        let newID = await runtime.open()
        let newHold = try #require(await runtime.hold)
        await runtime.expire(oldID)
        #expect(await runtime.beginDynamicRound(old) == nil)
        await runtime.finishInit(old, success: true)
        #expect(await runtime.window?.id == newID)
        #expect(await runtime.window?.dynamicRounds == 0)
        #expect(await runtime.hold == newHold)
        await #expect(throws: SendspinDeviceError.stalePairingWindow(oldID)) { try await runtime.cancel(oldID) }
        await #expect(throws: SendspinDeviceError.stalePairingOutputHold(oldHold.id)) { try await runtime.acknowledge(oldHold.id) }
        try await runtime.cancel(newID)
        #expect(await runtime.hold == nil)
    }

    @Test("an attempt that begins no round counts nothing and success closes authorization")
    func cancellationAndSuccess() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        _ = await runtime.open()
        let connection = UUID()
        let cancelled = try await commitInit(runtime, connection: connection)
        await runtime.finishInit(cancelled)
        #expect(await runtime.window?.staticAttempts == 0)
        #expect(await runtime.window?.dynamicRounds == 0)
        let begun = try await commitInit(runtime, connection: connection)
        #expect(await runtime.beginDynamicRound(begun) != nil)
        await runtime.finishInit(begun)
        #expect(await runtime.window?.dynamicRounds == 1)
        await runtime.finishInit(begun)
        #expect(await runtime.window?.dynamicRounds == 1)
        let success = try await commitInit(runtime, connection: connection)
        await runtime.finishInit(success, success: true)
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
        for _ in 0 ..< staticPairingAttemptLimit {
            #expect(await device.pairingWindowRuntime.countStaticAttemptForTesting(connection: connection))
        }
        await device.pairingWindowRuntime.disconnect(connection)
        await first.close()
        let second = try SendspinClient(device: device, name: "Second", roles: [], pairing: .display, access: .pairedOnly)
        #expect(await second.pairingWindow?.id == id)
        #expect(await second.pairingWindow?.state == .exhausted)
        #expect(await second.pairingWindow?.staticAttempts == staticPairingAttemptLimit)
        #expect(await second.pairingOutputHold?.acknowledged == false)
        try await second.cancelPairingWindow(id)
        #expect(await device.pairingWindow == nil)
        await second.close()
    }
}

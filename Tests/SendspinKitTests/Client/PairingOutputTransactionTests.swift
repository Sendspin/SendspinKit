import Foundation
@testable import SendspinKit
import Testing

private actor PairingSnapshotProbe {
    private(set) var completed = false
    func complete() {
        completed = true
    }
}

private actor PairingParticipantProbe {
    private(set) var applications: [PairingOutputHoldID?] = []
    let barrier = AdmissionSuspensionGate()

    func apply(_ hold: PairingOutputHoldID?) async {
        applications.append(hold)
        if applications.count == 1 {
            await barrier.wait()
        }
    }
}

@Suite("Pairing output transactions")
struct PairingOutputTransactionTests {
    private enum BarrierFailure: Error { case rejected }

    @Test("joining participants revoke readiness and obsolete completion cannot authorize a replacement")
    func participantJoinRecomputesCurrentGeneration() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        _ = try await runtime.openWithOutputBarriers()
        let old = try #require(await runtime.hold)
        try await runtime.acknowledge(old.id)
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true) != nil)
        let barrier = AdmissionSuspensionGate()
        let id = UUID()
        let registration = Task {
            try await runtime.registerOutputParticipant(id, participant: PairingOutputParticipant(
                close: { _ in }, apply: { _ in await barrier.wait() }, complete: {}
            ))
        }
        try #require(await waitUntil { await barrier.entered })
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true) == nil)
        let replacement = Task { try await runtime.openWithOutputBarriers() }
        try #require(await waitUntil { await runtime.hold?.id != old.id })
        let current = try #require(await runtime.hold)
        await #expect(throws: SendspinDeviceError.stalePairingOutputHold(old.id)) { try await runtime.acknowledge(old.id) }
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true) == nil)
        await barrier.release()
        try await registration.value
        _ = try await replacement.value
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true) == nil)
        try await runtime.acknowledge(current.id)
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true) != nil)
        await runtime.removeOutputParticipant(id)
        try await runtime.awaitOutputTransition()
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true) != nil)
        await runtime.shutdown()
    }

    @Test("late offering closes final gates before hold notification")
    func lateOfferingClosesBeforePublication() async throws {
        let runtime = PairingWindowRuntime()
        let gate = PairingPresentationGate()
        let barrier = AdmissionSuspensionGate()
        try await runtime.registerOutputParticipant(UUID(), participant: PairingOutputParticipant(
            close: { gate.transition(to: $0) },
            apply: { hold in
                if hold != nil {
                    await barrier.wait()
                }
            },
            complete: {}
        ))
        _ = try await runtime.openWithOutputBarriers()
        await runtime.observeHoldPublication { _ in
            #expect(gate.isHeld)
        }
        let events = runtime.events
        let consumer = Task {
            for await event in events {
                if case .outputHoldChanged(.some) = event {
                    #expect(gate.isHeld)
                    return
                }
            }
            Issue.record("Expected late offering hold notification")
        }
        let update = Task { try await runtime.setDynamicOffered(true) }
        try #require(await waitUntil { await barrier.entered })
        await consumer.value
        await barrier.release()
        try await update.value
        await runtime.shutdown()
    }

    @Test("failed offering removal retains prior configuration and closed presentation")
    func failedRemovalRestoresPriorConfiguration() async throws {
        let initial = PairingManagementConfiguration(
            pairingPsk: .sentinel, pairingPskEnabled: false, unpairedAccessEnabled: true, presentation: .display
        )
        let configuration = PairingConfigurationRuntime(configuration: initial)
        let runtime = PairingWindowRuntime()
        try await configuration.attachOutputRuntime(runtime)
        _ = try await runtime.openWithOutputBarriers()
        let gate = PairingPresentationGate()
        try await runtime.registerOutputParticipant(UUID(), participant: PairingOutputParticipant(
            close: { gate.transition(to: $0) },
            apply: { hold in
                if hold == nil {
                    throw BarrierFailure.rejected
                }
            },
            complete: {}
        ))
        await #expect(throws: BarrierFailure.self) {
            try await configuration.update(PairingManagementConfiguration(
                pairingPsk: .sentinel, pairingPskEnabled: false, unpairedAccessEnabled: true
            ))
        }
        #expect(await configuration.snapshot() == initial)
        #expect(gate.isHeld)
        #expect(await runtime.hold != nil)
        #expect(await runtime.reserveInit(
            connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true
        ) == nil)
        await runtime.shutdown()
    }

    @Test("static authorization has no output hold until dynamic offering is enabled")
    func staticWindowHasNoPresentationHold() async throws {
        let runtime = PairingWindowRuntime()
        var events = runtime.events.makeAsyncIterator()
        let window = try await runtime.openWithOutputBarriers()
        #expect(await runtime.hold == nil)
        #expect(await events.next() == .windowChanged(runtime.window))
        #expect(await runtime.reserveInit(
            connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false
        ) != nil)
        try await runtime.setDynamicOffered(true)
        let hold = try #require(await runtime.hold)
        #expect(!hold.acknowledged)
        #expect(await events.next() == .outputHoldChanged(hold))
        #expect(await runtime.reserveInit(
            connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true
        ) == nil)
        try await runtime.setDynamicOffered(false)
        #expect(await runtime.hold == nil)
        #expect(await runtime.window?.id == window)
        #expect(await events.next() == .outputHoldChanged(nil))
        await runtime.shutdown()
    }

    @Test("retired device owner cannot restore offering after suspended attachment")
    func retiredOwnerAttachmentCannotOverrideReplacement() async throws {
        let device = SendspinDevice.ephemeral()
        let oldConfiguration = PairingConfigurationRuntime(configuration: PairingManagementConfiguration(
            pairingPsk: .sentinel, pairingPskEnabled: false, unpairedAccessEnabled: true, presentation: .display
        ))
        let newConfiguration = PairingConfigurationRuntime(configuration: PairingManagementConfiguration(
            pairingPsk: .sentinel, pairingPskEnabled: false, unpairedAccessEnabled: true
        ))
        let oldLease = try device.acquire()
        try device.configureOwner(oldLease, pairing: oldConfiguration)
        let probe = PairingParticipantProbe()
        try await device.pairingWindowRuntime.registerOutputParticipant(UUID(), participant: PairingOutputParticipant(
            close: { _ in }, apply: { await probe.apply($0) }, complete: {}
        ))
        let opening = Task { try await device.openPairingWindow() }
        #expect(await waitUntil { await probe.barrier.entered })
        try device.release(oldLease)
        let newLease = try device.acquire()
        try device.configureOwner(newLease, pairing: newConfiguration)
        let replacement = Task { try await device.attachPairingConfiguration(newConfiguration, lease: newLease) }
        await probe.barrier.release()
        try await replacement.value
        let window = try await opening.value
        #expect(await device.pairingWindow?.id == window)
        #expect(await device.pairingOutputHold == nil)
        await #expect(throws: SendspinDeviceError.invalidLease) {
            try await device.attachPairingConfiguration(oldConfiguration, lease: oldLease)
        }
        try device.release(newLease)
        await device.pairingWindowRuntime.shutdown()
    }

    @Test("configuration snapshots wait until offering barriers complete")
    func configurationPublicationWaitsForBarrier() async throws {
        let initial = PairingManagementConfiguration(
            pairingPsk: .sentinel, pairingPskEnabled: false, unpairedAccessEnabled: true
        )
        let updated = PairingManagementConfiguration(
            pairingPsk: .sentinel, pairingPskEnabled: false, unpairedAccessEnabled: true,
            presentation: .display
        )
        let configuration = PairingConfigurationRuntime(configuration: initial)
        let runtime = PairingWindowRuntime()
        try await configuration.attachOutputRuntime(runtime)
        _ = await runtime.open()
        let barrier = AdmissionSuspensionGate()
        try await runtime.registerOutputParticipant(UUID(), participant: PairingOutputParticipant(
            close: { _ in },
            apply: { hold in
                if hold != nil {
                    await barrier.wait()
                }
            },
            complete: {}
        ))
        let update = Task { try await configuration.update(updated) }
        #expect(await waitUntil { await barrier.entered })
        let observation = PairingSnapshotProbe()
        let snapshot = Task {
            let value = await configuration.snapshot()
            await observation.complete()
            return value
        }
        for _ in 0 ..< 10 {
            await Task.yield()
        }
        #expect(await observation.completed == false)
        await barrier.release()
        try await update.value
        #expect(await snapshot.value == updated)
        await runtime.shutdown()
    }

    @Test("expired committed attempt retains removed offering only until its final completion")
    func removedOfferingRetainsOnlyCommittedAttempt() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let window = try await runtime.openWithOutputBarriers()
        let reservation = try #require(await runtime.reserveInit(
            connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false
        ))
        #expect(runtime.initAuthorization.commit(reservation, admission: { true }))
        await runtime.expire(window)
        try await runtime.setDynamicOffered(false)
        #expect(await runtime.hold != nil)
        await runtime.finishInit(reservation)
        try await runtime.awaitOutputTransition()
        #expect(await runtime.hold == nil)
        let probe = PairingParticipantProbe()
        try await runtime.registerOutputParticipant(UUID(), participant: PairingOutputParticipant(
            close: { _ in }, apply: { await probe.apply($0) }, complete: {}
        ))
        let staticWindow = try await runtime.openWithOutputBarriers()
        #expect(await probe.applications.isEmpty)
        #expect(await runtime.reserveInit(
            connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: false
        ) != nil)
        await runtime.shutdown()
        #expect(await runtime.window?.id != staticWindow)
    }

    @Test("new hold revokes a suspended backend release before host readiness")
    func newHoldRevokesSuspendedBackendRelease() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let output = SelectivePCMOutput()
        let clock = StubClock()
        let engine = AudioEngine(output: output, scheduler: AudioScheduler(clockSync: clock), clock: clock)
        try await runtime.registerOutputParticipant(UUID(), participant: PairingOutputParticipant(
            close: { hold in
                if hold != nil {
                    engine.closeOutputAdmission()
                }
            },
            apply: { try await engine.setOutputSuppressed($0 != nil) },
            complete: {}
        ))
        let initial = try await runtime.openWithOutputBarriers()
        await output.suspendRelease()
        try await runtime.cancel(initial)
        let release = Task { try await runtime.awaitOutputTransition() }
        #expect(await waitUntil { await output.releasePaused })
        let replacement = Task { try await runtime.openWithOutputBarriers() }
        #expect(await waitUntil {
            guard let window = await runtime.window else { return false }
            return window.id != initial
        })
        let hold = try #require(await runtime.hold)
        try await runtime.acknowledge(hold.id)
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true) == nil)
        #expect(output.outputSubmissionGate.begin() == nil)
        await output.resumeRelease()
        try await release.value
        let current = try await replacement.value
        #expect(await engine.outputSuppressed)
        #expect(output.outputSubmissionGate.begin() == nil)
        #expect(await runtime.reserveInit(connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true) != nil)
        try await runtime.cancel(current)
        try await runtime.awaitOutputTransition()
        #expect(await engine.outputSuppressed == false)
        await runtime.shutdown()
        await engine.shutdown()
    }

    @Test("failed internal barrier retains the hold and rejects host acknowledgement")
    func failedBarrierIsExplicit() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        try await runtime.registerOutputParticipant(UUID(), participant: PairingOutputParticipant(
            close: { _ in },
            apply: { _ in throw BarrierFailure.rejected },
            complete: {}
        ))
        await #expect(throws: BarrierFailure.self) {
            try await runtime.openWithOutputBarriers()
        }
        let hold = try #require(await runtime.hold)
        #expect(await runtime.window != nil)
        await #expect(throws: BarrierFailure.self) {
            try await runtime.acknowledge(hold.id)
        }
        #expect(await runtime.reserveInit(
            connection: UUID(), attempt: PairingAttemptID(), requiresOutputHold: true
        ) == nil)
        await runtime.shutdown()
    }

    @Test("replacement hold applications wait for the current participant barrier")
    func replacementApplicationsAreSerialized() async throws {
        let runtime = PairingWindowRuntime()
        try await runtime.setDynamicOffered(true)
        let probe = PairingParticipantProbe()
        try await runtime.registerOutputParticipant(UUID(), participant: PairingOutputParticipant(
            close: { _ in },
            apply: { await probe.apply($0) },
            complete: {}
        ))
        let first = Task { try await runtime.openWithOutputBarriers() }
        defer { first.cancel() }
        #expect(await waitUntil { await probe.barrier.entered })
        let initialHold = try #require(await runtime.hold?.id)
        let replacement = Task { try await runtime.openWithOutputBarriers() }
        defer { replacement.cancel() }
        #expect(await waitUntil { await runtime.hold?.id != initialHold })
        #expect(await probe.applications.count == 1)
        await probe.barrier.release()
        do {
            _ = try await first.value
            Issue.record("Replaced opening must not succeed")
        } catch SendspinDeviceError.stalePairingWindow {}
        let current = try await replacement.value
        #expect(await runtime.window?.id == current)
        #expect(await probe.applications.last == runtime.hold?.id)
        try await runtime.cancel(current)
        try await runtime.awaitOutputTransition()
    }
}

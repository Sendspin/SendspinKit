import Foundation

public struct PairingWindowID: Sendable, Hashable {
    let rawValue = UUID()
}

public struct PairingOutputHoldID: Sendable, Hashable {
    let rawValue = UUID()
}

public enum PairingWindowState: Sendable, Equatable {
    case open
    case exhausted
}

public struct PairingWindowSnapshot: Sendable, Equatable {
    public let id: PairingWindowID
    public let expiresAt: PresentationInstant
    public let state: PairingWindowState
    public let failedStaticAttempts: Int
    public let failedDynamicRounds: Int
}

public struct PairingOutputHoldSnapshot: Sendable, Equatable {
    public let id: PairingOutputHoldID
    public let acknowledged: Bool
}

public enum PairingDeviceEvent: Sendable, Equatable {
    case windowChanged(PairingWindowSnapshot?)
    case outputHoldChanged(PairingOutputHoldSnapshot?)
}

struct PairingWindowTime: Sendable {
    var now: @Sendable () -> PresentationInstant = { .now }
    var sleepUntil: @Sendable (PresentationInstant) async throws -> Void = { deadline in
        let remaining = deadline.rawMicroseconds - PresentationInstant.now.rawMicroseconds
        if remaining > 0 {
            try await Task.sleep(for: .microseconds(remaining))
        }
    }
}

actor PairingWindowRuntime {
    struct Lease: Sendable, Hashable {
        let id = UUID()
        let window: PairingWindowID
        let connection: UUID
    }

    enum Flow: Sendable { case staticCode, dynamicCode }
    enum End: Sendable { case cancelled, timeout, success }

    nonisolated let initAuthorization: PairingInitAuthorization
    private nonisolated let eventSource = PairingDeviceEvents()
    nonisolated var events: AsyncStream<PairingDeviceEvent> {
        eventSource.subscribe()
    }

    private let time: PairingWindowTime
    private let lifetime: Duration
    private var expiryTask: Task<Void, Never>?
    private(set) var window: PairingWindowSnapshot?
    private(set) var hold: PairingOutputHoldSnapshot? {
        didSet { synchronizeInitOutputAuthorization() }
    }

    private var owner: UUID?
    private var attempts: Set<Lease> = []
    private var emittingRounds: Set<Lease> = []
    private var committedEmittingRounds: Set<PairingInitAuthorization.Reservation> = []
    private var internalBarriersReady = false {
        didSet { synchronizeInitOutputAuthorization() }
    }

    private var outputParticipants: [UUID: PairingOutputParticipant] = [:]
    private var outputGeneration: UInt64 = 0 {
        didSet { synchronizeInitOutputAuthorization() }
    }

    private func synchronizeInitOutputAuthorization() {
        initAuthorization.updateOutput(generation: outputGeneration, hold: hold, ready: internalBarriersReady)
    }

    private var dynamicOffered = false
    #if DEBUG
        private var holdWillPublish: (@Sendable (PairingOutputHoldSnapshot) -> Void)?

        func observeHoldPublication(_ probe: (@Sendable (PairingOutputHoldSnapshot) -> Void)?) {
            holdWillPublish = probe
        }
    #endif
    private var retainedAttemptHold = false
    private var outputFailure: (any Error)?
    private var outputReleaseTask: Task<Void, Never>?
    private let outputOperations = AudioSubmissionGate()

    func awaitOutputTransition() async throws {
        await outputReleaseTask?.value
        if let outputFailure {
            throw outputFailure
        }
    }

    private var participantHold: PairingOutputHoldID? {
        (dynamicOffered || retainedAttemptHold) ? hold?.id : nil
    }

    func setDynamicOffered(
        _ offered: Bool,
        authority: @escaping @Sendable () -> Bool = { true }
    ) async throws {
        guard authority() else { throw SendspinDeviceError.invalidLease }
        guard dynamicOffered != offered else {
            if let outputFailure {
                throw outputFailure
            }
            return
        }
        internalBarriersReady = false
        let previousOffered = dynamicOffered
        let previousRetained = retainedAttemptHold
        if !offered, initAuthorization.hasCommittedAttempts {
            retainedAttemptHold = true
        }
        dynamicOffered = offered
        let createsHold = offered && hold == nil && (window != nil || initAuthorization.hasCommittedAttempts)
        if createsHold {
            hold = PairingOutputHoldSnapshot(id: PairingOutputHoldID(), acknowledged: false)
        }
        outputGeneration &+= 1
        internalBarriersReady = false
        if participantHold != nil {
            for participant in outputParticipants.values {
                participant.close(participantHold)
            }
        }
        if createsHold, let hold {
            #if DEBUG
                holdWillPublish?(hold)
            #endif
            eventSource.publish(.outputHoldChanged(hold))
        }
        let transitionGeneration = outputGeneration
        do {
            try await synchronizeOutputParticipants()
            guard authority(), outputGeneration == transitionGeneration else { throw SendspinDeviceError.invalidLease }
            for participant in outputParticipants.values {
                participant.close(participantHold)
            }
            if participantHold == nil, hold != nil {
                hold = nil
                eventSource.publish(.outputHoldChanged(nil))
                for participant in outputParticipants.values {
                    await participant.complete()
                }
            }
        } catch {
            guard authority(), outputGeneration == transitionGeneration else { throw error }
            internalBarriersReady = false
            dynamicOffered = previousOffered
            retainedAttemptHold = previousRetained
            outputGeneration &+= 1
            for participant in outputParticipants.values {
                participant.close(hold?.id)
            }
            do {
                try await synchronizeOutputParticipants()
            } catch {
                outputFailure = error
                throw error
            }
            throw error
        }
    }

    func registerOutputParticipant(_ id: UUID, participant: PairingOutputParticipant) async throws {
        internalBarriersReady = false
        participant.close(participantHold)
        outputParticipants[id] = participant
        outputGeneration &+= 1
        if hold != nil {
            try await synchronizeOutputParticipants()
        }
    }

    func removeOutputParticipant(_ id: UUID) {
        internalBarriersReady = false
        outputParticipants.removeValue(forKey: id)
        outputGeneration &+= 1
        internalBarriersReady = false
        if participantHold != nil {
            outputReleaseTask = Task {
                do {
                    try await synchronizeOutputParticipants()
                } catch {
                    outputFailure = error
                    internalBarriersReady = false
                }
            }
        }
    }

    func openWithOutputBarriers() async throws -> PairingWindowID {
        let id = open()
        if participantHold != nil {
            try await synchronizeOutputParticipants()
        }
        guard window?.id == id else { throw SendspinDeviceError.stalePairingWindow(id) }
        return id
    }

    private func synchronizeOutputParticipants() async throws {
        await outputOperations.acquireOperation()
        defer { outputOperations.releaseOperation() }
        try await applyCurrentOutputParticipants()
    }

    private func applyCurrentOutputParticipants() async throws {
        while true {
            let generation = outputGeneration
            let currentHold = participantHold
            let participants = Array(outputParticipants.values)
            do {
                for participant in participants {
                    try await participant.apply(currentHold)
                }
            } catch {
                if error is CancellationError, outputGeneration != generation {
                    continue
                }
                outputFailure = error
                internalBarriersReady = false
                throw error
            }
            guard outputGeneration == generation, participantHold == currentHold else { continue }
            outputFailure = nil
            let becameReady = !internalBarriersReady && currentHold != nil
            internalBarriersReady = currentHold != nil
            if becameReady, !outputParticipants.isEmpty {
                eventSource.publish(.outputHoldChanged(hold))
            }
            return
        }
    }

    init(time: PairingWindowTime = PairingWindowTime(), lifetime: Duration = .seconds(300)) {
        self.time = time
        self.lifetime = lifetime
        initAuthorization = PairingInitAuthorization(now: time.now)
    }

    deinit {
        expiryTask?.cancel()
        eventSource.finish()
    }

    func open() -> PairingWindowID {
        initAuthorization.revokeAll()
        committedEmittingRounds.removeAll()
        expiryTask?.cancel()
        let id = PairingWindowID()
        let expiresAt = time.now().adding(lifetime)
        owner = nil
        internalBarriersReady = false
        let previousHold = hold
        retainedAttemptHold = false
        hold = dynamicOffered ? PairingOutputHoldSnapshot(id: PairingOutputHoldID(), acknowledged: false) : nil
        outputGeneration &+= 1
        for participant in outputParticipants.values {
            participant.close(participantHold)
        }
        if previousHold != hold {
            eventSource.publish(.outputHoldChanged(hold))
        }
        window = PairingWindowSnapshot(id: id, expiresAt: expiresAt, state: .open, failedStaticAttempts: 0, failedDynamicRounds: 0)
        initAuthorization.update(window)
        eventSource.publish(.windowChanged(window))
        let sleepUntil = time.sleepUntil
        expiryTask = Task { [weak self] in
            do { try await sleepUntil(expiresAt) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.expire(id)
        }
        return id
    }

    func cancel(_ id: PairingWindowID) throws {
        guard window?.id == id else { throw SendspinDeviceError.stalePairingWindow(id) }
        initAuthorization.revoke(id)
        for reservation in committedEmittingRounds where reservation.window == id {
            _ = failDynamicRound(reservation)
        }
        attempts = attempts.filter { $0.window != id }
        emittingRounds = emittingRounds.filter { $0.window != id }
        closeWindow()
        releaseHoldIfUnused()
    }

    func acknowledge(_ id: PairingOutputHoldID) throws {
        if let outputFailure {
            throw outputFailure
        }
        guard let hold, hold.id == id else { throw SendspinDeviceError.stalePairingOutputHold(id) }
        guard !hold.acknowledged else { return }
        self.hold = PairingOutputHoldSnapshot(id: id, acknowledged: true)
        eventSource.publish(.outputHoldChanged(self.hold))
    }

    #if DEBUG
        func completeInternalBarriersForTesting(_ id: PairingOutputHoldID) throws {
            guard hold?.id == id else { throw SendspinDeviceError.stalePairingOutputHold(id) }
            internalBarriersReady = true
            eventSource.publish(.outputHoldChanged(hold))
        }
    #endif

    func reserveInit(connection: UUID, attempt: PairingAttemptID, requiresOutputHold: Bool) -> PairingInitAuthorization.Reservation? {
        expireIfDue()
        guard !requiresOutputHold || (internalBarriersReady && hold?.acknowledged == true) else { return nil }
        return initAuthorization.reserve(connection: connection, attempt: attempt, requiresOutputHold: requiresOutputHold)
    }

    func beginDynamicRound(_ reservation: PairingInitAuthorization.Reservation) -> Bool {
        guard initAuthorization.isCommitted(reservation),
              window?.id == reservation.window || window == nil,
              window?.state != .exhausted else { return false }
        committedEmittingRounds.insert(reservation)
        return true
    }

    func failDynamicRound(_ reservation: PairingInitAuthorization.Reservation) -> Bool {
        committedEmittingRounds.remove(reservation)
        guard initAuthorization.consumeEmittedRound(reservation) else { return window?.state != .exhausted }
        guard let window, window.id == reservation.window else { return true }
        let count = window.failedDynamicRounds + 1
        self.window = PairingWindowSnapshot(
            id: window.id, expiresAt: window.expiresAt,
            state: count >= Int(dynamicPairingRoundLimit) ? .exhausted : window.state,
            failedStaticAttempts: window.failedStaticAttempts, failedDynamicRounds: count
        )
        initAuthorization.update(self.window)
        eventSource.publish(.windowChanged(self.window))
        return count < Int(dynamicPairingRoundLimit)
    }

    func finishInit(_ reservation: PairingInitAuthorization.Reservation, success: Bool = false, failedStatic: Bool = false) {
        let wasCommitted = initAuthorization.isCommitted(reservation)
        initAuthorization.end(reservation)
        if success {
            _ = initAuthorization.consumeEmittedRound(reservation)
            committedEmittingRounds.remove(reservation)
        } else {
            _ = failDynamicRound(reservation)
        }
        guard wasCommitted else {
            initAuthorization.end(reservation)
            releaseHoldIfUnused()
            return
        }
        initAuthorization.end(reservation)
        if let window, window.id == reservation.window {
            if success {
                closeWindow()
            } else if failedStatic {
                let count = window.failedStaticAttempts + 1
                self.window = PairingWindowSnapshot(
                    id: window.id, expiresAt: window.expiresAt,
                    state: count >= staticPairingWindowFailureLimit ? .exhausted : window.state,
                    failedStaticAttempts: count, failedDynamicRounds: window.failedDynamicRounds
                )
                initAuthorization.update(self.window)
                eventSource.publish(.windowChanged(self.window))
            }
        }
        releaseHoldIfUnused()
    }

    /// Production init and code delivery use initAuthorization reservations; leases serve runtime-only callers.
    func admit(connection: UUID, requiresOutputHold: Bool) -> Lease? {
        expireIfDue()
        guard let window, window.state == .open,
              owner == nil || owner == connection,
              !requiresOutputHold || (internalBarriersReady && hold?.acknowledged == true)
        else { return nil }
        let lease = Lease(window: window.id, connection: connection)
        owner = connection
        attempts.insert(lease)
        return lease
    }

    func beganEmittingRound(_ lease: Lease) {
        guard attempts.contains(lease) else { return }
        emittingRounds.insert(lease)
    }

    func failed(_ lease: Lease, flow: Flow) {
        emittingRounds.remove(lease)
        guard attempts.contains(lease), let window, window.id == lease.window else { return }
        let staticCount = window.failedStaticAttempts + (flow == .staticCode ? 1 : 0)
        let dynamicCount = window.failedDynamicRounds + (flow == .dynamicCode ? 1 : 0)
        let exhausted = staticCount >= staticPairingWindowFailureLimit || dynamicCount >= Int(dynamicPairingRoundLimit)
        self.window = PairingWindowSnapshot(
            id: window.id, expiresAt: window.expiresAt, state: exhausted ? .exhausted : .open,
            failedStaticAttempts: staticCount, failedDynamicRounds: dynamicCount
        )
        initAuthorization.update(self.window)
        eventSource.publish(.windowChanged(self.window))
    }

    func end(_ lease: Lease, reason: End) {
        guard attempts.contains(lease) else { return }
        if reason != .success, emittingRounds.contains(lease) {
            failed(lease, flow: .dynamicCode)
        }
        emittingRounds.remove(lease)
        attempts.remove(lease)
        if reason == .success, window?.id == lease.window {
            closeWindow()
        }
        releaseHoldIfUnused()
    }

    func disconnect(_ connection: UUID) {
        removeOutputParticipant(connection)
        initAuthorization.disconnect(connection)
        for reservation in committedEmittingRounds where reservation.connection == connection {
            _ = failDynamicRound(reservation)
        }
        for lease in attempts where lease.connection == connection {
            end(lease, reason: .cancelled)
        }
        if owner == connection {
            owner = nil
        }
        releaseHoldIfUnused()
    }

    func expire(_ id: PairingWindowID) {
        guard window?.id == id else { return }
        closeWindow()
        releaseHoldIfUnused()
    }

    func contains(_ lease: Lease) -> Bool {
        attempts.contains(lease)
    }

    func shutdown() {
        attempts.removeAll()
        emittingRounds.removeAll()
        if window != nil {
            closeWindow()
        }
        releaseHoldIfUnused()
        eventSource.finish()
    }

    private func expireIfDue() {
        if let window, time.now().rawMicroseconds >= window.expiresAt.rawMicroseconds {
            expire(window.id)
        }
    }

    private func closeWindow() {
        expiryTask?.cancel()
        expiryTask = nil
        window = nil
        initAuthorization.update(nil)
        owner = nil
        eventSource.publish(.windowChanged(nil))
    }

    private func releaseHoldIfUnused() {
        if !initAuthorization.hasCommittedAttempts {
            retainedAttemptHold = false
        }
        guard !dynamicOffered || window == nil, attempts.isEmpty,
              !initAuthorization.hasCommittedAttempts, hold != nil else { return }
        internalBarriersReady = false
        outputGeneration &+= 1
        guard !outputParticipants.isEmpty else {
            hold = nil
            eventSource.publish(.outputHoldChanged(nil))
            return
        }
        let generation = outputGeneration
        let participants = Array(outputParticipants.values)
        outputReleaseTask = Task {
            await outputOperations.acquireOperation()
            defer { outputOperations.releaseOperation() }
            guard outputGeneration == generation, !dynamicOffered || window == nil,
                  attempts.isEmpty, !initAuthorization.hasCommittedAttempts else { return }
            do {
                for participant in participants {
                    try await participant.apply(nil)
                    guard outputGeneration == generation else {
                        try await applyCurrentOutputParticipants()
                        return
                    }
                }
                hold = nil
                for participant in outputParticipants.values {
                    participant.close(nil)
                }
                for participant in participants {
                    await participant.complete()
                }
                guard outputGeneration == generation, hold == nil else { return }
                eventSource.publish(.outputHoldChanged(nil))
            } catch {
                if error is CancellationError, outputGeneration != generation {
                    return
                }
                outputFailure = error
                internalBarriersReady = false
                for participant in outputParticipants.values {
                    participant.close(participantHold)
                }
            }
        }
    }
}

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
    /// Static pairing code attempts, each counted when its `server/pair-auth` arrives.
    public let staticAttempts: Int
    /// Dynamic pairing code rounds, each counted when it begins with `server/pair-init`.
    public let dynamicRounds: Int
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
    nonisolated let initAuthorization: PairingInitAuthorization
    private nonisolated let eventSource = PairingDeviceEvents()
    nonisolated var events: AsyncStream<PairingDeviceEvent> {
        eventSource.subscribe()
    }

    private let time: PairingWindowTime
    private let lifetime: Duration
    private var expiryTask: Task<Void, Never>?
    private(set) var window: PairingWindowSnapshot?
    /// A closed window's final counts, kept while an attempt it committed is still in progress:
    /// that attempt's later rounds count against the same round limit. A new opening discards it.
    private(set) var closedWindow: PairingWindowSnapshot?
    private(set) var hold: PairingOutputHoldSnapshot? {
        didSet { synchronizeInitOutputAuthorization() }
    }

    private var countedStaticAttempts: Set<PairingInitAuthorization.Reservation> = []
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
        countedStaticAttempts.removeAll()
        closedWindow = nil
        expiryTask?.cancel()
        let id = PairingWindowID()
        let expiresAt = time.now().adding(lifetime)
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
        window = PairingWindowSnapshot(id: id, expiresAt: expiresAt, state: .open, staticAttempts: 0, dynamicRounds: 0)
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

    /// The window that authorized the reservation, open or closed with that attempt still in progress.
    private func countingWindow(for reservation: PairingInitAuthorization.Reservation) -> PairingWindowSnapshot? {
        [window, closedWindow].compactMap(\.self).first { $0.id == reservation.window }
    }

    /// The authorizing window counts a round when it begins, whether or not the host ever receives its code.
    /// Expiry keeps that count for a committed attempt; the round that reaches the limit still runs.
    func beginDynamicRound(_ reservation: PairingInitAuthorization.Reservation) -> PairingInitAuthorization.Receipt? {
        guard initAuthorization.isCommitted(reservation),
              let counting = countingWindow(for: reservation), counting.state != .exhausted else { return nil }
        let count = counting.dynamicRounds + 1
        let counted = PairingWindowSnapshot(
            id: counting.id, expiresAt: counting.expiresAt,
            state: count >= Int(dynamicPairingRoundLimit) ? .exhausted : counting.state,
            staticAttempts: counting.staticAttempts, dynamicRounds: count
        )
        if window?.id == counted.id {
            window = counted
            initAuthorization.update(counted)
            eventSource.publish(.windowChanged(counted))
        } else {
            closedWindow = counted
        }
        return initAuthorization.prepareRound(reservation)
    }

    /// Ends a failed round's code delivery; true only while its authorizing window admits another round.
    func failDynamicRound(_ reservation: PairingInitAuthorization.Reservation) -> Bool {
        initAuthorization.invalidateDelivery(reservation)
        guard let counting = countingWindow(for: reservation) else { return false }
        return counting.state != .exhausted
    }

    func receivedStaticAuth(_ reservation: PairingInitAuthorization.Reservation) {
        guard initAuthorization.isCommitted(reservation),
              countedStaticAttempts.insert(reservation).inserted,
              let window, window.id == reservation.window else { return }
        let count = window.staticAttempts + 1
        self.window = PairingWindowSnapshot(
            id: window.id, expiresAt: window.expiresAt,
            state: count >= staticPairingAttemptLimit ? .exhausted : window.state,
            staticAttempts: count, dynamicRounds: window.dynamicRounds
        )
        initAuthorization.update(self.window)
        eventSource.publish(.windowChanged(self.window))
    }

    func finishInit(_ reservation: PairingInitAuthorization.Reservation, success: Bool = false) {
        let wasCommitted = initAuthorization.isCommitted(reservation)
        countedStaticAttempts.remove(reservation)
        initAuthorization.invalidateDelivery(reservation)
        initAuthorization.end(reservation)
        if wasCommitted, success, let window, window.id == reservation.window {
            closeWindow()
        }
        discardClosedWindowIfUnused()
        releaseHoldIfUnused()
    }

    func disconnect(_ connection: UUID) {
        removeOutputParticipant(connection)
        initAuthorization.disconnect(connection)
        countedStaticAttempts = countedStaticAttempts.filter { $0.connection != connection }
        discardClosedWindowIfUnused()
        releaseHoldIfUnused()
    }

    private func discardClosedWindowIfUnused() {
        if let closedWindow, !initAuthorization.hasCommittedAttempts(in: closedWindow.id) {
            self.closedWindow = nil
        }
    }

    func expire(_ id: PairingWindowID) {
        guard window?.id == id else { return }
        closeWindow()
        releaseHoldIfUnused()
    }

    func shutdown() {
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
        if let window, initAuthorization.hasCommittedAttempts(in: window.id) {
            closedWindow = window
        }
        window = nil
        initAuthorization.update(nil)
        eventSource.publish(.windowChanged(nil))
    }

    private func releaseHoldIfUnused() {
        if !initAuthorization.hasCommittedAttempts {
            retainedAttemptHold = false
        }
        guard !dynamicOffered || window == nil,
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
                  !initAuthorization.hasCommittedAttempts else { return }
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

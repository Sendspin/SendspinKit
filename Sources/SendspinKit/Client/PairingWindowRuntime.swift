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

    private nonisolated let eventSource = PairingDeviceEvents()
    nonisolated var events: AsyncStream<PairingDeviceEvent> {
        eventSource.subscribe()
    }

    private let time: PairingWindowTime
    private let lifetime: Duration
    private var expiryTask: Task<Void, Never>?
    private(set) var window: PairingWindowSnapshot?
    private(set) var hold: PairingOutputHoldSnapshot?
    private var owner: UUID?
    private var attempts: Set<Lease> = []
    private var emittingRounds: Set<Lease> = []
    private var internalBarriersReady = false

    init(time: PairingWindowTime = PairingWindowTime(), lifetime: Duration = .seconds(300)) {
        self.time = time
        self.lifetime = lifetime
    }

    deinit {
        expiryTask?.cancel()
        eventSource.finish()
    }

    func open() -> PairingWindowID {
        expiryTask?.cancel()
        let id = PairingWindowID()
        let expiresAt = time.now().adding(lifetime)
        owner = nil
        internalBarriersReady = false
        hold = PairingOutputHoldSnapshot(id: PairingOutputHoldID(), acknowledged: false)
        eventSource.publish(.outputHoldChanged(hold))
        window = PairingWindowSnapshot(id: id, expiresAt: expiresAt, state: .open, failedStaticAttempts: 0, failedDynamicRounds: 0)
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
        attempts = attempts.filter { $0.window != id }
        emittingRounds = emittingRounds.filter { $0.window != id }
        closeWindow()
        releaseHoldIfUnused()
    }

    func acknowledge(_ id: PairingOutputHoldID) throws {
        guard let hold, hold.id == id else { throw SendspinDeviceError.stalePairingOutputHold(id) }
        guard !hold.acknowledged else { return }
        self.hold = PairingOutputHoldSnapshot(id: id, acknowledged: true)
        eventSource.publish(.outputHoldChanged(self.hold))
    }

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
        owner = nil
        eventSource.publish(.windowChanged(nil))
    }

    private func releaseHoldIfUnused() {
        guard window == nil, attempts.isEmpty, hold != nil else { return }
        internalBarriersReady = false
        hold = nil
        eventSource.publish(.outputHoldChanged(nil))
    }
}

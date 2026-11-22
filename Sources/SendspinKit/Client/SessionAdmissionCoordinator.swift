import Foundation

/// Owns admission facts independently of asynchronous event projection and teardown.
/// A successful transaction retires every loser before any transport effect starts.
final class SessionAdmissionCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [UUID: MultiServerAdmission.Candidate] = [:]
    private var retired: Set<UUID> = []
    private var inFlightInit: Set<UUID> = []
    private var lastPlaybackServerId: String?
    private var persistence: (any SendspinPersistenceProvider)?
    private var persistenceTask: Task<Void, Never>?

    func configurePersistence(_ provider: (any SendspinPersistenceProvider)?) {
        lock.withLock { persistence = provider }
    }

    private final class ConnectionReference {
        weak var value: SendspinConnection?
        init(_ value: SendspinConnection) {
            self.value = value
        }
    }

    private var connections: [UUID: ConnectionReference] = [:]

    func register(_ connection: SendspinConnection, serverId: String, activities: Set<Activity>) -> MultiServerAdmission.ActivationDecision {
        lock.withLock {
            let decision: MultiServerAdmission.ActivationDecision = if sessions[connection.admissionID] != nil {
                .admit(displacing: [])
            } else {
                admitLocked(id: connection.admissionID, serverId: serverId, activities: activities)
            }
            if case .admit = decision {
                connections[connection.admissionID] = ConnectionReference(connection)
            }
            return decision
        }
    }

    func disconnectRetired(_ ids: Set<UUID>) async {
        let losers = lock.withLock {
            ids.compactMap { connections.removeValue(forKey: $0)?.value }
        }
        for loser in losers {
            Task { await loser.displaceForAdmission() }
        }
    }

    func initializeLastPlayback(_ serverId: String?) {
        lock.withLock {
            if lastPlaybackServerId == nil {
                lastPlaybackServerId = serverId
            }
        }
    }

    func admit(id: UUID, serverId: String, activities: Set<Activity>) -> MultiServerAdmission.ActivationDecision {
        lock.withLock { admitLocked(id: id, serverId: serverId, activities: activities) }
    }

    private func admitLocked(id: UUID, serverId: String, activities: Set<Activity>) -> MultiServerAdmission.ActivationDecision {
        guard !retired.contains(id) else { return .reject }
        let incoming = MultiServerAdmission.Session(
            id: id, candidate: .init(serverId: serverId, activities: activities)
        )
        let decision = MultiServerAdmission.evaluate(
            incoming: incoming,
            admitted: sessions.map { .init(id: $0.key, candidate: $0.value) },
            isProvisional: sessions[id] == nil,
            lastPlaybackServerId: lastPlaybackServerId
        )
        guard case let .admit(displacing) = decision else { return decision }
        for loser in displacing {
            sessions.removeValue(forKey: loser)
            retired.insert(loser)
        }
        var admitted = incoming.candidate
        admitted.isPairingAttempt = inFlightInit.contains(id)
        sessions[id] = admitted
        if activities.contains(.playback) {
            lastPlaybackServerId = serverId
            let previous = persistenceTask
            let provider = persistence
            persistenceTask = Task {
                await previous?.value
                await provider?.saveLastPlayedServerId(serverId)
            }
        }
        return decision
    }

    /// Reserves the first init send against admission. A retired connection cannot
    /// start an attempt while its transport is awaiting graceful disconnection.
    func beginPairingInit(id: UUID) -> Bool {
        lock.withLock {
            guard var candidate = sessions[id], candidate.activities.contains(.pairing) else { return false }
            inFlightInit.insert(id)
            candidate.isPairingAttempt = true
            sessions[id] = candidate
            return true
        }
    }

    func endPairingAttempt(id: UUID) {
        lock.withLock { sessions[id]?.isPairingAttempt = inFlightInit.contains(id) }
    }

    func finishPairingInit(id: UUID, protectsCurrentAttempt: Bool) {
        lock.withLock {
            inFlightInit.remove(id)
            sessions[id]?.isPairingAttempt = protectsCurrentAttempt
        }
    }

    func retire(id: UUID) {
        lock.withLock {
            connections.removeValue(forKey: id)
            sessions.removeValue(forKey: id)
            retired.insert(id)
        }
    }

    func contains(id: UUID) -> Bool {
        lock.withLock { sessions[id] != nil }
    }
}

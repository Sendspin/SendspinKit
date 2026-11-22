import Foundation

enum PairingInitAuthorizationError: Error { case revoked }

final class PairingInitAuthorization: @unchecked Sendable {
    struct Reservation: Sendable, Hashable {
        let id = UUID()
        let window: PairingWindowID
        let connection: UUID
        let attempt: PairingAttemptID
        let requiresOutputHold: Bool
        let outputGeneration: UInt64
        let holdID: PairingOutputHoldID?
    }

    private let lock = NSRecursiveLock()
    private let now: @Sendable () -> PresentationInstant
    private var window: PairingWindowSnapshot?
    private var owner: UUID?
    private var outputGeneration: UInt64 = 0
    private var holdID: PairingOutputHoldID?
    private var outputReady = false

    func updateOutput(generation: UInt64, hold: PairingOutputHoldSnapshot?, ready: Bool) {
        lock.withLock {
            outputGeneration = generation
            holdID = hold?.id
            outputReady = ready && hold?.acknowledged == true
        }
    }

    private var reservations: Set<Reservation> = []
    private var committed: Set<Reservation> = []
    private var revoked: Set<Reservation> = []
    private var rounds: [Reservation: UUID] = [:]
    private var emitted: Set<Reservation> = []

    struct Receipt: Sendable, Equatable {
        let authorization: PairingInitAuthorization
        let reservation: Reservation
        let generation: UUID

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.authorization === rhs.authorization && lhs.generation == rhs.generation
        }

        var isValid: Bool {
            authorization.lock.withLock { authorization.valid(self) }
        }

        func deliver(_ body: () -> Void) {
            authorization.lock.withLock {
                guard authorization.valid(self) else { return }
                authorization.emitted.insert(reservation)
                body()
            }
        }
    }

    private func valid(_ receipt: Receipt) -> Bool {
        committed.contains(receipt.reservation) && rounds[receipt.reservation] == receipt.generation
    }

    func prepareRound(_ reservation: Reservation) -> Receipt? {
        lock.withLock {
            guard committed.contains(reservation), window?.state != .exhausted else { return nil }
            let generation = UUID()
            rounds[reservation] = generation
            return Receipt(authorization: self, reservation: reservation, generation: generation)
        }
    }

    func invalidateDelivery(_ reservation: Reservation) {
        lock.withLock { _ = rounds.removeValue(forKey: reservation) }
    }

    func consumeEmittedRound(_ reservation: Reservation) -> Bool {
        lock.withLock {
            rounds.removeValue(forKey: reservation)
            return emitted.remove(reservation) != nil
        }
    }

    func revokeAll() {
        lock.withLock {
            revoked.formUnion(committed)
            committed.removeAll()
            reservations.removeAll()
            rounds.removeAll()
            emitted.removeAll()
            owner = nil
        }
    }

    init(now: @escaping @Sendable () -> PresentationInstant) {
        self.now = now
    }

    func update(_ window: PairingWindowSnapshot?) {
        lock.withLock {
            if self.window?.id != window?.id {
                reservations.removeAll()
                owner = nil
            }
            self.window = window
        }
    }

    func reserve(connection: UUID, attempt: PairingAttemptID, requiresOutputHold: Bool = false) -> Reservation? {
        lock.withLock {
            guard let window, window.state == .open, now().rawMicroseconds < window.expiresAt.rawMicroseconds,
                  owner == nil || owner == connection,
                  !requiresOutputHold || outputReady else { return nil }
            let reservation = Reservation(
                window: window.id, connection: connection, attempt: attempt,
                requiresOutputHold: requiresOutputHold, outputGeneration: outputGeneration, holdID: holdID
            )
            reservations.insert(reservation)
            return reservation
        }
    }

    /// The synchronous admission reservation and window commitment precede any transport write.
    func commit(_ reservation: Reservation, admission: () -> Bool) -> Bool {
        lock.withLock {
            guard reservations.remove(reservation) != nil, let window, window.id == reservation.window,
                  window.state == .open, now().rawMicroseconds < window.expiresAt.rawMicroseconds,
                  owner == nil || owner == reservation.connection,
                  !reservation
                      .requiresOutputHold || (outputReady && reservation.outputGeneration == outputGeneration && reservation.holdID == holdID),
                  admission() else { return false }
            owner = reservation.connection
            committed.insert(reservation)
            return true
        }
    }

    var hasCommittedAttempts: Bool {
        lock.withLock { !committed.isEmpty }
    }

    func isCommitted(_ reservation: Reservation) -> Bool {
        lock.withLock { committed.contains(reservation) }
    }

    func isRevoked(_ reservation: Reservation) -> Bool {
        lock.withLock { revoked.contains(reservation) }
    }

    func revoke(_ window: PairingWindowID) {
        lock.withLock {
            revoked.formUnion(committed.filter { $0.window == window })
            reservations = reservations.filter { $0.window != window }
            committed = committed.filter { $0.window != window }
        }
    }

    func end(_ reservation: Reservation) {
        lock.withLock {
            reservations.remove(reservation)
            committed.remove(reservation)
            revoked.remove(reservation)
        }
    }

    func disconnect(_ connection: UUID) {
        lock.withLock {
            reservations = reservations.filter { $0.connection != connection }
            committed = committed.filter { $0.connection != connection }
            if owner == connection {
                owner = nil
            }
        }
    }
}

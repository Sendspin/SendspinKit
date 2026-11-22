import Foundation

final class PairingPresentationGate: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var hold: PairingOutputHoldID?
    private var validity = SessionValidityToken()

    var isHeld: Bool {
        lock.withLock { hold != nil }
    }

    func receipt() -> SessionValidityToken? {
        lock.withLock { hold == nil ? validity : nil }
    }

    @MainActor
    func project(_ receipt: SessionValidityToken?, _ operation: (Bool) -> Void) {
        lock.withLock {
            operation(hold == nil && receipt === validity)
        }
    }

    func transition(to hold: PairingOutputHoldID?) {
        lock.withLock {
            validity.invalidate()
            validity = SessionValidityToken()
            self.hold = hold
        }
    }

    func performIfUnheld(_ operation: (SessionValidityToken) -> Void) {
        lock.withLock {
            guard hold == nil else { return }
            operation(validity)
        }
    }
}

import Foundation
@testable import SendspinKit

extension SendspinConnection {
    func markPairingAttemptActiveForTesting() {
        pairingAttemptActive = true
    }

    func openAuthorizedPairingWindowForTesting(attemptID: PairingAttemptID) async throws {
        guard pairingAttemptID == attemptID else { throw SendspinClientError.stalePairingAttempt(attemptID) }
        _ = await pairingWindowRuntime.open()
        if let hold = await pairingWindowRuntime.hold {
            try await pairingWindowRuntime.acknowledge(hold.id)
            #if DEBUG
                try await pairingWindowRuntime.completeInternalBarriersForTesting(hold.id)
            #endif
        }
        await retryWindowPairingInit()
    }
}

@MainActor
extension SendspinClient {
    func openAuthorizedPairingWindowForTesting() async throws {
        _ = try await openPairingWindow()
        if let hold = await pairingOutputHold {
            try await acknowledgePairingOutputSuppressed(hold.id)
            #if DEBUG
                try await pairingWindowRuntime.completeInternalBarriersForTesting(hold.id)
            #endif
        }
    }

    func openAuthorizedPairingWindowForTesting(for attemptID: PairingAttemptID) async throws {
        let candidates = [connection, pairingConnection].compactMap(\.self)
        var current = false
        for candidate in candidates where await candidate.pairingAttemptID == attemptID {
            current = true
        }
        guard current else { throw SendspinClientError.stalePairingAttempt(attemptID) }
        _ = try await openPairingWindow()
        let hold = await pairingOutputHold
        if let hold {
            try await acknowledgePairingOutputSuppressed(hold.id)
            #if DEBUG
                try await pairingWindowRuntime.completeInternalBarriersForTesting(hold.id)
            #endif
        }
    }
}

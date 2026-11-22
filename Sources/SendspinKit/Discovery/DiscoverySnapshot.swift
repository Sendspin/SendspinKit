import Foundation
import Network
import os

struct DiscoveryService: Equatable, Sendable {
    let endpoint: NWEndpoint
    let metadata: [String: String]
}

struct DiscoverySnapshot: Sendable {
    let epoch: UUID
    let sequence: UInt64
    let services: [String: DiscoveryService]
}

final class DiscoveryCallbackSequence: Sendable {
    private let counter = OSAllocatedUnfairLock(initialState: UInt64(0))
    let epoch = UUID()

    /// Stamp before the actor hop so task scheduling cannot reverse browser history.
    func snapshot(_ services: [String: DiscoveryService]) -> DiscoverySnapshot {
        counter.withLock {
            $0 += 1
            return DiscoverySnapshot(epoch: epoch, sequence: $0, services: services)
        }
    }
}

struct DiscoveryResolution: Sendable {
    let epoch: UUID
    let generation: UUID
    let name: String
    let service: DiscoveryService
}

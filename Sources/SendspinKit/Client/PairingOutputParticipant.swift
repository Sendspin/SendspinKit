import Foundation

struct PairingOutputParticipant: Sendable {
    let close: @Sendable (PairingOutputHoldID?) -> Void
    let apply: @Sendable (PairingOutputHoldID?) async throws -> Void
    let complete: @Sendable () async -> Void
}

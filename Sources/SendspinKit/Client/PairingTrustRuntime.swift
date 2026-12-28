import Foundation

final class PairingTrustRuntime: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var records: [PairingRecord]?
    struct Ticket: Sendable {
        let version: UInt64
        let mutation: UUID?
    }

    private var version: UInt64 = 0
    private var mutations: Set<UUID> = []
    private var observers: [UUID: @Sendable () -> Void] = [:]

    func beginRead() -> Ticket {
        lock.withLock { Ticket(version: version, mutation: nil) }
    }

    @discardableResult
    func beginMutation() -> Ticket {
        lock.withLock {
            version &+= 1
            let id = UUID()
            mutations.insert(id)
            return Ticket(version: version, mutation: id)
        }
    }

    func complete(_ ticket: Ticket, records: [PairingRecord]?) {
        let callbacks = lock.withLock {
            if let id = ticket.mutation {
                guard mutations.remove(id) != nil else { return [@Sendable () -> Void]() }
            }
            if ticket.version == version, ticket.mutation != nil || mutations.isEmpty {
                self.records = records
                version &+= 1
            }
            return Array(observers.values)
        }
        for callback in callbacks {
            callback()
        }
    }

    func update(_ records: [PairingRecord], endingMutation _: Bool = false) {
        complete(beginRead(), records: records)
    }

    func synchronized<T>(_ operation: () throws -> T) rethrows -> T {
        try lock.withLock(operation)
    }

    func observe(_ callback: @escaping @Sendable () -> Void) -> UUID {
        lock.withLock {
            let id = UUID()
            observers[id] = callback
            return id
        }
    }

    func removeObserver(_ id: UUID) {
        _ = lock.withLock { observers.removeValue(forKey: id) }
    }

    func allows(category: PskCategory, pskId: String, serverId: String) -> Bool {
        lock.withLock { allowed(category: category, pskId: pskId, serverId: serverId) }
    }

    func applyIfAllowed(category: PskCategory, pskId: String, serverId: String, _ apply: () -> Void) -> Bool {
        lock.withLock {
            guard allowed(category: category, pskId: pskId, serverId: serverId) else { return false }
            apply()
            return true
        }
    }

    private func allowed(category: PskCategory, pskId: String, serverId: String) -> Bool {
        guard mutations.isEmpty, let records else { return false }
        if records.isEmpty {
            return true
        }
        return category == .longTerm && records.contains { $0.pskId == pskId && ($0.serverId == nil || $0.serverId == serverId) }
    }
}

actor TrustAwarePairingRecordStore: PairingRecordStore {
    let base: any PairingRecordStore
    nonisolated let trust: PairingTrustRuntime
    private let operations = AudioSubmissionGate()

    init(base: any PairingRecordStore, trust: PairingTrustRuntime) {
        self.base = base
        self.trust = trust
    }

    func refresh() async throws {
        await operations.acquireOperation()
        defer { operations.releaseOperation() }
        let ticket = trust.beginMutation()
        do {
            try await trust.complete(ticket, records: base.listRecords())
        } catch {
            trust.complete(ticket, records: nil)
            throw error
        }
    }

    func listRecords() async throws -> [PairingRecord] {
        await operations.acquireOperation()
        defer { operations.releaseOperation() }
        let ticket = trust.beginRead()
        do {
            let records = try await base.listRecords()
            trust.complete(ticket, records: records)
            return records
        } catch {
            trust.complete(ticket, records: nil)
            throw error
        }
    }

    private func mutate<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await operations.acquireOperation()
        defer { operations.releaseOperation() }
        let ticket = trust.beginMutation()
        do {
            let result = try await operation()
            try await trust.complete(ticket, records: base.listRecords())
            return result
        } catch {
            if let records = try? await base.listRecords() {
                trust.complete(ticket, records: records)
            } else {
                trust.complete(ticket, records: nil)
            }
            throw error
        }
    }

    func insertOrReplace(_ record: PairingRecord) async throws {
        try await mutate { try await self.base.insertOrReplace(record) }
    }

    struct ProtectionCleanupFailure: Error {
        let reconciliation: any Error
        let cleanup: any Error
    }

    func insertOrReplaceAndProtect(_ record: PairingRecord) async throws -> PairingRecordProtectionLease {
        await operations.acquireOperation()
        defer { operations.releaseOperation() }
        let ticket = trust.beginMutation()
        var obtained: PairingRecordProtectionLease?
        do {
            let lease = try await base.insertOrReplaceAndProtect(record)
            obtained = lease
            try await trust.complete(ticket, records: base.listRecords())
            return lease
        } catch {
            let reconciliation = error
            var cleanupFailure: (any Error)?
            if let obtained {
                do {
                    try await base.releaseProtection(obtained)
                } catch {
                    cleanupFailure = error
                }
            }
            let records = try? await base.listRecords()
            trust.complete(ticket, records: records)
            if let cleanupFailure {
                throw ProtectionCleanupFailure(reconciliation: reconciliation, cleanup: cleanupFailure)
            }
            throw reconciliation
        }
    }

    func remove(pskId: String) async throws {
        try await mutate { try await self.base.remove(pskId: pskId) }
    }

    func markUsed(pskId: String) async throws {
        try await mutate { try await self.base.markUsed(pskId: pskId) }
    }

    func acquireProtection(pskId: String, serverId: String?) async throws -> PairingRecordProtectionLease {
        try await base.acquireProtection(pskId: pskId, serverId: serverId)
    }

    func releaseProtection(_ lease: PairingRecordProtectionLease) async throws {
        try await base.releaseProtection(lease)
    }

    func storageAccounting() async throws -> PairingStorageAccounting? {
        try await base.storageAccounting()
    }

    func dynamicPairingRoundCount() async throws -> UInt32 {
        try await base.dynamicPairingRoundCount()
    }

    func reserveDynamicPairingRound(limit: UInt32) async throws -> DynamicPairingRoundReservation {
        try await base.reserveDynamicPairingRound(limit: limit)
    }

    func resetDynamicPairingBudget() async throws {
        try await base.resetDynamicPairingBudget()
    }
}

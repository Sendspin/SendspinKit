import Foundation
@testable import SendspinKit
import Testing

struct PairingTrustStoreTests {
    @Test(arguments: [false, true])
    func staleReadCannotReplaceDeviceCommit(_ fail: Bool) async throws {
        let device = SendspinDevice.ephemeral()
        let base = SuspendedTrustStore(base: DevicePairingRecordStore(device: device))
        let store = TrustAwarePairingRecordStore(base: base, trust: device.pairingTrust)
        await base.parkRead(fail: fail)
        let read = Task { try await store.refresh() }
        try #require(await waitUntil { await base.isParked })
        let serverId = Base64URL.encode(Data(repeating: 1, count: 32))
        let record = PairingRecord(psk: .generate(), serverId: serverId)
        try await device.insertOrReplace(record)
        #expect(try await device.listRecords() == [record])
        #expect(!device.pairingTrust.allows(category: .sentinel, pskId: Psk.sentinel.pskId, serverId: "server"))
        await base.resumeRead()
        _ = await read.result
        #expect(try await device.listRecords() == [record])
        #expect(device.pairingTrust.allows(category: .longTerm, pskId: record.pskId, serverId: serverId))
        #expect(!device.pairingTrust.allows(category: .sentinel, pskId: Psk.sentinel.pskId, serverId: "server"))
    }

    @Test(arguments: [false, true])
    func protectedInsertReleasesUnreturnedLease(_ releaseFails: Bool) async throws {
        let base = SuspendedTrustStore(base: InMemoryPairingRecordStore())
        let trust = PairingTrustRuntime()
        let store = TrustAwarePairingRecordStore(base: base, trust: trust)
        await base.failListsAfterInsert(releaseFails: releaseFails)
        let record = PairingRecord(psk: .generate(), serverId: nil)
        await #expect(throws: (any Error).self) {
            try await store.insertOrReplaceAndProtect(record)
        }
        #expect(await base.releaseCount == 1)
        #expect(try await base.actualRecords() == [record])
        #expect(!trust.allows(category: .sentinel, pskId: Psk.sentinel.pskId, serverId: "server"))
        try await base.remove(pskId: record.pskId)
        #expect(try await base.actualRecords().isEmpty)
    }
}

private actor SuspendedTrustStore: PairingRecordStore {
    enum Failure: Error {
        case list, release
    }

    let base: any PairingRecordStore
    var parked: CheckedContinuation<Void, Never>?
    var nextReadFailure: Bool?
    var isParked: Bool {
        parked != nil
    }

    var listFails = false
    var failAfterInsert = false
    var releaseFails = false
    var releaseCount = 0

    init(base: any PairingRecordStore) {
        self.base = base
    }

    func parkRead(fail: Bool) {
        nextReadFailure = fail
    }

    func resumeRead() {
        parked?.resume()
        parked = nil
    }

    func failListsAfterInsert(releaseFails: Bool) {
        failAfterInsert = true
        self.releaseFails = releaseFails
    }

    func listRecords() async throws -> [PairingRecord] {
        let records = try await base.listRecords()
        if let fail = nextReadFailure {
            nextReadFailure = nil
            await withCheckedContinuation { parked = $0 }
            if fail {
                throw Failure.list
            }
        }
        if listFails {
            throw Failure.list
        }
        return records
    }

    func actualRecords() async throws -> [PairingRecord] {
        try await base.listRecords()
    }

    func insertOrReplace(_ record: PairingRecord) async throws {
        try await base.insertOrReplace(record)
    }

    func insertOrReplaceAndProtect(_ record: PairingRecord) async throws -> PairingRecordProtectionLease {
        let lease = try await base.insertOrReplaceAndProtect(record)
        listFails = failAfterInsert
        return lease
    }

    func remove(pskId: String) async throws {
        try await base.remove(pskId: pskId)
    }

    func markUsed(pskId: String) async throws {
        try await base.markUsed(pskId: pskId)
    }

    func acquireProtection(pskId: String, serverId: String?) async throws -> PairingRecordProtectionLease {
        try await base.acquireProtection(pskId: pskId, serverId: serverId)
    }

    func releaseProtection(_ lease: PairingRecordProtectionLease) async throws {
        releaseCount += 1
        try await base.releaseProtection(lease)
        if releaseFails {
            throw Failure.release
        }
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

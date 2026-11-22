import Foundation

extension SendspinClient {
    public var pairingEvents: AsyncStream<PairingDeviceEvent> {
        pairingWindowRuntime.events
    }

    public var pairingWindow: PairingWindowSnapshot? {
        get async { await pairingWindowRuntime.window }
    }

    public var pairingOutputHold: PairingOutputHoldSnapshot? {
        get async { await pairingWindowRuntime.hold }
    }

    public func openPairingWindow() async throws -> PairingWindowID {
        try requireOpen()
        if let ownedDevice {
            return try await ownedDevice.openPairingWindow()
        }
        return await pairingWindowRuntime.open()
    }

    public func cancelPairingWindow(_ id: PairingWindowID) async throws {
        try requireOpen()
        try await pairingWindowRuntime.cancel(id)
    }

    public func acknowledgePairingOutputSuppressed(_ id: PairingOutputHoldID) async throws {
        try requireOpen()
        try await pairingWindowRuntime.acknowledge(id)
    }
}

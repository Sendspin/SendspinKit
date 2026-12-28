import Foundation

extension SendspinClient {
    func attachPairingOutputRuntime() async throws {
        guard let configuration = pairingConfiguration?.runtime else { return }
        if let ownedDevice, let deviceLease {
            try await ownedDevice.attachPairingConfiguration(configuration, lease: deviceLease)
        } else {
            try await configuration.attachOutputRuntime(pairingWindowRuntime)
        }
    }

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
        try await attachPairingOutputRuntime()
        if let ownedDevice {
            return try await ownedDevice.openPairingWindow()
        }
        return try await pairingWindowRuntime.openWithOutputBarriers()
    }

    public func cancelPairingWindow(_ id: PairingWindowID) async throws {
        try requireOpen()
        try await pairingWindowRuntime.cancel(id)
        try await pairingWindowRuntime.awaitOutputTransition()
    }

    public func acknowledgePairingOutputSuppressed(_ id: PairingOutputHoldID) async throws {
        try requireOpen()
        try await pairingWindowRuntime.acknowledge(id)
    }
}

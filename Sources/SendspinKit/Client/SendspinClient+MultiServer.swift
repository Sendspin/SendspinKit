import Foundation

extension SendspinClient {
    enum ArbitrationDecision: Equatable {
        case switchToNew
        case keepExisting
    }

    nonisolated static func arbitrate(
        incoming: MultiServerAdmission.Candidate,
        existing: MultiServerAdmission.Candidate,
        lastPlaybackServerId: String?
    ) -> ArbitrationDecision {
        switch MultiServerAdmission.arbitrate(incoming: incoming, existing: existing, lastPlaybackServerId: lastPlaybackServerId) {
        case .acceptIncoming: .switchToNew
        case .keepExisting: .keepExisting
        }
    }

    @MainActor
    func handleCompetingConnection(
        _ transport: any SendspinTransport,
        ownership: AdvertisingTransportOwnership? = nil,
        afterAcceptance: (@Sendable () async -> Void)? = nil
    ) async throws {
        // One provisional competing handshake is permitted at a time. Its bounded
        // activation wait releases this slot; admitted sessions remain independent.
        guard !arbitrationInProgress else {
            await transport.disconnect()
            return
        }
        arbitrationInProgress = true
        defer { arbitrationInProgress = false }
        let epoch = sessionEpoch
        do {
            await preparePairingConfiguration()
            let negotiation = try await makeSessionFormatNegotiation()
            let runtimeConfiguration = await pairingRuntimeConfiguration()
            guard !isTerminated, sessionEpoch == epoch else {
                await transport.disconnect()
                return
            }
            let outcome = try await HandshakeDriver.establish(
                on: transport,
                configuration: HandshakeDriver.Configuration(
                    identity: identity,
                    candidates: pairingCandidates(),
                    clientHello: buildClientHelloPayload(
                        effectivePlayerFormats: negotiation.effectivePlayerFormats,
                        configuration: runtimeConfiguration
                    ),
                    supportedRoles: roleSet,
                    unpairedAccessEnabled: runtimeConfiguration.unpairedAccessEnabled,
                    settingsRuntime: settingsRuntime,
                    pairingStore: pairingConfiguration?.store
                ),
                phaseTimeout: handshakeTimeout, activationSleep: activationSleep
            )
            await setupConnection(
                with: transport, outcome: outcome, negotiation: negotiation,
                runtimeConfiguration: runtimeConfiguration, setupEpoch: epoch,
                ownership: ownership, afterAcceptance: afterAcceptance
            )
        } catch {
            await transport.disconnect()
            throw error
        }
    }
}

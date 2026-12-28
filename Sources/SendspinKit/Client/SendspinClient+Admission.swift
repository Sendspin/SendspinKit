import Foundation

@MainActor
extension SendspinClient {
    func setupOwnsConnection(_ candidate: SendspinConnection, validity: SessionValidityToken) -> Bool {
        !isTerminated && !Task.isCancelled && validity.isValid
            && admissionCoordinator.contains(id: candidate.admissionID)
            && ((connection === candidate && sessionValidity === validity)
                || (pairingConnection === candidate && pairingSessionValidity === validity))
    }

    func abandonSetup(_ candidate: SendspinConnection, validity: SessionValidityToken) async {
        admissionCoordinator.retire(id: candidate.admissionID)
        validity.invalidate()
        if connection === candidate {
            _ = retireSession()
        }
        if pairingConnection === candidate {
            _ = detachPairingConnection()
        }
        await candidate.shutdown()
    }

    func parkPrimaryForAdmission() {
        precondition(pairingConnection == nil)
        pairingConnection = connection
        pairingConnectionDrainTask = drainConnectionEventsTask
        pairingSessionValidity = sessionValidity
        pairingDataDelivery = primaryDataDelivery
        pairingActivationGate = primaryActivationGate
        primaryDataDelivery?.park()
        connection = nil
        drainConnectionEventsTask = nil
        sessionValidity = nil
        primaryDataDelivery = nil
        primaryActivationGate = nil
    }

    func observeAdmissionActivations(from gate: ConnectionActivationGate, connection candidate: SendspinConnection) {
        Task { @MainActor [weak self] in
            for await proposal in gate.requests {
                guard let self, !isTerminated, admissionCoordinator.contains(id: candidate.admissionID),
                      connection === candidate || pairingConnection === candidate else {
                    gate.resolve(proposal.token, verdict: .reject(.concurrentAttempt))
                    continue
                }
                if let side = pairingConnection, !admissionCoordinator.contains(id: side.admissionID) {
                    _ = detachPairingConnection()
                }
                if let primary = connection, !admissionCoordinator.contains(id: primary.admissionID) {
                    _ = retireSession()
                }
                if pairingConnection === candidate, proposal.activities.contains(.playback) || connection == nil {
                    let presentationValidity = pairingPresentationGate.receipt()
                    let snapshot = await candidate.projectionSnapshot()
                    guard !isTerminated, admissionCoordinator.contains(id: candidate.admissionID), pairingConnection === candidate else {
                        gate.resolve(proposal.token, verdict: .reject(.concurrentAttempt))
                        continue
                    }
                    let oldPrimary = connection
                    let oldDrain = drainConnectionEventsTask
                    let oldValidity = sessionValidity
                    let oldDelivery = primaryDataDelivery
                    let oldGate = primaryActivationGate
                    connection = candidate
                    drainConnectionEventsTask = pairingConnectionDrainTask
                    sessionValidity = pairingSessionValidity
                    primaryDataDelivery = pairingDataDelivery
                    primaryActivationGate = pairingActivationGate
                    pairingConnection = oldPrimary
                    pairingConnectionDrainTask = oldDrain
                    pairingSessionValidity = oldValidity
                    pairingDataDelivery = oldDelivery
                    pairingActivationGate = oldGate
                    oldDelivery?.park()
                    primaryDataDelivery?.promoteToPrimary()
                    applyPromotedProjection(snapshot, presentationValidity: presentationValidity)
                    updateConnectionState(.connected)
                    sessionEpoch += 1
                }
                gate.resolve(proposal.token, verdict: .admit)
            }
        }
    }
}

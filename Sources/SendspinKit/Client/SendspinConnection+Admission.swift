import Foundation

extension SendspinConnection {
    func activationIsCurrent(_ generation: UInt64) -> Bool {
        activationGeneration == generation && !shuttingDown && admissionCoordinator?.contains(id: admissionID) != false
    }

    func coordinateActivation(_ nextActivities: Set<Activity>) async -> Bool {
        guard let admissionCoordinator else { return true }
        let decision = admissionCoordinator.admit(
            id: admissionID, serverId: currentServerId ?? "", activities: nextActivities
        )
        guard case let .admit(displacing) = decision else {
            await rejectAdmission(declaresPairing: nextActivities.contains(.pairing))
            return false
        }
        await admissionCoordinator.disconnectRetired(displacing)
        guard admissionCoordinator.contains(id: admissionID), !shuttingDown else { return false }
        if let activationGate {
            let verdict = await activationGate.request(activities: nextActivities, activeRoles: activeRoles)
            guard case .admit = verdict else { return false }
        }
        return admissionCoordinator.contains(id: admissionID) && !shuttingDown
    }

    func rejectAdmission(declaresPairing: Bool) async {
        admissionCoordinator?.retire(id: admissionID)
        if declaresPairing {
            try? await sendWrapped(
                PairAbortMessage(payload: PairAbortPayload(reason: .concurrentAttempt)),
                bypassRehandshakeGate: awaitingRehandshakeActivation
            )
        } else {
            try? await sendWrapped(
                ClientGoodbyeMessage(payload: GoodbyePayload(reason: .concurrentAttempt)),
                bypassRehandshakeGate: awaitingRehandshakeActivation
            )
        }
        shuttingDown = true
        disconnectReason = .explicit(.concurrentAttempt)
        activationGate?.cancel()
        await closeTransport()
    }

    func displaceForAdmission() async {
        guard !shuttingDown else { return }
        shuttingDown = true
        disconnectReason = .explicit(.anotherServer)
        activationGate?.cancel()
        if activities.contains(.pairing) {
            try? await sendWrapped(
                PairAbortMessage(payload: PairAbortPayload(reason: .concurrentAttempt)),
                bypassRehandshakeGate: awaitingRehandshakeActivation
            )
        } else {
            try? await sendWrapped(
                ClientGoodbyeMessage(payload: GoodbyePayload(reason: .anotherServer)),
                bypassRehandshakeGate: awaitingRehandshakeActivation
            )
        }
        await closeTransport()
    }
}

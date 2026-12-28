import Foundation
@testable import SendspinKit
import Testing

@Suite("Complete multi-server admission policy")
struct MultiServerAdmissionPolicyTests {
    private typealias Policy = MultiServerAdmission
    private static let incomingID = UUID()
    private static let firstID = UUID()
    private static let secondID = UUID()

    struct Scenario: Sendable {
        let name: String
        let incoming: Set<Activity>
        let holders: [Set<Activity>]
        var protectedHolder: Int?
        var provisional = true
        var incomingAlreadyAdmitted = false
        var lastPlayback: String?
        /// Nil means rejection, otherwise these holder indices must be displaced.
        let displaced: Set<Int>?
    }

    static let scenarios: [Scenario] = [
        .init(name: "first empty admission", incoming: [], holders: [], displaced: []),
        .init(name: "empty below cap preserves empty", incoming: [], holders: [[]], displaced: []),
        .init(name: "pairing coexists with playback", incoming: [.pairing], holders: [[.playback]], displaced: []),
        .init(name: "playback coexists with pairing", incoming: [.playback], holders: [[.pairing]], displaced: []),
        .init(name: "nonconflicting protected holder survives", incoming: [.playback], holders: [[.pairing]], protectedHolder: 0, displaced: []),
        .init(name: "equal playback displaces only playback", incoming: [.playback], holders: [[.playback], [.pairing]], displaced: [0]),
        .init(name: "equal pairing displaces only pairing", incoming: [.pairing], holders: [[.playback], [.pairing]], displaced: [1]),
        .init(name: "combined wins both conflicts", incoming: [.playback, .pairing], holders: [[.playback], [.pairing]], displaced: [0, 1]),
        .init(
            name: "losing second conflict displaces nobody",
            incoming: [.playback, .pairing],
            holders: [[.playback], [.pairing]],
            protectedHolder: 1,
            displaced: nil
        ),
        .init(
            name: "losing first conflict displaces nobody",
            incoming: [.playback, .pairing],
            holders: [[.pairing], [.playback]],
            protectedHolder: 0,
            displaced: nil
        ),
        .init(name: "pairing loses to combined rank", incoming: [.pairing], holders: [[.playback, .pairing]], displaced: nil),
        .init(name: "playback ties combined rank", incoming: [.playback], holders: [[.playback, .pairing]], displaced: [0]),
        .init(name: "pending pairing is displaceable", incoming: [.pairing], holders: [[.pairing]], displaced: [0]),
        .init(name: "active pairing attempt is protected", incoming: [.pairing], holders: [[.pairing]], protectedHolder: 0, displaced: nil),
        .init(name: "cap without empty rejects", incoming: [], holders: [[.playback], [.pairing]], displaced: nil),
        .init(name: "cap combined plus empty reclaims empty", incoming: [.pairing], holders: [[.playback], []], displaced: [1]),
        .init(name: "cap conflicts do not also displace empty", incoming: [.playback], holders: [[.playback], []], displaced: [0]),
        .init(name: "cap displaces every empty holder", incoming: [.playback], holders: [[], []], displaced: [0, 1]),
        .init(name: "empty cap no last rejects", incoming: [], holders: [[], []], displaced: nil),
        .init(name: "empty cap incoming last wins", incoming: [], holders: [[], []], lastPlayback: "incoming", displaced: [0, 1]),
        .init(name: "empty cap incumbent last rejects", incoming: [], holders: [[], []], lastPlayback: "holder0", displaced: nil),
        .init(name: "empty cap unrelated last rejects", incoming: [], holders: [[], []], lastPlayback: "other", displaced: nil),
        .init(name: "protected empty cap rejects", incoming: [.playback], holders: [[], []], protectedHolder: 1, displaced: nil),
        .init(
            name: "admitted empty at cap does not reclaim",
            incoming: [],
            holders: [[.playback]],
            provisional: false,
            incomingAlreadyAdmitted: true,
            displaced: []
        ),
        .init(
            name: "admitted escalation excludes itself",
            incoming: [.playback],
            holders: [[.playback]],
            provisional: false,
            incomingAlreadyAdmitted: true,
            displaced: [0]
        ),
        .init(
            name: "admitted combined escalation displaces other",
            incoming: [.playback, .pairing],
            holders: [[.pairing]],
            provisional: false,
            incomingAlreadyAdmitted: true,
            displaced: [0]
        ),
        .init(
            name: "admitted losing escalation rejects",
            incoming: [.pairing],
            holders: [[.playback, .pairing]],
            provisional: false,
            incomingAlreadyAdmitted: true,
            displaced: nil
        ),
        .init(
            name: "admitted deescalation preserves other",
            incoming: [],
            holders: [[.pairing]],
            provisional: false,
            incomingAlreadyAdmitted: true,
            displaced: []
        )
    ]

    @Test("Named conflict and capacity scenarios", arguments: scenarios)
    func namedPolicyScenarios(_ scenario: Scenario) {
        let ids = [Self.firstID, Self.secondID]
        var admitted = scenario.holders.enumerated().map { index, activities in
            session(ids[index], server: "holder\(index)", activities: activities, protected: scenario.protectedHolder == index)
        }
        if scenario.incomingAlreadyAdmitted {
            // Old combined activities and protection must not conflict with oneself.
            admitted.append(session(Self.incomingID, server: "incoming", activities: [.playback, .pairing], protected: true))
        }
        let decision = Policy.evaluate(
            incoming: session(Self.incomingID, server: "incoming", activities: scenario.incoming),
            admitted: admitted,
            isProvisional: scenario.provisional,
            lastPlaybackServerId: scenario.lastPlayback
        )
        let expected: Policy.ActivationDecision = scenario.displaced.map {
            .admit(displacing: Set($0.map { ids[$0] }))
        } ?? .reject
        #expect(decision == expected, "\(scenario.name)")
    }

    struct ActivityCase: Sendable {
        let activities: Set<Activity>
        /// Independent pairwise result by holder index: empty, pairing, playback, combined.
        let wins: [Bool]
    }

    static let activityCases: [ActivityCase] = [
        .init(activities: [], wins: [false, false, false, false]),
        .init(activities: [.pairing], wins: [true, true, false, false]),
        .init(activities: [.playback], wins: [true, true, true, true]),
        .init(activities: [.playback, .pairing], wins: [true, true, true, true])
    ]

    @Test("All activity pairs and actual attempt protection", arguments: activityCases, [false, true])
    func activityAndProtectionMatrix(_ incoming: ActivityCase, protected: Bool) {
        for (index, holder) in Self.activityCases.enumerated() {
            let conflict = !incoming.activities.isDisjoint(with: holder.activities)
            let expected: Policy.ActivationDecision = if !conflict {
                .admit(displacing: [])
            } else if incoming.wins[index], !protected {
                .admit(displacing: [Self.firstID])
            } else {
                .reject
            }
            #expect(Policy.evaluate(
                incoming: session(Self.incomingID, server: "incoming", activities: incoming.activities),
                admitted: [session(Self.firstID, server: "holder", activities: holder.activities, protected: protected)],
                isProvisional: true,
                lastPlaybackServerId: nil
            ) == expected)
        }
    }

    @Test("Every valid two-holder arrangement and protection mask", arguments: activityCases)
    func twoHolderMatrix(_ incoming: ActivityCase) {
        // Indices refer to the independent rank table, not production rank values.
        let arrangements = [(0, 0), (0, 1), (1, 0), (0, 2), (2, 0), (0, 3), (3, 0), (1, 2), (2, 1)]
        let ids = [Self.firstID, Self.secondID]
        for (first, second) in arrangements {
            for mask in 0 ..< (1 << Policy.sessionCapacity) {
                let holderIndices = [first, second]
                let holders = holderIndices.enumerated().map { offset, index in
                    session(
                        ids[offset],
                        server: "holder\(offset)",
                        activities: Self.activityCases[index].activities,
                        protected: mask & (1 << offset) != 0
                    )
                }
                let activityConflicts = holderIndices.enumerated().filter {
                    !incoming.activities.isDisjoint(with: Self.activityCases[$0.element].activities)
                }.map(\.offset)
                let conflicts = activityConflicts.isEmpty
                    ? holderIndices.indices.filter { holderIndices[$0] == 0 }
                    : activityConflicts
                let winsAll = !conflicts.isEmpty && conflicts.allSatisfy {
                    incoming.wins[holderIndices[$0]] && mask & (1 << $0) == 0
                }
                let expected: Policy.ActivationDecision = winsAll
                    ? .admit(displacing: Set(conflicts.map { ids[$0] })) : .reject
                #expect(Policy.evaluate(
                    incoming: session(Self.incomingID, server: "incoming", activities: incoming.activities),
                    admitted: holders, isProvisional: true, lastPlaybackServerId: nil
                ) == expected)
                #expect(Policy.evaluate(
                    incoming: session(Self.incomingID, server: "incoming", activities: incoming.activities),
                    admitted: holders.reversed(), isProvisional: true, lastPlaybackServerId: nil
                ) == expected)
            }
        }
    }

    @Test("Connection identity is distinct from server identity")
    func sameServerDoesNotExcludeDifferentConnection() {
        let incoming = session(Self.incomingID, server: "same", activities: [.playback])
        let holder = session(Self.firstID, server: "same", activities: [.playback])
        #expect(Policy.evaluate(incoming: incoming, admitted: [holder], isProvisional: true, lastPlaybackServerId: nil)
            == .admit(displacing: [Self.firstID]))
        let emptyIncoming = session(Self.incomingID, server: "same", activities: [])
        let empties = [Self.firstID, Self.secondID].map { session($0, server: "same", activities: []) }
        #expect(Policy.evaluate(incoming: emptyIncoming, admitted: empties, isProvisional: true, lastPlaybackServerId: "same")
            == .admit(displacing: [Self.firstID, Self.secondID]))
        let protected = session(Self.firstID, server: "same", activities: [.pairing], protected: true)
        let playback = session(Self.secondID, server: "other", activities: [.playback])
        #expect(Policy.evaluate(incoming: emptyIncoming, admitted: [protected, playback], isProvisional: true, lastPlaybackServerId: nil)
            == .admit(displacing: [Self.firstID]))
        #expect(Policy.evaluate(incoming: emptyIncoming, admitted: [protected, playback], isProvisional: false, lastPlaybackServerId: nil)
            == .admit(displacing: []))
    }

    private func session(_ id: UUID, server: String, activities: Set<Activity>, protected: Bool = false) -> Policy.Session {
        Policy.Session(id: id, candidate: Policy.Candidate(serverId: server, activities: activities, isPairingAttempt: protected))
    }
}

@testable import SendspinKit
import Testing

struct ClientAdvertiserUpgradeMarkerTests {
    @Test("Upgrade marker requires exactly one matching field and value")
    func validatesMarker() {
        let marker = (clientAdvertiserUpgradeHeader, clientAdvertiserUpgradeAcceptedValue)
        #expect(clientAdvertiserHasAcceptedUpgrade([marker]))
        #expect(clientAdvertiserHasAcceptedUpgrade([(clientAdvertiserUpgradeHeader.lowercased(), marker.1)]))
        #expect(clientAdvertiserHasAcceptedUpgrade([("Unrelated", "value"), marker]))
        #expect(!clientAdvertiserHasAcceptedUpgrade(nil))
        #expect(!clientAdvertiserHasAcceptedUpgrade([]))
        #expect(!clientAdvertiserHasAcceptedUpgrade([("Unrelated", marker.1)]))
        #expect(!clientAdvertiserHasAcceptedUpgrade([(marker.0, "rejected")]))
        #expect(!clientAdvertiserHasAcceptedUpgrade([marker, marker]))
        #expect(!clientAdvertiserHasAcceptedUpgrade([marker, (marker.0.lowercased(), "rejected")]))
        #expect(!clientAdvertiserHasAcceptedUpgrade([(marker.0, "rejected"), marker]))
        #expect(!clientAdvertiserHasAcceptedUpgrade([(marker.0, marker.1 + ", rejected")]))
    }
}

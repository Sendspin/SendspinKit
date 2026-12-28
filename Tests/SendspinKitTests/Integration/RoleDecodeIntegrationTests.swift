import Foundation
@testable import SendspinKit
import Testing

struct RoleDecodeIntegrationTests {
    @Test(arguments: ["null", "7", "[]", #"{"codec":"invalid","sample_rate":-1}"#, #"{"command":"invalid","volume":999}"#])
    func inactiveRoleScalarIsIgnoredBeforeDecode(_ ignored: String) async throws {
        let replacement = VersionedRole(role: VersionedRole.playerV1.role, version: "_inactive")
        let fixture = try await makeEstablishedConnection(
            activities: [.playback], activeRoles: [.metadataV1, .artworkV1, replacement],
            roles: [.metadataV1, .artworkV1, .playerV1, replacement]
        )
        let connection = fixture.connection
        await fixture.server.injectText(
            #"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"Accepted"},"controller":\#(ignored),"color":\#(ignored)}}"#
        )
        #expect(await waitUntil { await connection.currentMetadata?.title == "Accepted" })
        await fixture.server.injectText(
            #"{"type":"stream/start","payload":{"server_transmitted":0,"artwork":{"channels":[]},"player":\#(ignored),"visualizer":\#(ignored)}}"#
        )
        #expect(await waitUntil { await connection.artworkStreamActive })
        await fixture.server.injectText(
            #"{"type":"server/command","payload":{"player":\#(ignored)}}"#
        )
        await fixture.server.injectText(
            #"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"After command"}}}"#
        )
        #expect(await waitUntil { await connection.currentMetadata?.title == "After command" })
        #expect(await fixture.connection.currentVolume == 100)
        #expect(await fixture.connection.playerStreamActive == false)
        #expect(await fixture.connection.visualizerStreamActive == false)
        #expect(await fixture.connection.currentControllerState == nil)
        await fixture.connection.shutdown()
    }

    @Test
    func mixedActiveAndInactivePayloadAppliesOnlyActive() async throws {
        let fixture = try await makeEstablishedConnection(
            activities: [.playback], activeRoles: [.playerV1], playerFormats: [stereoPCMFixtureFormat()],
            advertisedCommands: [.volume]
        )
        let connection = fixture.connection
        await fixture.server.injectText(
            #"{"type":"server/command","payload":{"player":{"command":"volume","volume":37},"source":[false]}}"#
        )
        #expect(await waitUntil { await connection.currentVolume == 37 })
        await fixture.server.injectText(
            #"{"type":"stream/start","payload":{"server_transmitted":0,"player":{"codec":"pcm","sample_rate":44100,"channels":2,"bit_depth":16},"#
                + #""artwork":false,"visualizer":[null]}}"#
        )
        #expect(await waitUntil { await connection.playerStreamActive })
        #expect(await fixture.connection.artworkStreamActive == false)
        #expect(await fixture.connection.visualizerStreamActive == false)
        await fixture.connection.shutdown()
    }

    @Test
    func noPlaybackIgnoresMalformedStreamObjectsButKeepsArtwork() async throws {
        let fixture = try await makeEstablishedConnection(
            activities: [], activeRoles: [.playerV1, .artworkV1, .visualizerV1], roles: [.playerV1, .artworkV1, .visualizerV1]
        )
        let connection = fixture.connection
        await fixture.server.injectText(
            #"{"type":"stream/start","payload":{"server_transmitted":0,"player":"invalid","visualizer":[false],"artwork":{"channels":[]}}}"#
        )
        #expect(await waitUntil { await connection.artworkStreamActive })
        #expect(await fixture.connection.playerStreamActive == false)
        #expect(await fixture.connection.visualizerStreamActive == false)
        await fixture.connection.shutdown()
    }
}

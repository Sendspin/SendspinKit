import Foundation
@testable import SendspinKit
import Testing

struct CurrentWireValidationTests {
    @Test(arguments: [
        #"{"metadata":null}"#,
        #"{"metadata":{"title":"missing timestamp"}}"#,
        #"{"metadata":{"timestamp":0,"title":null}}"#,
        #"{"controller":{"volume":10,"muted":false,"repeat":"off","shuffle":false}}"#,
        #"{"controller":{"supported_commands":[],"muted":false,"repeat":"off","shuffle":false}}"#,
        #"{"controller":{"supported_commands":[],"volume":10,"repeat":"off","shuffle":false}}"#,
        #"{"controller":{"supported_commands":[],"volume":10,"muted":false,"shuffle":false}}"#,
        #"{"controller":{"supported_commands":[],"volume":10,"muted":false,"repeat":"off"}}"#,
        #"{"controller":{"supported_commands":["seek"],"volume":10,"muted":false,"repeat":"off","shuffle":false}}"#,
        #"{"controller":{"supported_commands":[],"volume":10,"muted":false,"repeat":"off","shuffle":false,"seek_max_ms":null}}"#,
        #"{"color":{"timestamp":0,"primary":null}}"#,
        #"{"metadata":{"timestamp":0,"year":-1}}"#,
        #"{"metadata":{"timestamp":0,"progress":{"track_progress":-1,"track_duration":0,"playback_speed":0}}}"#,
        #"{"metadata":{"timestamp":0,"progress":{"track_progress":0,"track_duration":-1,"playback_speed":0}}}"#,
        #"{"metadata":{"timestamp":0,"progress":{"track_progress":0,"track_duration":0,"playback_speed":-1}}}"#,
        #"{"controller":{"supported_commands":[],"volume":10,"muted":false,"repeat":"off","shuffle":false,"seek_max_ms":-1}}"#,
        #"{"metadata":{"timestamp":0,"title":"first","title":"last"}}"#,
        #"{"metadata":{"timestamp":0,"title":"first","\u0074itle":"last"}}"#
    ])
    func invalidRecognizedFieldsCloseEncryptedConnection(_ payload: String) async throws {
        let fixture = try await makeEstablishedConnection(
            activeRoles: [.metadataV1, .controllerV1, .colorV1],
            roles: [.metadataV1, .controllerV1, .colorV1]
        )
        await fixture.server.injectText("{\"type\":\"\(ServerStateMessage.typeString)\",\"payload\":\(payload)}")
        #expect(await waitUntil { await fixture.connection.disconnectReason == .incompatibleServer })
        await fixture.connection.shutdown()
    }

    @Test
    func integralNumbersUnknownNullsAndPlainTextAreAccepted() async throws {
        let fixture = try await makeEstablishedConnection(
            activeRoles: [.metadataV1, .controllerV1], roles: [.metadataV1, .controllerV1]
        )
        await fixture.server
            .injectText(
                #"""
                {"type":"server/state","payload":{"unknown":null,
                "metadata":{"timestamp":0.0,"title":"a\u0000\u001f\u007f\u009fb","unrecognized":null},
                "controller":{"supported_commands":["seek"],"volume":37.0,"muted":false,
                "repeat":"off","shuffle":false,"seek_max_ms":1000.0},"color":false}}
                """#
            )
        #expect(await waitUntil { await fixture.connection.currentMetadata?.title == "ab" })
        #expect(await fixture.connection.currentControllerState?.volume == 37)
        #expect(await fixture.connection.currentControllerState?.seekMaxMs == 1_000)
        #expect(await fixture.connection.disconnectReason != .incompatibleServer)
        await fixture.connection.shutdown()
    }

    @Test
    func zeroIsAcceptedForEveryNonNegativeField() async throws {
        let fixture = try await makeEstablishedConnection(
            activeRoles: [.metadataV1, .controllerV1], roles: [.metadataV1, .controllerV1]
        )
        await fixture.server
            .injectText(
                #"""
                {"type":"\#(ServerStateMessage.typeString)","payload":{
                "metadata":{"timestamp":0,"year":0,"progress":{"track_progress":0,"track_duration":0,"playback_speed":0}},
                "controller":{"supported_commands":[],"volume":10,"muted":false,
                "repeat":"off","shuffle":false,"seek_max_ms":0}}}
                """#
            )
        #expect(await waitUntil { await fixture.connection.currentControllerState?.seekMaxMs == 0 })
        let metadata = try #require(await fixture.connection.currentMetadata)
        #expect(metadata.year == 0)
        #expect(metadata.progress?.trackProgressMs == 0)
        #expect(metadata.progress?.trackDurationMs == 0)
        #expect(metadata.progress?.playbackSpeedX1000 == 0)
        #expect(await fixture.connection.disconnectReason == nil)
        await fixture.connection.shutdown()
    }

    @Test
    func negativeFieldsOfInactiveRolesAreIgnored() async throws {
        let fixture = try await makeEstablishedConnection(
            activeRoles: [.colorV1], roles: [.metadataV1, .controllerV1, .colorV1]
        )
        await fixture.server
            .injectText(
                #"""
                {"type":"\#(ServerStateMessage.typeString)","payload":{
                "metadata":{"timestamp":0,"year":-1,"progress":{"track_progress":-1,"track_duration":-1,"playback_speed":-1}},
                "controller":{"supported_commands":[],"volume":10,"muted":false,
                "repeat":"off","shuffle":false,"seek_max_ms":-1},
                "color":{"timestamp":0}}}
                """#
            )
        // The color object in the same message is applied, so the message was read to its end.
        #expect(await waitUntil { await fixture.connection.currentColorState != nil })
        #expect(await fixture.connection.disconnectReason == nil)
        #expect(await fixture.connection.currentMetadata == nil)
        #expect(await fixture.connection.currentControllerState == nil)
        await fixture.connection.shutdown()
    }

    @Test
    func duplicateRehandshakeInnerKeysCloseConnection() async throws {
        let fixture = try await makeEstablishedConnection()
        let category = PskCategory.sentinel.rawValue
        let payload = Data("{\"psk_id\":\"\(Psk.sentinel.pskId)\",\"psk_category\":\"\(category)\",\"unknown\":1,\"unknown\":2}".utf8)
        try await fixture.server.beginRehandshake(to: .sentinel, innerPayloadOverride: payload)
        #expect(await waitUntil { await fixture.transport.disconnectCalled })
        #expect(await fixture.server.rehandshakeComplete == false)
        await fixture.connection.shutdown()
    }

    @Test
    func encryptedDepthTenMessageRemainsUsable() async throws {
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], roles: [.metadataV1])
        let nesting = WireValidation.helloDepth - 2
        let nested = String(repeating: "[", count: nesting) + "null" + String(repeating: "]", count: nesting)
        await fixture.server.injectText("{\"type\":\"unknown\",\"payload\":{\"nested\":\(nested)}}")
        await fixture.server.injectText(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"after depth ten"}}}"#)
        #expect(await waitUntil { await fixture.connection.currentMetadata?.title == "after depth ten" })
        #expect(await fixture.transport.disconnectCalled == false)
        await fixture.connection.shutdown()
    }

    @Test
    func plainTextControlsDoNotAlterChannelIdentifiers() throws {
        let identifier = String(repeating: "A", count: WireValidation.groupIDBytes)
        let data = Data("{\"id\":\"\(identifier)\",\"name\":\"a\\u0080b\",\"speakers\":[{\"channel\":\"_custom\\u0080\"}]}".utf8)
        let group = try JSONDecoder().decode(MultichannelGroup.self, from: data)
        #expect(group.name == "ab")
        #expect(group.speakers.first?.channel == "_custom\u{0080}")
        #expect(group.id == identifier)
    }

    @Test
    func depthTenAndSeparateObjectKeysAreAccepted() {
        let nested = String(repeating: "[", count: WireValidation.helloDepth - 2)
            + "null" + String(repeating: "]", count: WireValidation.helloDepth - 2)
        let data = Data("{\"type\":\"unknown\",\"payload\":{\"nested\":\(nested),\"objects\":[{\"key\":1},{\"key\":2}]}}".utf8)
        #expect(SendspinEncoding.messageType(of: data) == "unknown")
        #expect(throws: (any Error).self) {
            try JSONWireStructure.validate(Data(#"{"objects":[{"key":1,"\u006bey":2}]}"#.utf8))
        }
    }
}

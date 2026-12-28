import Foundation
@testable import SendspinKit
import Testing

struct ControllerCommandCompatibilityTests {
    @Test(arguments: [#"["play","future_command","volume"]"#, #"["future_command"]"#])
    func unknownStringsRetainKnownCommands(_ commands: String) throws {
        let state = try JSONDecoder().decode(
            ServerControllerState.self,
            from: Data("{\"supported_commands\":\(commands),\"volume\":100,\"muted\":false,\"repeat\":\"off\",\"shuffle\":false}".utf8)
        )
        #expect(state.supportedCommands == (commands.contains("play") ? [.play, .volume] : []))
    }

    @Test(arguments: [#"["play",1]"#, #"{"play":true}"#, #""play""#])
    func malformedCommandsRemainErrors(_ commands: String) {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(
                ServerControllerState.self,
                from: Data("{\"supported_commands\":\(commands),\"volume\":100,\"muted\":false,\"repeat\":\"off\",\"shuffle\":false}".utf8)
            )
        }
    }

    @Test(arguments: [false, true])
    func encryptedMalformedCommandsRespectRoleFiltering(active: Bool) async throws {
        let fixture = try await makeEstablishedConnection(
            activeRoles: active ? [.controllerV1] : [], roles: [.controllerV1]
        )
        await fixture.server.injectText(#"{"type":"server/state","payload":{"controller":{"supported_commands":["play",1]}}}"#)
        if active {
            try #require(await waitUntil { await fixture.transport.disconnectCalled })
        } else {
            await fixture.server.injectText(#"{"type":"server/state","payload":{}}"#)
            try await fixture.connection.sendClientState()
            #expect(await fixture.connection.lifecycle == .running)
            #expect(await fixture.connection.currentControllerState == nil)
        }
        await fixture.connection.shutdown()
    }

    @Test
    func encryptedUnknownCommandsApplyKnownState() async throws {
        let client = try await makeTestClient(roles: [.controllerV1])
        let server = try await connectClient(client, activeRoles: [.controllerV1], activities: [.playback])
        await server
            .injectText(
                #"{"type":"server/state","payload":{"controller":{"supported_commands":["volume","future_command"],"#
                    + #""volume":37,"muted":false,"repeat":"off","shuffle":false}}}"#
            )
        try #require(await waitUntil { await MainActor.run { client.currentControllerState?.volume == 37 } })
        try await client.setGroupVolume(42)
        try #require(await waitUntil { await server.clientJSONMessages(ofType: ClientCommandMessage.typeString).count == 1 })
        await server
            .injectText(
                #"{"type":"server/state","payload":{"controller":{"supported_commands":["future_command"],"#
                    + #""volume":38,"muted":false,"repeat":"off","shuffle":false}}}"#
            )
        try #require(await waitUntil { await MainActor.run { client.currentControllerState?.volume == 38 } })
        #expect(await client.currentControllerState?.supportedCommands == [])
        await client.disconnect()
    }
}

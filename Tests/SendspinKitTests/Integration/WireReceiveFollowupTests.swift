import Foundation
@testable import SendspinKit
import Testing

struct WireReceiveFollowupTests {
    @Test(arguments: [false, true])
    func streamOptionalNullRespectsRoleFiltering(active: Bool) async throws {
        let fixture = try await makeEstablishedConnection(
            activeRoles: active ? [.playerV1, .metadataV1] : [.metadataV1], roles: [.playerV1, .metadataV1]
        )
        await fixture.server
            .injectText(
                #"{"type":"stream/start","payload":{"player":{"codec":"pcm","sample_rate":48000,"channels":2,"bit_depth":16,"codec_header":null}}}"#
            )
        if active {
            #expect(await waitUntil { await fixture.transport.disconnectCalled })
        } else {
            await fixture.server.injectText(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"after ignored stream"}}}"#)
            #expect(await waitUntil { await fixture.connection.currentMetadata?.title == "after ignored stream" })
            #expect(await fixture.transport.disconnectCalled == false)
        }
        await fixture.connection.shutdown()
    }

    @Test(arguments: [false, true], [false, true])
    func commandNullRespectsSupportedCommands(supported: Bool, active: Bool) async throws {
        let fixture = try await makeEstablishedConnection(
            activeRoles: active ? [.playerV1, .metadataV1] : [.metadataV1], advertisedCommands: supported ? [.volume] : [],
            roles: [.playerV1, .metadataV1]
        )
        let command = PlayerCommand.volume.rawValue
        await fixture.server
            .injectText("{\"type\":\"\(ServerCommandMessage.typeString)\",\"payload\":{\"player\":{\"command\":\"\(command)\",\"volume\":null}}}")
        if supported, active {
            #expect(await waitUntil { await fixture.transport.disconnectCalled })
        } else {
            await fixture.server.injectText(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"after ignored command"}}}"#)
            #expect(await waitUntil { await fixture.connection.currentMetadata?.title == "after ignored command" })
            #expect(await fixture.transport.disconnectCalled == false)
        }
        await fixture.connection.shutdown()
    }

    @Test
    func activationNullRolesCloseLiveConnection() async throws {
        let fixture = try await makeEstablishedConnection()
        await fixture.server.injectText(#"{"type":"server/activate","payload":{"activities":[],"active_roles":null}}"#)
        #expect(await waitUntil { await fixture.transport.disconnectCalled })
        await fixture.connection.shutdown()
    }

    @Test
    func liveDisplayNamesAndMetadataRemoveControlsWithoutChangingGroupID() async throws {
        let runtime = ClientSettingsRuntime(name: "Original")
        runtime.update(remoteNaming: true)
        let fixture = try await makeEstablishedConnection(
            activeRoles: [.metadataV1], settingsRuntime: runtime, roles: [.metadataV1]
        )
        try await fixture.connection.sendClientState()
        let identifier = String(repeating: "A", count: WireValidation.groupIDBytes)
        await fixture.server.injectText("""
        {"type":"\(GroupUpdateMessage.typeString)","payload":{"group_id":"\(identifier)",
        "group_name":"a\\u0000\\u009fb","playback_state":"stopped"}}
        """)
        await fixture.server.injectText(#"{"type":"server/command","payload":{"client":{"command":"set_name","name":"c\u001f\u007fd"}}}"#)
        await fixture.server.injectText(#"""
        {"type":"server/state","payload":{"metadata":{"timestamp":0,
        "title":"t\u0000x","artist":"a\u001fy","album_artist":"b\u007fz","album":"c\u009fq"}}}
        """#)
        #expect(await waitUntil { await fixture.connection.currentMetadata?.album == "cq" })
        #expect(await fixture.connection.currentMetadata?.title == "tx")
        #expect(await fixture.connection.currentMetadata?.artist == "ay")
        #expect(await fixture.connection.currentMetadata?.albumArtist == "bz")
        #expect(await fixture.connection.currentGroup?.groupName == "ab")
        #expect(await fixture.connection.currentGroup?.groupId == identifier)
        #expect(runtime.snapshot.name == "cd")
        await fixture.connection.shutdown()
    }

    @Test @MainActor
    func nullHelloLanguagesRejectsAdmission() async throws {
        let client = try makeTestClient(roles: [.metadataV1])
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        let accepted = Task { try await client.acceptConnection(transport) }
        try await server.respondToHandshake()
        try await server.sendJSON(#"{"type":"server/hello","payload":{"name":"Server","languages":null}}"#)
        #expect(await waitUntil { await transport.disconnectCalled })
        _ = await accepted.result
        #expect(client.connectionState != .connected)
        await client.disconnect()
    }

    @Test @MainActor
    func initialServerNameRemovesControlsAndPreservesServerID() async throws {
        let client = try makeTestClient(roles: [.metadataV1])
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        async let accepted: Void = client.acceptConnection(transport)
        try await server.establishSession(name: "a\u{0000}\u{009F}b", activities: [], activeRoles: [.metadataV1])
        try await accepted
        let connection = try #require(client.connection)
        #expect(await connection.serverName == "ab")
        let serverID = await server.serverId
        #expect(client.currentServerId == serverID)
        await client.disconnect()
    }

    @Test
    func discoveryDisplayNamePreservesServiceIdentity() throws {
        let identity = "service\u{0080}identity"
        let server = try DiscoveredServer(
            serviceName: identity, name: "a\u{0000}\u{009F}b",
            url: #require(URL(string: "ws://example.test/sendspin")), hostname: "example.test", port: 80
        )
        #expect(server.name == "ab")
        #expect(server.serviceName == identity)
        #expect(server.id == identity)
    }
}

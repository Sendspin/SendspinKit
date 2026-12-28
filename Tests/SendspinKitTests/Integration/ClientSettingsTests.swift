import Foundation
@testable import SendspinKit
import Testing

struct ClientSettingsTests {
    private func latest(_ server: MockNoiseServer) async -> ClientStatePayload? {
        await server.clientJSONMessages(ofType: ClientStateMessage.typeString).last.flatMap {
            try? JSONDecoder().decode(ClientStateMessage.self, from: $0).payload
        }
    }

    @Test
    func validationAndUnknownChannelsRoundTrip() throws {
        let id = String(repeating: "_", count: 43)
        let unknown = try MultichannelSpeaker(channel: "future_channel")
        let empty = try MultichannelSpeaker(channel: "")
        let group = try MultichannelGroup(id: id, name: String(repeating: "é", count: 32), speakers: [unknown, empty, .lfe, .lfe])
        #expect(try JSONDecoder().decode(MultichannelGroup.self, from: JSONEncoder().encode(group)) == group)
        #expect(throws: MultichannelGroup.ValidationError.invalidID) { try MultichannelGroup(id: "bad", speakers: [.frontLeft]) }
        #expect(throws: MultichannelGroup.ValidationError.invalidID) { try MultichannelGroup(
            id: String(repeating: "+", count: 43),
            speakers: [.frontLeft]
        ) }
        #expect(throws: MultichannelGroup.ValidationError.nameTooLong) { try MultichannelGroup(
            id: id,
            name: String(repeating: "é", count: 33),
            speakers: [.frontLeft]
        ) }
        for speakers in [[MultichannelSpeaker](), Array(repeating: .frontLeft, count: 9)] {
            #expect(throws: MultichannelGroup.ValidationError.invalidSpeakerCount) { try MultichannelGroup(id: id, speakers: speakers) }
        }
        #expect(throws: MultichannelGroup.ValidationError.channelTooLong) { try MultichannelSpeaker(channel: String(repeating: "é", count: 17)) }
        #expect(try MultichannelSpeaker(channel: String(repeating: "é", count: 16)).channel.utf8.count == 32)
        #expect(MultichannelGroup.isValidID(MultichannelGroup.generateID()))
    }

    @Test
    func bothSessionsReportChangesAndReconnectRestores() async throws {
        let runtime = ClientSettingsRuntime(name: "Original")
        runtime.update(remoteNaming: true, remoteGroup: true)
        let one = try await makeEstablishedConnection(settingsRuntime: runtime)
        let two = try await makeEstablishedConnection(settingsRuntime: runtime)
        try await one.connection.sendClientState()
        try await two.connection.sendClientState()
        var changes = runtime.changes().makeAsyncIterator()
        let baseline = try #require(await changes.next())
        await two.server.injectText(#"{"type":"server/command","payload":{"client":{"command":"set_name","name":"Changed"}}}"#)
        let renamed = try #require(await changes.next())
        #expect(renamed.version == baseline.version + 1)
        #expect(renamed.name == "Changed")
        try #require(await waitUntil {
            let first = await latest(one.server)?.client?.name
            let second = await latest(two.server)?.client?.name
            return first == "Changed" && second == "Changed"
        })
        let group = try MultichannelGroup(id: MultichannelGroup.generateID(), speakers: [MultichannelSpeaker(channel: "future")])
        var command = PlayerCommandObject(command: .setMultichannelGroup)
        command.multichannelGroup = group
        let encoded = try JSONEncoder().encode(ServerCommandMessage(payload: ServerCommandPayload(player: command)))
        let text = try #require(String(data: encoded, encoding: .utf8))
        await two.server.injectText(text)
        try #require(await waitUntil {
            let first = await latest(one.server)?.player?.multichannelGroup
            let second = await latest(two.server)?.player?.multichannelGroup
            return first == group && second == group
        })
        let secondGroup = try MultichannelGroup(id: MultichannelGroup.generateID(), name: "Replacement", speakers: [.frontRight])
        command.multichannelGroup = secondGroup
        let secondData = try JSONEncoder().encode(ServerCommandMessage(payload: ServerCommandPayload(player: command)))
        try await two.server.injectText(#require(String(data: secondData, encoding: .utf8)))
        try #require(await waitUntil { runtime.snapshot.multichannelGroup == secondGroup })
        try #require(await waitUntil { await latest(one.server)?.player?.multichannelGroup == secondGroup })
        await two.server.injectText(#"{"type":"server/command","payload":{"player":{"command":"set_multichannel_group"}}}"#)
        try #require(await waitUntil { runtime.snapshot.multichannelGroup == nil })
        await one.connection.shutdown()
        await two.connection.shutdown()
        let reconnect = try await makeEstablishedConnection(settingsRuntime: runtime)
        try await reconnect.connection.sendClientState()
        try #require(await waitUntil { await latest(reconnect.server)?.client?.name == "Changed" })
        #expect(await latest(reconnect.server)?.player?.multichannelGroup == nil)
        await reconnect.connection.shutdown()
    }

    @Test
    func unsupportedMalformedCommandsAreRemovedBeforeValidation() throws {
        let context = RoleDecodeContext(activeRoles: [.playerV1], activities: [.playback], supportedCommands: [])
        let input = Data(
            #"""
            {"type":"server/command","payload":{"client":{"command":"set_name","name":123},
            "player":{"command":"set_multichannel_group","multichannel_group":{"id":"bad"}}}}
            """#
            .utf8
        )
        let filtered = try context.filtering(input, messageType: ServerCommandMessage.typeString)
        try WireValidation.validate(filtered, messageType: ServerCommandMessage.typeString)
        let message = try JSONDecoder().decode(ServerCommandMessage.self, from: filtered)
        #expect(message.payload.client == nil)
        #expect(message.payload.player == nil)
    }

    @Test(arguments: [false, true])
    func trustedCommandRechecksRevocationWithoutNotification(_ groupCommand: Bool) async throws {
        let runtime = ClientSettingsRuntime(name: "Original")
        runtime.update(remoteNaming: true, remoteGroup: true)
        let trust = PairingTrustRuntime()
        let store = TrustAwarePairingRecordStore(base: InMemoryPairingRecordStore(), trust: trust)
        try await store.refresh()
        let fixture = try await makeEstablishedConnection(
            activeRoles: [.playerV1, .metadataV1],
            pairingStore: store,
            settingsRuntime: runtime,
            roles: [.playerV1, .metadataV1]
        )
        try await fixture.connection.sendClientState()
        let version = runtime.snapshot.version
        let pause = OutputDelayApplicationPause()
        await fixture.connection.setBeforeOutputDelayApplication { await pause.suspend() }
        let group = try MultichannelGroup(id: MultichannelGroup.generateID(), speakers: [.frontRight])
        var player = PlayerCommandObject(command: .setMultichannelGroup)
        player.multichannelGroup = group
        let payload = groupCommand ? ServerCommandPayload(player: player)
            : ServerCommandPayload(client: ClientSettingsCommand(command: "set_name", name: "Rejected"))
        let data = try JSONEncoder().encode(ServerCommandMessage(payload: payload))
        try await fixture.server.injectText(#require(String(data: data, encoding: .utf8)))
        try #require(await waitUntil { await pause.parked })
        let ticket = trust.beginMutation()
        trust.complete(ticket, records: [PairingRecord(psk: .generate(), serverId: nil)])
        await pause.resume()
        await fixture.server.injectText(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"After"}}}"#)
        try #require(await waitUntil { await fixture.connection.currentMetadata?.title == "After" })
        #expect(runtime.snapshot.version == version)
        #expect(runtime.snapshot.name == "Original")
        try #require(await waitUntil { await latest(fixture.server)?.client?.supportedCommands == [] })
        await fixture.connection.shutdown()
    }

    @Test
    func namingIsIndependentOfPlayerRoleAndReadOnlyReportsGroup() async throws {
        let runtime = ClientSettingsRuntime(name: "Restored")
        let group = try MultichannelGroup(id: MultichannelGroup.generateID(), speakers: [.frontLeft])
        runtime.update(group: .some(group), remoteNaming: true)
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], settingsRuntime: runtime, roles: [.metadataV1])
        try await fixture.connection.sendClientState()
        await fixture.server
            .injectText(
                #"""
                {"type":"server/command","payload":{"client":{"command":"set_name","name":"Metadata speaker"},
                "player":{"command":"set_multichannel_group","multichannel_group":123}}}
                """#
            )
        try #require(await waitUntil { runtime.snapshot.name == "Metadata speaker" })
        #expect(runtime.snapshot.multichannelGroup == group)
        #expect(await fixture.connection.lifecycle == .running)
        await fixture.connection.shutdown()
        runtime.update(remoteNaming: false)
        let player = try await makeEstablishedConnection(settingsRuntime: runtime)
        try await player.connection.sendClientState()
        try #require(await waitUntil { await latest(player.server)?.player?.multichannelGroup == group })
        #expect(await latest(player.server)?.player?.supportedCommands.contains(.setMultichannelGroup) == false)
        #expect(await latest(player.server)?.client?.supportedCommands == [])
        await player.connection.shutdown()
    }

    @Test @MainActor
    func disconnectedHostRestorationAndCloseStream() async throws {
        let client = try SendspinClient(identity: .generate(), name: "Initial", roles: [.metadataV1])
        var changes = client.settingsChanges().makeAsyncIterator()
        let initial = try #require(await changes.next())
        try client.setName(String(repeating: "é", count: 32))
        let renamed = try #require(await changes.next())
        #expect(renamed.version == initial.version + 1)
        #expect(client.name == renamed.name)
        #expect(throws: ConfigurationError.self) { try client.setName(String(repeating: "é", count: 33)) }
        let group = try MultichannelGroup(id: MultichannelGroup.generateID(), speakers: [.frontLeft])
        try client.setMultichannelGroup(group)
        #expect(client.multichannelGroup == group)
        #expect(!client.settings.remoteNamingEnabled)
        #expect(!client.settings.remoteMultichannelGroupEnabled)
        let version = client.settings.version
        try client.setMultichannelGroup(group)
        #expect(client.settings.version == version)
        try client.setRemoteNamingEnabled(true)
        try client.setRemoteMultichannelGroupEnabled(true)
        await client.close()
        let closed = client.settings
        #expect(throws: TerminatedError.self) { try client.setName("Rejected") }
        #expect(client.settings == closed)
        #expect(throws: TerminatedError.self) { try client.setMultichannelGroup(nil) }
        #expect(client.settings == closed)
        #expect(throws: TerminatedError.self) { try client.setRemoteNamingEnabled(false) }
        #expect(client.settings == closed)
        #expect(throws: TerminatedError.self) { try client.setRemoteMultichannelGroupEnabled(false) }
        #expect(client.settings == closed)
        client.settingsRuntime.update(name: "Late", group: .some(nil), remoteNaming: false, remoteGroup: false)
        #expect(client.settings == closed)
        _ = await changes.next()
        _ = await changes.next()
        _ = await changes.next()
        #expect(await changes.next() == nil)
    }

    @Test @MainActor
    func facadeHandshakeReadsLatestNameAndReconnects() async throws {
        let client = try SendspinClient(identity: .generate(), name: "Before", roles: [.metadataV1])
        try client.setRemoteNamingEnabled(true)
        for expected in ["First hello", "Reconnect hello"] {
            let transport = MockTransport()
            let server = MockNoiseServer(transport: transport, psk: .sentinel)
            await installTestClockSync(client, via: server)
            let accepting = Task { try await client.acceptConnection(transport) }
            try await server.respondToHandshake()
            try client.setName(expected)
            try await server.sendJSON(#"{"type":"server/hello","payload":{"name":"Server"}}"#)
            let hello = try await server.nextClientJSON()
            #expect(try JSONDecoder().decode(ClientHelloMessage.self, from: hello).payload.name == expected)
            await server.startReadback()
            try await server.sendActivation(activities: [.playback], activeRoles: [.metadataV1])
            try await accepting.value
            try await answerClockRequests(via: server) { await latest(server)?.client?.name == expected }
            await server.injectText(#"{"type":"server/command","payload":{"client":{"command":"set_name","name":"Remote rename"}}}"#)
            try #require(await waitUntil { await client.name == "Remote rename" })
            await client.disconnect()
        }
        await client.close()
    }

    @Test @MainActor
    func admittedSideSessionPublishesSettingsToPrimary() async throws {
        let client = try SendspinClient(identity: .generate(), name: "Original", roles: [.metadataV1])
        try client.setRemoteNamingEnabled(true)
        let primary = try await connectClient(client, activeRoles: [.metadataV1])
        let transport = MockTransport()
        let side = MockNoiseServer(transport: transport, psk: .sentinel)
        try await side.setClockSyncTime(#require(await primary.clockSyncTime))
        async let accepted: Void = client.acceptConnection(transport)
        try await side.establishSession(activities: [], activeRoles: [.metadataV1])
        try await accepted
        #expect(client.pairingConnection != nil)
        try await answerClockRequests(via: side) { await latest(side)?.client?.supportedCommands == ["set_name"] }
        await side.injectText(#"{"type":"server/command","payload":{"client":{"command":"set_name","name":"From side"}}}"#)
        try #require(await waitUntil {
            let primaryName = await latest(primary)?.client?.name
            let sideName = await latest(side)?.client?.name
            return primaryName == "From side" && sideName == "From side"
        })
        #expect(client.name == "From side")
        #expect(client.settings.version == 2)
        await client.close()
    }

    @Test(arguments: ["id", "name", "speakers", "channel"])
    func supportedGroupBoundsAreFatalWireValidation(_ field: String) throws {
        var group: [String: Any] = ["id": String(repeating: "_", count: 43), "speakers": [["channel": ""]]]
        switch field {
        case "id": group["id"] = String(repeating: "=", count: 43)
        case "name": group["name"] = String(repeating: "é", count: 33)
        case "speakers": group["speakers"] = []
        default: group["speakers"] = [["channel": String(repeating: "é", count: 17)]]
        }
        let data = try JSONSerialization.data(withJSONObject: ["type": "server/command", "payload": [
            "player": ["command": "set_multichannel_group", "multichannel_group": group]
        ]])
        #expect(throws: WireValidation.Failure.self) {
            try WireValidation.validate(data, messageType: ServerCommandMessage.typeString, commands: [.setMultichannelGroup])
        }
    }

    @Test
    func fifoWaitingStateRebuildsLatestSettings() async throws {
        let runtime = ClientSettingsRuntime(name: "Before")
        let trust = PairingTrustRuntime()
        let store = TrustAwarePairingRecordStore(base: InMemoryPairingRecordStore(), trust: trust)
        try await store.refresh()
        let fixture = try await makeEstablishedConnection(pairingStore: store, settingsRuntime: runtime)
        try await fixture.connection.sendClientState()
        await fixture.transport.parkNextOutboundFrame()
        let blocker = Task { try await fixture.connection.sendWrapped(ClientTimeMessage(payload: ClientTimePayload(clientTransmitted: -1))) }
        try #require(await waitUntil { await fixture.transport.isOutboundFrameParked })
        let publication = Task { try await fixture.connection.sendClientState() }
        try #require(await waitUntil { await fixture.connection.outboundWaiters.isEmpty == false })
        runtime.update(name: "After", remoteNaming: true, remoteGroup: true)
        try await store.insertOrReplace(PairingRecord(psk: .generate(), serverId: nil))
        await fixture.transport.releaseOutboundFrame()
        try await blocker.value
        try await publication.value
        try #require(await waitUntil { await latest(fixture.server)?.client?.name == "After" })
        #expect(await latest(fixture.server)?.client?.supportedCommands == [])
        #expect(await latest(fixture.server)?.player?.supportedCommands.contains(.setMultichannelGroup) == false)
        await fixture.connection.shutdown()
    }

    @Test
    func liveDefaultOffIgnoresMalformedCommands() async throws {
        let runtime = ClientSettingsRuntime(name: "Original")
        let fixture = try await makeEstablishedConnection(
            activeRoles: [.playerV1, .metadataV1],
            settingsRuntime: runtime,
            roles: [.playerV1, .metadataV1]
        )
        try await fixture.connection.sendClientState()
        #expect(await fixture.connection.initialClientStateSent)
        let baseline = runtime.snapshot
        await fixture.server.injectText(#"""
        {"type":"server/command","payload":{"client":{"command":"set_name","name":123},
        "player":{"command":"set_multichannel_group","multichannel_group":false}}}
        """#)
        await fixture.server.injectText(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"Marker"}}}"#)
        try #require(await waitUntil { await fixture.connection.currentMetadata?.title == "Marker" })
        #expect(runtime.snapshot == baseline)
        #expect(await fixture.connection.lifecycle == .running)
        #expect(await latest(fixture.server)?.client?.supportedCommands == [])
        await fixture.connection.shutdown()
    }

    @Test(arguments: [PlayerCommand.volume, .mute, .setOutputDelay])
    func unrelatedPlayerCommandRejectsGroup(_ command: PlayerCommand) async throws {
        let fixture = try await makeEstablishedConnection(advertisedCommands: [command])
        try await fixture.connection.sendClientState()
        let group = try MultichannelGroup(id: MultichannelGroup.generateID(), speakers: [.frontLeft])
        var player = PlayerCommandObject(
            command: command,
            volume: command == .volume ? 50 : nil,
            mute: command == .mute ? true : nil,
            outputDelayMs: command == .setOutputDelay ? 10 : nil
        )
        player.multichannelGroup = group
        let data = try JSONEncoder().encode(ServerCommandMessage(payload: ServerCommandPayload(player: player)))
        try await fixture.server.injectText(#require(String(data: data, encoding: .utf8)))
        try #require(await waitUntil { await fixture.connection.lifecycle != .running })
        await fixture.connection.shutdown()
    }

    @Test(arguments: ["id", "name", "nameType", "nameMissing", "groupName", "channel", "empty", "nine", "groupType"])
    func supportedInvalidGroupClosesProtocol(_ invalid: String) async throws {
        let runtime = ClientSettingsRuntime(name: "Original")
        runtime.update(remoteNaming: true, remoteGroup: true)
        let fixture = try await makeEstablishedConnection(settingsRuntime: runtime)
        try await fixture.connection.sendClientState()
        #expect(await fixture.connection.initialClientStateSent)
        var group: [String: Any] = ["id": MultichannelGroup.generateID(), "speakers": [["channel": "front_left"]]]
        var client: [String: Any] = ["command": "set_name", "name": "Valid"]
        switch invalid {
        case "id": group["id"] = "bad"
        case "name": client["name"] = String(repeating: "é", count: 33)
        case "nameType": client["name"] = 123
        case "nameMissing": client.removeValue(forKey: "name")
        case "groupName": group["name"] = String(repeating: "é", count: 33)
        case "channel": group["speakers"] = [["channel": String(repeating: "é", count: 17)]]
        case "empty": group["speakers"] = []
        case "nine": group["speakers"] = Array(repeating: ["channel": ""], count: 9)
        default: break
        }
        let player: [String: Any] = ["command": "set_multichannel_group", "multichannel_group": invalid == "groupType" ? false : group]
        let payload: [String: Any] = invalid.hasPrefix("name") ? ["client": client] : ["player": player]
        let data = try JSONSerialization.data(withJSONObject: ["type": "server/command", "payload": payload])
        try await fixture.server.injectText(#require(String(data: data, encoding: .utf8)))
        try #require(await waitUntil { await fixture.connection.lifecycle != .running })
        #expect(runtime.snapshot.multichannelGroup == nil)
        await fixture.connection.shutdown()
    }
}

import Foundation
@testable import SendspinKit
import Testing

struct IdentifierBoundsTests {
    static var invalidIdentifiers: [String] {
        [
            String(repeating: "a", count: VersionedRole.maximumIdentifierBytes - 2) + "@v1",
            "space @v1",
            "control\u{1F}@v1",
            "quote\"@v1",
            "back\\@v1",
            "unicodeé@v1",
            "del\u{7F}@v1"
        ]
    }

    @Test(arguments: invalidIdentifiers)
    func invalidRolesRejectParsingEncodingAndConfiguration(_ identifier: String) async throws {
        let raw = VersionedRole(stringLiteral: identifier)
        #expect(raw.identifier == identifier)
        let explicit = VersionedRole(role: raw.role, version: raw.version)
        #expect(VersionedRole(identifier: identifier) == nil)
        let encodedString = try JSONEncoder().encode(identifier)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(VersionedRole.self, from: encodedString) }
        for value in [raw, explicit] {
            #expect(throws: ConfigurationError.invalidClientHello) { try JSONEncoder().encode(value) }
            await #expect(throws: ConfigurationError.invalidClientHello) {
                try await makeTestClient(roles: [value])
            }
        }
    }

    @Test(arguments: [
        VersionedRole(role: "", version: "v1"),
        VersionedRole(role: "role", version: ""),
        VersionedRole(role: "a@b", version: "v1"),
        VersionedRole(stringLiteral: "@v1"),
        VersionedRole(stringLiteral: "role@"),
        VersionedRole(stringLiteral: "")
    ])
    func malformedConstructorsDoNotTrap(_ role: VersionedRole) {
        #expect(throws: ConfigurationError.invalidClientHello) { try JSONEncoder().encode(role) }
    }

    @Test(arguments: ["!/~@v1", "future@v1@extra", String(repeating: "a", count: VersionedRole.maximumIdentifierBytes - 3) + "@v1"])
    func validUnknownRolesRoundTripRepeatedly(_ identifier: String) throws {
        let data = try JSONEncoder().encode(identifier)
        for _ in 0 ..< 3 {
            let role = try JSONDecoder().decode(VersionedRole.self, from: data)
            #expect(role.identifier == identifier)
            #expect(try JSONEncoder().encode(role) == data)
        }
    }

    @Test(arguments: invalidIdentifiers)
    func encryptedInvalidActivationClosesBeforeRoleEffects(_ identifier: String) async throws {
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], roles: [.metadataV1])
        let data = try JSONSerialization.data(withJSONObject: [
            "type": ServerActivateMessage.typeString,
            "payload": ["activities": ["playback"], "active_roles": [identifier]]
        ])
        try await fixture.server.injectText(#require(String(bytes: data, encoding: .utf8)))
        try #require(await waitUntil { await fixture.transport.disconnectCalled })
        #expect(await fixture.connection.activeRoles == [.metadataV1])
        await fixture.connection.shutdown()
    }

    @Test
    func encryptedUnknownRoleRemainsRepresentableWithoutDispatch() async throws {
        let unknown = VersionedRole(role: "_future/~", version: "v1@extension")
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], roles: [.metadataV1, unknown])
        try await fixture.server.sendActivation(activities: [.playback], activeRoles: [.metadataV1, unknown])
        try #require(await waitUntil { await fixture.connection.activeRoles.contains(unknown) })
        await fixture.server
            .injectText(#"{"type":"server/state","payload":{"controller":{"supported_commands":[false]},"_future/~":{"invalid":"ignored"}}}"#)
        await fixture.server.injectText(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"still connected"}}}"#)
        try #require(await waitUntil { await fixture.connection.currentMetadata?.title == "still connected" })
        #expect(await fixture.connection.lifecycle == .running)
        await fixture.connection.shutdown()
    }

    @Test(arguments: invalidIdentifiers)
    func encodedHelloRejectsRawInvalidRoles(_ identifier: String) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "type": ClientHelloMessage.typeString,
            "payload": ["name": "Client", "supported_roles": [identifier]]
        ])
        #expect(throws: ConfigurationError.invalidClientHello) { try WireValidation.outbound(data) }
    }

    @Test(arguments: [false, true])
    func establishedHelloStillFailsSequence(invalidLanguages: Bool) async throws {
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], roles: [.metadataV1])
        let data = try hello(languages: invalidLanguages ? [] : ["zz-private"])
        try await fixture.server.injectText(#require(String(bytes: data, encoding: .utf8)))
        try #require(await waitUntil { await fixture.transport.disconnectCalled })
        await fixture.connection.shutdown()
    }

    @Test(arguments: [0, 1, WireValidation.maximumLanguages, WireValidation.maximumLanguages + 1])
    func languageCountBounds(_ count: Int) throws {
        let data = try hello(languages: Array(repeating: "zz-private", count: count))
        if (1 ... WireValidation.maximumLanguages).contains(count) {
            try WireValidation.validate(data, messageType: ServerHelloMessage.typeString)
        } else {
            #expect(throws: WireValidation.Failure.self) { try WireValidation.validate(data, messageType: ServerHelloMessage.typeString) }
        }
    }

    @Test(arguments: [
        String(repeating: "a", count: WireValidation.languageTagBytes),
        String(repeating: "a", count: WireValidation.languageTagBytes + 1),
        String(repeating: "é", count: WireValidation.languageTagBytes / 2) + "a",
        String(repeating: "é", count: WireValidation.languageTagBytes / 2 + 1),
        ""
    ])
    func languageByteBounds(_ tag: String) throws {
        let data = try hello(languages: [tag])
        if tag.utf8.count <= WireValidation.languageTagBytes {
            try WireValidation.validate(data, messageType: ServerHelloMessage.typeString)
        } else {
            #expect(throws: WireValidation.Failure.self) { try WireValidation.validate(data, messageType: ServerHelloMessage.typeString) }
        }
    }

    @Test(arguments: ["omitted", "one", "eight", "empty-tag", "zero", "nine", "long", "multibyte", "null"])
    @MainActor
    func initialEncryptedHelloValidatesBeforeClientHello(_ mode: String) async throws {
        let unknown = VersionedRole(role: String(repeating: "a", count: VersionedRole.maximumIdentifierBytes - 3), version: "v1")
        let client = try makeTestClient(roles: [.metadataV1, unknown])
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        let accepted = Task { try await client.acceptConnection(transport) }
        try await server.respondToHandshake()
        let encryptedBaseline = await transport.sentBinaryMessages.count
        var payload: [String: Any] = ["name": "Server"]
        let valid = ["omitted", "one", "eight", "empty-tag"].contains(mode)
        switch mode {
        case "omitted": break
        case "one": payload["languages"] = ["zz-private"]
        case "eight": payload["languages"] = Array(repeating: "zz-private", count: WireValidation.maximumLanguages)
        case "empty-tag": payload["languages"] = [""]
        case "zero": payload["languages"] = [String]()
        case "nine": payload["languages"] = Array(repeating: "en", count: WireValidation.maximumLanguages + 1)
        case "long": payload["languages"] = [String(repeating: "a", count: WireValidation.languageTagBytes + 1)]
        case "multibyte": payload["languages"] = [String(repeating: "é", count: WireValidation.languageTagBytes / 2 + 1)]
        default: payload["languages"] = NSNull()
        }
        let data = try JSONSerialization.data(withJSONObject: ["type": ServerHelloMessage.typeString, "payload": payload])
        try await server.sendJSON(#require(String(bytes: data, encoding: .utf8)))
        if valid {
            let response = try await server.nextClientJSON()
            let object = try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
            let helloPayload = try #require(object["payload"] as? [String: Any])
            #expect(helloPayload["supported_roles"] as? [String] == [VersionedRole.metadataV1.identifier, unknown.identifier])
            await server.startReadback()
            try await server.sendActivation(activities: [.playback], activeRoles: [.metadataV1, unknown])
            try await accepted.value
            #expect(client.connectionState == .connected)
            await client.disconnect()
        } else {
            try #require(await waitUntil { await transport.disconnectCalled })
            await #expect(throws: (any Error).self) { try await accepted.value }
            #expect(await transport.sentBinaryMessages.count == encryptedBaseline)
        }
    }

    @Test
    func unsupportedLanguageTagsSurviveHandshake() async throws {
        let transport = MockTransport()
        let server = MockNoiseServer(transport: transport, psk: .sentinel)
        let tags = ["zz-private", String(repeating: "a", count: WireValidation.languageTagBytes)]
        let data = try hello(languages: tags)
        let peer = Task {
            try await server.respondToHandshake()
            try await server.sendJSON(#require(String(bytes: data, encoding: .utf8)))
            _ = try await server.nextClientJSON()
            await server.startReadback()
            try await server.sendActivation(activities: [.playback], activeRoles: [.metadataV1])
        }
        let result = try await HandshakeDriver.establish(on: transport, configuration: HandshakeDriver.Configuration(
            identity: .generate(), candidates: [PskCandidate(psk: .sentinel, category: .sentinel)],
            clientHello: ClientHelloPayload(
                name: "Client",
                deviceInfo: nil,
                supportedPairMethods: [:],
                unpairedAccess: UnpairedAccessAdvertisement(enabled: true),
                supportedRoles: [.metadataV1],
                playerV1Support: nil,
                visualizerV1Support: nil
            ),
            supportedRoles: [.metadataV1], unpairedAccessEnabled: true
        ))
        #expect(result.serverLanguages == tags)
        try await peer.value
        await transport.disconnect()
    }

    private func hello(languages: [String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": ServerHelloMessage.typeString,
            "payload": ["name": "Server", "languages": languages]
        ])
    }
}

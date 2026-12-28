import Foundation
@testable import SendspinKit
import Testing

struct WireValidationIntegrationTests {
    @Test(arguments: [
        #"{"type":"future/message"}"#,
        #"{"type":"future/message","payload":null}"#,
        #"{"type":3,"payload":{}}"#,
        "[]", "{"
    ])
    func invalidUnknownEnvelopeCloses(_ json: String) async throws {
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], roles: [.metadataV1])
        let transport = fixture.transport
        let connection = fixture.connection
        await fixture.server.injectText(json)
        #expect(await waitUntil { await transport.disconnectCalled })
        #expect(await connection.currentMetadata == nil)
        await connection.shutdown()
    }

    @Test(arguments: ["client/hello", "client/state", "client/time", "client/command", "client/pair-finalize", "server/init"])
    func recognizedWrongDirectionOrSetupMessageCloses(_ type: String) async throws {
        let fixture = try await makeEstablishedConnection()
        let transport = fixture.transport
        await fixture.server.injectText("{\"type\":\"\(type)\",\"payload\":{}}")
        #expect(await waitUntil { await transport.disconnectCalled })
        await fixture.connection.shutdown()
    }

    @Test(arguments: ["server/hello", "group/update"])
    func peerNameUTF8OverflowCloses(_ type: String) async throws {
        let fixture = try await makeEstablishedConnection()
        let transport = fixture.transport
        let name = String(repeating: "é", count: WireValidation.nameBytes / "é".utf8.count) + "a"
        let id = String(repeating: "A", count: WireValidation.groupIDBytes)
        let payload = type == ServerHelloMessage.typeString
            ? "{\"name\":\"\(name)\"}"
            : "{\"group_id\":\"\(id)\",\"group_name\":\"\(name)\",\"playback_state\":\"stopped\"}"
        await fixture.server.injectText("{\"type\":\"\(type)\",\"payload\":\(payload)}")
        #expect(await waitUntil { await transport.disconnectCalled })
        await fixture.connection.shutdown()
    }

    @Test
    func invalidUTF8JSONCloses() async throws {
        let fixture = try await makeEstablishedConnection()
        let transport = fixture.transport
        try await fixture.server.sendEncrypted(Data([NoiseFrameType.json, 0xFF]))
        #expect(await waitUntil { await transport.disconnectCalled })
        await fixture.connection.shutdown()
    }

    @Test(arguments: [-1, 0, maxOutputDelayMs, maxOutputDelayMs + 1])
    func remoteOutputDelayBoundaries(_ value: Int) async throws {
        let fixture = try await makeEstablishedConnection()
        let transport = fixture.transport
        let connection = fixture.connection
        await fixture.server
            .injectText("{\"type\":\"server/command\",\"payload\":{\"player\":{\"command\":\"set_output_delay\",\"output_delay_ms\":\(value)}}}")
        if (0 ... maxOutputDelayMs).contains(value) {
            let delay = maxOutputDelayMs
            await fixture.server
                .injectText(
                    "{\"type\":\"server/command\",\"payload\":{\"player\":{\"command\":\"set_output_delay\",\"output_delay_ms\":\(delay)}}}"
                )
            #expect(await waitUntil { await connection.currentOutputDelayMs == maxOutputDelayMs })
            #expect(await transport.disconnectCalled == false)
        } else {
            #expect(await waitUntil { await transport.disconnectCalled })
            #expect(await connection.currentOutputDelayMs == 0)
        }
        await connection.shutdown()
    }

    @Test
    func validUnknownEnvelopeAndFieldsRemainUsable() async throws {
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], roles: [.metadataV1])
        let connection = fixture.connection
        await fixture.server.injectText(#"{"type":"future/message","payload":{"arbitrary":[null,false]}}"#)
        await fixture.server.injectText(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"accepted","future":false}}}"#)
        #expect(await waitUntil { await connection.currentMetadata?.title == "accepted" })
        #expect(await fixture.transport.disconnectCalled == false)
        await connection.shutdown()
    }

    @Test(arguments: [WireValidation.metadataBytes, WireValidation.metadataBytes + 1], ["title", "artist", "album_artist", "album"])
    func metadataUTF8Boundary(_ bytes: Int, _ key: String) async throws {
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], roles: [.metadataV1])
        let connection = fixture.connection
        let transport = fixture.transport
        let unit = "é"
        let title = String(repeating: unit, count: bytes / unit.utf8.count)
            + String(repeating: "a", count: bytes % unit.utf8.count)
        await fixture.server.injectText("{\"type\":\"server/state\",\"payload\":{\"metadata\":{\"timestamp\":0,\"\(key)\":\"\(title)\"}}}")
        if bytes == WireValidation.metadataBytes {
            #expect(await waitUntil { await connection.currentMetadata != nil })
            #expect(await transport.disconnectCalled == false)
        } else {
            #expect(await waitUntil { await transport.disconnectCalled })
            #expect(await connection.currentMetadata == nil)
        }
        await connection.shutdown()
    }

    @Test(arguments: [0, 1])
    func trackBoundary(_ track: Int) async throws {
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], roles: [.metadataV1])
        let connection = fixture.connection
        let transport = fixture.transport
        await fixture.server.injectText("{\"type\":\"server/state\",\"payload\":{\"metadata\":{\"timestamp\":0,\"track\":\(track)}}}")
        if track == 1 {
            #expect(await waitUntil { await connection.currentMetadata?.track == track })
            #expect(await transport.disconnectCalled == false)
        } else {
            #expect(await waitUntil { await transport.disconnectCalled })
            #expect(await connection.currentMetadata == nil)
        }
        await connection.shutdown()
    }

    @Test(arguments: [true, false])
    func activeMalformedRoleClosesInactiveIsIgnored(_ active: Bool) async throws {
        let fixture = try await makeEstablishedConnection(
            activeRoles: active ? [.metadataV1, .controllerV1] : [.metadataV1], roles: [.metadataV1, .controllerV1]
        )
        let connection = fixture.connection
        let transport = fixture.transport
        await fixture.server
            .injectText(#"{"type":"server/state","payload":{"controller":{"volume":101},"metadata":{"timestamp":0,"title":"barrier"}}}"#)
        if active {
            #expect(await waitUntil { await transport.disconnectCalled })
            #expect(await connection.currentMetadata == nil)
        } else {
            #expect(await waitUntil { await connection.currentMetadata?.title == "barrier" })
            #expect(await transport.disconnectCalled == false)
        }
        #expect(await connection.currentControllerState == nil)
        await connection.shutdown()
    }

    @Test(arguments: [false, true])
    func groupIdentifierAndNameBoundaries(_ invalid: Bool) async throws {
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], roles: [.metadataV1])
        let connection = fixture.connection
        let transport = fixture.transport
        let id = String(repeating: "A", count: WireValidation.groupIDBytes - (invalid ? 1 : 0))
        let name = String(repeating: "é", count: WireValidation.nameBytes / "é".utf8.count)
        await fixture.server
            .injectText("{\"type\":\"group/update\",\"payload\":{\"group_id\":\"\(id)\",\"group_name\":\"\(name)\",\"playback_state\":\"stopped\"}}")
        if invalid {
            #expect(await waitUntil { await transport.disconnectCalled })
            #expect(await connection.currentGroup == nil)
        } else {
            #expect(await waitUntil { await connection.currentGroup?.groupId == id })
            #expect(await transport.disconnectCalled == false)
        }
        await connection.shutdown()
    }

    /// `artwork_url` is not a metadata field, so no text bound, type, or null rule applies to it.
    @Test(arguments: [
        "\"" + String(repeating: "a", count: WireValidation.metadataBytes + 1) + "\"",
        "7",
        "null",
        #"{"nested":[1]}"#
    ])
    func unrecognizedMetadataFieldIsIgnored(_ value: String) async throws {
        let fixture = try await makeEstablishedConnection(activeRoles: [.metadataV1], roles: [.metadataV1])
        let connection = fixture.connection
        let transport = fixture.transport
        let title = "Recognized"
        await fixture.server.injectText(
            "{\"type\":\"server/state\",\"payload\":{\"metadata\":{\"timestamp\":0,\"title\":\"\(title)\",\"artwork_url\":\(value)}}}"
        )
        #expect(await waitUntil { await connection.currentMetadata?.title == title })
        #expect(await transport.disconnectCalled == false)
        await connection.shutdown()
    }

    @Test
    func unsupportedCommandIgnoresMalformedArgumentsBeforeDecode() async throws {
        let fixture = try await makeEstablishedConnection(
            activeRoles: [.playerV1, .metadataV1],
            advertisedCommands: [],
            roles: [.playerV1, .metadataV1]
        )
        let connection = fixture.connection
        await fixture.server.injectText(#"{"type":"server/command","payload":{"player":{"command":"volume","volume":[]}}}"#)
        await fixture.server.injectText(#"{"type":"server/state","payload":{"metadata":{"timestamp":0,"title":"barrier"}}}"#)
        #expect(await waitUntil { await connection.currentMetadata?.title == "barrier" })
        #expect(await fixture.transport.disconnectCalled == false)
        #expect(await connection.currentVolume == 100)
        await connection.shutdown()
    }

    @Test(arguments: [BinaryMessageType.audioChunk, .visualizerLoudness, .visualizerBeat, .visualizerFPeak, .visualizerSpectrum, .visualizerPeak])
    func shortHeaderClosesWithoutPlaybackOrActiveRole(_ type: BinaryMessageType) async throws {
        let fixture = try await makeEstablishedConnection(activities: [], activeRoles: [], roles: [])
        let connection = fixture.connection
        let transport = fixture.transport
        let minimum = type == .audioChunk ? WireValidation.audioHeaderBytes : WireValidation.visualizerHeaderBytes
        try await fixture.server.sendEncrypted(Data([type.rawValue]) + Data(repeating: 0, count: minimum - 2))
        #expect(await waitUntil { await transport.disconnectCalled })
        #expect(await connection.playerStreamActive == false)
        #expect(await connection.visualizerStreamActive == false)
        await connection.shutdown()
    }
}

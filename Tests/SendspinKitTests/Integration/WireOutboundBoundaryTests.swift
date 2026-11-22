import Foundation
@testable import SendspinKit
import Testing

private struct EncodedWireFixture: Codable, Sendable {
    let json: Data

    init(_ object: [String: Any]) throws {
        json = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    init(from decoder: Decoder) throws {
        json = try decoder.singleValueContainer().decode(Data.self)
    }

    func encode(to encoder: Encoder) throws {
        let value = try JSONDecoder().decode(JSONValue.self, from: json)
        try value.encode(to: encoder)
    }
}

private enum JSONValue: Codable, Sendable {
    case string(String)
    case object([String: JSONValue])
    case array([JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else {
            self = try .string(container.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        }
    }
}

struct WireOutboundBoundaryTests {
    @Test(arguments: [false, true])
    func encodedHelloSizeCheckedBeforeSend(_ exceeds: Bool) async throws {
        let fixture = try await makeEstablishedConnection()
        let empty = try EncodedWireFixture(["type": "client/hello", "payload": ["name": "", "extension": ""]])
        let overhead = try SendspinEncoding.makeEncoder().encode(empty).count
        let size = WireValidation.helloBytes + (exceeds ? 1 : 0)
        let message = try EncodedWireFixture([
            "type": "client/hello", "payload": ["name": "", "extension": String(repeating: "a", count: size - overhead)]
        ])
        let server = fixture.server
        let before = await server.clientJSONMessages(ofType: ClientHelloMessage.typeString).count
        do {
            try await fixture.connection.sendWrapped(message)
            #expect(!exceeds)
            #expect(await waitUntil {
                await server.clientJSONMessages(ofType: ClientHelloMessage.typeString).count == before + 1
            })
        } catch {
            #expect(exceeds)
            #expect(error as? ConfigurationError == .invalidClientHello)
            #expect(await fixture.server.clientJSONMessages(ofType: ClientHelloMessage.typeString).count == before)
        }
        await fixture.connection.shutdown()
    }

    @Test(arguments: [false, true])
    func pendingSentenceUTF8CheckedBeforeSend(_ exceeds: Bool) async throws {
        let fixture = try await makeEstablishedConnection()
        let sentence = String(repeating: "é", count: WireValidation.pendingMessageBytes / "é".utf8.count)
            + (exceeds ? "a" : "")
        let message = ClientPairPendingMessage(payload: ClientPairPendingPayload(pairingIndex: 0, message: sentence))
        do {
            try await fixture.connection.sendWrapped(message)
            #expect(!exceeds)
        } catch {
            #expect(exceeds)
            #expect(error as? ConfigurationError == .pairingMessageTooLong)
        }
        await fixture.connection.shutdown()
    }

    @Test(arguments: [false, true])
    func encodedHelloDepthCheckedBeforeSend(_ exceeds: Bool) async throws {
        let fixture = try await makeEstablishedConnection()
        var nested: Any = "leaf"
        let levels = WireValidation.helloDepth + (exceeds ? 1 : 0)
        // Root and payload account for the first two container levels.
        for _ in 2 ..< levels {
            nested = [nested]
        }
        let message = try EncodedWireFixture(["type": "client/hello", "payload": ["name": "", "extension": nested]])
        do {
            try await fixture.connection.sendWrapped(message)
            #expect(!exceeds)
        } catch {
            #expect(exceeds)
            #expect(error as? ConfigurationError == .invalidClientHello)
        }
        await fixture.connection.shutdown()
    }

    @Test(arguments: [-1, 0, maxMinBufferMs, maxMinBufferMs + 1])
    func localMinimumBufferRange(_ value: Int) throws {
        do {
            let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
            _ = try PlayerConfiguration(bufferCapacity: 1, supportedFormats: [format], minBufferMs: value)
            #expect((0 ... maxMinBufferMs).contains(value))
        } catch {
            #expect(!(0 ... maxMinBufferMs).contains(value))
        }
    }

    @Test(arguments: [-1, 0, maxMinBufferMs, maxMinBufferMs + 1])
    func publishedStateMinimumBufferRange(_ value: Int) throws {
        do {
            _ = try PlayerStateObject(requiredLeadTimeMs: maxMinBufferMs + 1, minBufferMs: value)
            #expect((0 ... maxMinBufferMs).contains(value))
        } catch {
            #expect(!(0 ... maxMinBufferMs).contains(value))
        }
    }

    @MainActor
    @Test(arguments: ["product_name", "manufacturer", "software_version", "mac_address"])
    func localDeviceInfoUTF8ValidatedAtInitialization(_ field: String) throws {
        let value = String(repeating: "é", count: WireValidation.nameBytes / "é".utf8.count) + "a"
        let info = DeviceInfo(
            productName: field == "product_name" ? value : nil,
            manufacturer: field == "manufacturer" ? value : nil,
            softwareVersion: field == "software_version" ? value : nil,
            macAddress: field == "mac_address" ? value : nil
        )
        #expect(throws: ConfigurationError.invalidClientHello) {
            _ = try SendspinClient(clientId: "boundary", name: "valid", roles: [.metadataV1], deviceInfo: info)
        }
    }

    @MainActor
    @Test(arguments: [false, true])
    func localNameUTF8ValidatedAtInitialization(_ exceeds: Bool) throws {
        let name = String(repeating: "é", count: WireValidation.nameBytes / "é".utf8.count) + (exceeds ? "a" : "")
        do {
            _ = try SendspinClient(clientId: "boundary", name: name, roles: [.metadataV1])
            #expect(!exceeds)
        } catch {
            #expect(exceeds)
            #expect(error as? ConfigurationError == .invalidClientHello)
        }
    }
}

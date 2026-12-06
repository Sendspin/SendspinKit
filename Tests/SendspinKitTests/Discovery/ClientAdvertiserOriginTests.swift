import Foundation
import Network
@testable import SendspinKit
import Testing

@Suite(.serialized)
struct ClientAdvertiserOriginTests {
    @Test("Origin headers reject the HTTP upgrade without yielding a transport", arguments: [
        "Origin: https://example.invalid", "Origin:", "oRiGiN: null"
    ])
    func rejectsOrigin(header: String) async throws {
        let factory = AdvertiserTestListenerFactory()
        defer { factory.listener?.cancel() }
        let advertiser = ClientAdvertiser(
            name: "Origin test", port: 0, path: SendspinDefaults.webSocketPath,
            listenerFactory: { try factory.makeListener(parameters: $0, port: $1) }
        )
        try await advertiser.start()
        let port = try #require(factory.listener?.port)
        let nwPort = try #require(NWEndpoint.Port(rawValue: port))
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        defer { connection.cancel() }
        let incoming = Task { await advertiser.connections.first(where: { _ in true }) }
        do {
            let response = try await runUnstructuredWithDeadline(
                .seconds(3), label: "Origin upgrade rejection",
                onTimeout: { connection.cancel(); await advertiser.stop() },
                operation: { try await Self.upgrade(connection, port: port, header: header) }
            )
            #expect(response.hasPrefix("HTTP/1.1 400"), "Expected upgrade rejection, got: \(response)")
            await advertiser.stop()
            #expect(await incoming.value == nil)
        } catch {
            await advertiser.stop()
            _ = await incoming.value
            throw error
        }
    }

    @Test("Concurrent mixed upgrades preserve client-first admission", arguments: 0 ..< 8)
    func concurrentMixedUpgrades(_: Int) async throws {
        let factory = AdvertiserTestListenerFactory()
        defer { factory.listener?.cancel() }
        let advertiser = ClientAdvertiser(
            name: "Mixed Origin test", port: 0, path: SendspinDefaults.webSocketPath,
            listenerFactory: { try factory.makeListener(parameters: $0, port: $1) }
        )
        try await advertiser.start()
        let port = try #require(factory.listener?.port)
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)\(SendspinDefaults.webSocketPath)"))
        let firstMessage = "{\"type\":\"client/init\",\"payload\":{}}"
        let consumer = Task {
            var admitted: [any SendspinTransport] = []
            for await transport in advertiser.connections {
                admitted.append(transport)
                try? await transport.sendRawText(firstMessage)
            }
            return admitted
        }
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for header in [nil, "Origin: https://example.invalid", "Origin:", "oRiGiN: null"] as [String?] {
                    group.addTask {
                        if let header {
                            let nwPort = try #require(NWEndpoint.Port(rawValue: port))
                            let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
                            defer { connection.cancel() }
                            let response = try await runUnstructuredWithDeadline(
                                .seconds(3), label: "mixed rejected upgrade",
                                onTimeout: { connection.cancel() },
                                operation: { try await Self.upgrade(connection, port: port, header: header) }
                            )
                            #expect(response.hasPrefix("HTTP/1.1 400"))
                        } else {
                            let peer = NWWebSocketTransport(url: url)
                            do {
                                try await runUnstructuredWithDeadline(
                                    .seconds(3), label: "mixed accepted upgrade",
                                    onTimeout: { await peer.disconnect() },
                                    operation: {
                                        try await peer.connect()
                                        let frame = await peer.nextFrame()
                                        if case let .text(text, _) = frame {
                                            #expect(text == firstMessage)
                                        } else {
                                            Issue.record("accepted peer must receive client/init first")
                                        }
                                    }
                                )
                            } catch {
                                await peer.disconnect()
                                throw error
                            }
                            await peer.disconnect()
                        }
                    }
                }
                try await group.waitForAll()
            }
            await advertiser.stop()
            let admitted = await consumer.value
            for transport in admitted {
                await transport.disconnect()
            }
            #expect(admitted.count == 1, "Only the Origin-free peer may be handed off; admitted \(admitted.count)")
        } catch {
            await advertiser.stop()
            for transport in await consumer.value {
                await transport.disconnect()
            }
            throw error
        }
    }

    private static func upgrade(_ connection: NWConnection, port: UInt16, header: String) async throws -> String {
        connection.start(queue: .global(qos: .userInitiated))
        let request = [
            "GET \(SendspinDefaults.webSocketPath) HTTP/1.1", "Host: 127.0.0.1:\(port)",
            "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
            "Sec-WebSocket-Version: 13", header, "", ""
        ].joined(separator: "\r\n")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: String(bytes: data ?? Data(), encoding: .utf8) ?? "")
                }
            }
        }
    }
}

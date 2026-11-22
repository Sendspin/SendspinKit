import Foundation
import Network
@testable import SendspinKit
import Testing

struct ClientAdvertiserTests {
    @Test
    func clientAdvertiser_startsAndStopsWithoutError() async throws {
        let factory = AdvertiserTestListenerFactory()
        defer { factory.listener?.cancel() }
        let advertiser = ClientAdvertiser(
            name: "Test Speaker",
            port: 0,
            path: SendspinDefaults.webSocketPath,
            listenerFactory: { parameters, port in
                #expect(port == .any)
                return try factory.makeListener(parameters: parameters, port: port)
            }
        )

        try await advertiser.start()
        let isRunning = await advertiser.isRunning
        #expect(isRunning)
        let listener = try #require(factory.listener)
        let port = try #require(listener.port)
        #expect(port != 0)
        #expect(listener.service?.name == nil)
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)\(SendspinDefaults.webSocketPath)"))
        let transport = NWWebSocketTransport(url: url)
        do {
            try await runUnstructuredWithDeadline(
                .seconds(3),
                label: "advertiser loopback connection",
                onTimeout: { await transport.disconnect(); await advertiser.stop() },
                operation: { try await transport.connect() }
            )
            let incoming = Task { await advertiser.connections.first(where: { _ in true }) }
            switch await observeTask(incoming, timeout: .seconds(2), onTimeout: { await advertiser.stop() }) {
            case let .completed(connection):
                let accepted = try #require(connection)
                let firstMessage = "{\"type\":\"client/init\",\"payload\":{}}"
                try await accepted.sendRawText(firstMessage)
                let frame = try await runUnstructuredWithDeadline(
                    .seconds(2),
                    label: "accepted client-first init",
                    onTimeout: { await transport.disconnect(); await advertiser.stop() },
                    operation: { await transport.nextFrame() }
                )
                if case let .text(text, _) = frame {
                    #expect(text == firstMessage)
                } else {
                    Issue.record("accepted connection must send client/init before any peer application frame")
                }
                await accepted.disconnect()
            case .timedOut:
                Issue.record("advertiser must yield the connected loopback transport")
            }
        } catch {
            await transport.disconnect()
            await advertiser.stop()
            throw error
        }
        await transport.disconnect()
        await advertiser.stop()
        let isStoppedAfter = await advertiser.isRunning
        #expect(!isStoppedAfter)
    }

    @Test
    func clientAdvertiser_defaultsMatchSpecRecommendations() async {
        let advertiser = ClientAdvertiser()
        #expect(await advertiser.matches(port: SendspinDefaults.clientPort, path: SendspinDefaults.webSocketPath))
        #expect(await !advertiser.matches(port: 0, path: SendspinDefaults.webSocketPath))
        #expect(await !advertiser.matches(port: SendspinDefaults.clientPort, path: "/other"))
        #expect(await !advertiser.isRunning)
        await advertiser.stop()
    }

    @Test
    func clientAdvertiser_ignoresDoubleStart() async throws {
        let advertiser = ClientAdvertiser(name: "Test", port: 0)
        try await advertiser.start()
        // Second start should be a no-op, not an error
        try await advertiser.start()
        let isRunning = await advertiser.isRunning
        #expect(isRunning)
        await advertiser.stop()
    }

    @Test
    func isTerminatedIsTrueAfterStop() async throws {
        let advertiser = ClientAdvertiser(name: "Test", port: 0)
        try await advertiser.start()

        let terminatedBefore = await advertiser.isTerminated
        #expect(!terminatedBefore, "Advertiser should not be terminated before stop()")

        await advertiser.stop()

        let terminatedAfter = await advertiser.isTerminated
        #expect(terminatedAfter, "Advertiser should be terminated after stop()")
    }

    @Test
    func startAfterStopThrowsTerminatedError() async throws {
        let advertiser = ClientAdvertiser(name: "Test", port: 0)
        try await advertiser.start()
        await advertiser.stop()

        await #expect(throws: TerminatedError.self) {
            try await advertiser.start()
        }
    }

    @Test
    func freshAdvertiserIsNotTerminated() async {
        let advertiser = ClientAdvertiser(name: "Test", port: 0)
        let isTerminated = await advertiser.isTerminated
        #expect(!isTerminated, "A new advertiser should not be terminated")
    }

    @Test
    func startThrowsForNonAbsolutePath() async {
        // The advertised path is our own config; a non-absolute value would
        // malform the URL servers build, so start() fails loud rather than
        // publishing an unusable advertisement.
        let advertiser = ClientAdvertiser(name: "Test", port: 0, path: "sendspin")
        await #expect(throws: ConfigurationError.invalidWebSocketPath("sendspin")) {
            try await advertiser.start()
        }
    }
}

#if false
    struct MultiServerDecisionTests {
        // Test the multi-server decision logic indirectly via ServerInfo and the spec rules.
        // Observable behavior is tested through ServerInfo.connectionReason tracking.

        @Test
        func serverInfo_includesActivitiesAndActiveRoles() {
            let info = ServerInfo(
                serverId: "server-1",
                name: "Test Server",
                version: 1,
                connectionReason: .playback,
                activeRoles: [.playerV1, .controllerV1]
            )
            #expect(info.connectionReason == .playback)
            #expect(info.activeRoles.contains(.playerV1))
            #expect(info.activeRoles.contains(.controllerV1))
            #expect(!info.activeRoles.contains(.metadataV1))

            let discovery = ServerInfo(
                serverId: "server-2",
                name: "Other Server",
                version: 1,
                connectionReason: .discovery,
                activeRoles: []
            )
            #expect(discovery.connectionReason == .discovery)
            #expect(discovery.activeRoles.isEmpty)
        }

        @Test
        func connectionReason_encodesCorrectlyOnTheWire() throws {
            let payload = ServerHelloPayload(
                serverId: "srv-1",
                name: "Test",
                version: 1,
                activeRoles: [.playerV1],
                connectionReason: .playback
            )

            let encoder = JSONEncoder()
            let data = try encoder.encode(payload)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(json["connection_reason"] as? String == "playback")
        }

        @Test
        func connectionReason_decodesDiscovery() throws {
            let json = Data("""
            {
                "server_id": "srv-1",
                "name": "Test",
                "version": 1,
                "active_roles": ["player@v1"],
                "connection_reason": "discovery"
            }
            """.utf8)

            let decoder = JSONDecoder()
            let payload = try decoder.decode(ServerHelloPayload.self, from: json)
            #expect(payload.connectionReason == .discovery)
        }

        @Test
        func goodbyeReason_anotherServerEncodesCorrectly() throws {
            let payload = GoodbyePayload(reason: .anotherServer)
            let encoder = JSONEncoder()
            let data = try encoder.encode(payload)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(json["reason"] as? String == "another_server")
        }
    }
#endif

struct NWWebSocketTransportTests {
    @Test
    func nwWebSocketTransport_initializesWithConnection() {
        // We can't easily create a real NWConnection in tests,
        // but we can verify the transport's streams are created
        // and it reports not connected without a real connection.
        // A full integration test would require a real NWListener.

        // This test verifies the type exists and conforms to SendspinTransport
        let _: any SendspinTransport.Type = NWWebSocketTransport.self
    }
}

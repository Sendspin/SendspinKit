import Foundation
import Network
@testable import SendspinKit
import Testing

struct NWWebSocketTransportRedirectTests {
    /// Spec, "Client-initiated connections": the client MUST NOT follow an HTTP redirect it
    /// receives in response to the upgrade request.
    @Test("A redirect answering the upgrade fails the dial without contacting its Location", arguments: ["ws", "http"])
    func redirectedUpgradeFailsWithoutDialingLocation(locationScheme: String) async throws {
        let target = LoopbackRawTCPListener()
        defer { target.stop() }
        let targetPort = try await target.start()
        let location = "\(locationScheme)://127.0.0.1:\(targetPort)\(SendspinDefaults.webSocketPath)"
        let redirector = LoopbackRawTCPListener(response: Self.redirectResponse(location: location))
        defer { redirector.stop() }
        let redirectorPort = try await redirector.start()

        let url = try #require(URL(string: "ws://127.0.0.1:\(redirectorPort)\(SendspinDefaults.webSocketPath)"))
        let transport = NWWebSocketTransport(url: url)
        let outcome = await outcomeOfUnstructuredOperation(
            timeout: .seconds(3),
            onTimeout: { await transport.disconnect() },
            operation: { try await transport.connect() }
        )
        switch outcome {
        case nil:
            Issue.record("the redirected dial neither failed nor connected within its deadline")
        case .success:
            Issue.record("a redirected upgrade must not produce a connected transport")
        case let .failure(error):
            if case TransportError.connectionFailed = error {} else {
                Issue.record("the redirected dial threw \(error) instead of TransportError.connectionFailed")
            }
        }

        // `closeReason` is set here only by the connection's failed or cancelled state, so the
        // marker below is dialed after the transport's connection can no longer open anything.
        let reachedTerminalState = await waitUntil { await transport.closeReason != nil }
        #expect(reachedTerminalState, "the failed dial must leave its connection in a terminal state")
        await transport.disconnect()

        let requestBytes = try #require(redirector.receivedBytes.first, "positive control: the redirector accepted the dial")
        let request = try #require(String(bytes: requestBytes, encoding: .utf8))
        #expect(request.hasPrefix("GET \(SendspinDefaults.webSocketPath) HTTP/1.1\r\n"), "positive control: the upgrade request arrived")
        #expect(request.lowercased().contains("upgrade: websocket"), "positive control: the request is a WebSocket upgrade")
        #expect(redirector.responsesIssued >= 1, "positive control: the redirect answered a complete request head")
        let responseSent = await waitUntil { redirector.responsesSent >= 1 }
        #expect(responseSent, "positive control: the redirect response left the listener without error")

        // The target records connections in accept order, so a followed redirect would precede the marker.
        let marker = Data("redirect-target-marker-\(UUID().uuidString)".utf8)
        let markerConnection = try NWConnection(host: "127.0.0.1", port: #require(NWEndpoint.Port(rawValue: targetPort)), using: .tcp)
        defer { markerConnection.cancel() }
        markerConnection.start(queue: .global(qos: .userInitiated))
        markerConnection.send(content: marker, completion: .contentProcessed { _ in })
        let markerArrived = await waitUntil { target.receivedBytes.contains(marker) }
        #expect(markerArrived, "positive control: the Location target accepts and records connections")
        #expect(target.receivedBytes == [marker], "the Location target must receive only the test's own marker connection")
    }

    private static func redirectResponse(location: String) -> Data {
        let lines = ["HTTP/1.1 302 Found", "Location: \(location)", "Content-Length: 0", "Connection: close", "", ""]
        return Data(lines.joined(separator: "\r\n").utf8)
    }
}

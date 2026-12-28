import Foundation
import Network
@testable import SendspinKit
import Testing

struct ClientAdvertiserOriginProbeTests {
    @Test("Real advertiser fixtures restrict incoming traffic to loopback")
    func fixtureRequiresLoopback() throws {
        let parameters = NWParameters.tcp
        let factory = AdvertiserTestListenerFactory()
        let listener = try factory.makeListener(parameters: parameters, port: .any)
        defer { listener.cancel() }
        #expect(parameters.requiredInterfaceType == .loopback)
    }

    @Test("Parallel one-peer listener Origin correlation", arguments: 0 ..< 48)
    func correlate(index: Int) async throws {
        let tag = UUID().uuidString
        let header = ["", "Origin: https://example.invalid", "Origin:", "oRiGiN: null"][index % 4]
        let factory = AdvertiserTestListenerFactory()
        defer { factory.listener?.cancel() }
        let advertiser = ClientAdvertiser(
            name: "Origin probe", port: 0, path: SendspinDefaults.webSocketPath,
            diagnostic: { print("ORIGINPROBE tag=\(tag) \($0)") },
            listenerFactory: { try factory.makeListener(parameters: $0, port: $1) }
        )
        try await advertiser.start()
        let port = try #require(factory.listener?.port)
        let nwPort = try #require(NWEndpoint.Port(rawValue: port))
        let peer = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        defer { peer.cancel() }
        let incoming = Task { await advertiser.connections.first(where: { _ in true }) }
        do {
            let response = try await runUnstructuredWithDeadline(
                .seconds(3), label: "Origin correlation",
                onTimeout: { peer.cancel(); await advertiser.stop() },
                operation: {
                    try await ClientAdvertiserOriginTests.upgrade(
                        peer, port: port,
                        header: "X-Sendspin-Probe: \(tag)" + (header.isEmpty ? "" : "\r\n\(header)")
                    )
                }
            )
            let status = response.components(separatedBy: "\r\n").first ?? ""
            let markers = response.components(separatedBy: "\r\n").filter {
                $0.lowercased().hasPrefix(clientAdvertiserUpgradeHeader.lowercased() + ":")
            }
            print(
                "ORIGINPROBE tag=\(tag) t=\(DispatchTime.now().uptimeNanoseconds)"
                    + " clientlocal=\(String(describing: peer.currentPath?.localEndpoint)) remote=\(peer.endpoint)"
                    + " status=\(status) markers=\(markers)"
            )
            #expect(status.hasPrefix(header.isEmpty ? "HTTP/1.1 101" : "HTTP/1.1 400"))
            if !header.isEmpty {
                await advertiser.stop()
            }
            let transport = try await runUnstructuredWithDeadline(
                .seconds(3), label: "Origin probe admission",
                onTimeout: { peer.cancel(); await advertiser.stop() },
                operation: { await incoming.value }
            )
            if header.isEmpty {
                #expect(transport != nil)
            }
            await advertiser.stop()
            print("ORIGINPROBE tag=\(tag) incoming=\(transport != nil)")
            if let transport {
                await transport.disconnect()
            }
            if !header.isEmpty {
                #expect(transport == nil)
            }
        } catch {
            await advertiser.stop()
            if let transport = await incoming.value {
                await transport.disconnect()
            }
            throw error
        }
    }
}

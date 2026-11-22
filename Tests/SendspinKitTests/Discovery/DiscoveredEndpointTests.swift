import Foundation
import Network
@testable import SendspinKit
import Testing

struct DiscoveredEndpointTests {
    @Test(arguments: ["/", "/sendspin", "/a%20b", "/a%2Fb", "/%C3%A9", "/%3F%23", "/a:@!$&'()*+,;=~._-/b//"])
    func validPaths(path: String) {
        #expect(DiscoveredEndpoint.validPath(path))
    }

    @Test(arguments: ["", "sendspin", "//authority", "/a?query", "/a#fragment", "/%", "/%0", "/%gg", "/a b", "/é", "/a\\b", "/\n"])
    func invalidPaths(path: String) {
        #expect(!DiscoveredEndpoint.validPath(path))
    }

    @Test(arguments: ["127.0.0.1", "127.42.0.1", "0.0.0.0", "::", "::1", "::ffff:127.0.0.1", "::ffff:0.0.0.0", "fe80::1"])
    func unsafeAddresses(address: String) throws {
        let remote = try NWEndpoint.hostPort(host: .init(address), port: #require(.init(rawValue: SendspinDefaults.serverPort)))
        #expect(DiscoveredEndpoint.resolve([remote], path: SendspinDefaults.webSocketPath) == nil)
        #expect(ServerDiscovery
            .resolvedServer(serviceName: "server", remoteEndpoint: remote, metadata: ["path": SendspinDefaults.webSocketPath]) == nil)
    }

    @Test
    func scopedIPv4UsesNumericHost() throws {
        let address = try #require(IPv4Address("169.254.1.2%lo0"))
        let port = try #require(NWEndpoint.Port(rawValue: SendspinDefaults.serverPort))
        let result = try #require(DiscoveredEndpoint.resolve([.hostPort(host: .ipv4(address), port: port)], path: "/"))
        #expect(result.hostname == "169.254.1.2")
        #expect(result.url.absoluteString == "ws://169.254.1.2:\(SendspinDefaults.serverPort)/")
    }

    @Test
    func scopedLinkLocal() throws {
        let address = try #require(IPv6Address("fe80::1234%lo0"))
        let interface = try #require(address.interface)
        let port = try #require(NWEndpoint.Port(rawValue: SendspinDefaults.serverPort))
        let result = try #require(DiscoveredEndpoint.resolve([.hostPort(host: .ipv6(address), port: port)], path: "/a%2Fb"))
        #expect(result.url.absoluteString == "ws://[fe80::1234%25\(interface.name)]:\(SendspinDefaults.serverPort)/a%2Fb")
        let host = try #require(result.url.host(percentEncoded: false))
        #expect(host.contains("%\(interface.name)"))
    }

    @Test(arguments: ["/a?query", "/a#fragment", "/%zz", "//other", "@other/", "", "/é"])
    func invalidPathsCannotProduceServer(path: String) throws {
        let port = try #require(NWEndpoint.Port(rawValue: SendspinDefaults.serverPort))
        #expect(ServerDiscovery.resolvedServer(
            serviceName: "server",
            remoteEndpoint: .hostPort(host: .init("192.0.2.1"), port: port),
            metadata: ["path": path]
        ) == nil)
    }

    @Test
    func resolutionFailureCannotProduceLocalhost() throws {
        let metadata = ["path": SendspinDefaults.webSocketPath]
        #expect(ServerDiscovery.resolvedServer(serviceName: "server", remoteEndpoint: nil, metadata: metadata) == nil)
        let service = NWEndpoint.service(name: "server", type: SendspinDefaults.serverServiceType, domain: "local.", interface: nil)
        #expect(ServerDiscovery.resolvedServer(serviceName: "server", remoteEndpoint: service, metadata: metadata) == nil)
        let port = try #require(NWEndpoint.Port(rawValue: SendspinDefaults.serverPort))
        let unresolved = NWEndpoint.hostPort(host: .name("server.local", nil), port: port)
        #expect(ServerDiscovery.resolvedServer(serviceName: "server", remoteEndpoint: unresolved, metadata: metadata) == nil)
    }

    @Test
    func unknownTXTDoesNotOverrideTransportOrMissingPath() throws {
        let port = try #require(NWEndpoint.Port(rawValue: SendspinDefaults.serverPort))
        let remote = NWEndpoint.hostPort(host: .init("192.0.2.1"), port: port)
        var metadata = ["scheme": "wss", "host": "127.0.0.1", "port": "0", "future": "<unvalidated>"]
        #expect(ServerDiscovery.resolvedServer(serviceName: "server", remoteEndpoint: remote, metadata: metadata) == nil)
        metadata["path"] = "/%C3%A9%3F%23"
        let server = try #require(ServerDiscovery.resolvedServer(serviceName: "server", remoteEndpoint: remote, metadata: metadata))
        #expect(server.url.absoluteString == "ws://192.0.2.1:\(SendspinDefaults.serverPort)/%C3%A9%3F%23")
        #expect(server.name == "server")
        #expect(server.metadata["future"] == "<unvalidated>")
        #expect(DiscoveredEndpoint.resolve([.hostPort(host: .init("192.0.2.1"), port: .any)], path: "/") == nil)
    }

    @Test
    func safeAddressesAndUnresolved() throws {
        let port = try #require(NWEndpoint.Port(rawValue: SendspinDefaults.serverPort))
        #expect(DiscoveredEndpoint.resolve([], path: SendspinDefaults.webSocketPath) == nil)
        #expect(DiscoveredEndpoint.resolve(
            [.service(name: "server", type: SendspinDefaults.serverServiceType, domain: "local.", interface: nil)],
            path: "/"
        ) == nil)
        let result = try #require(DiscoveredEndpoint.resolve([
            .hostPort(host: .init("::1"), port: port),
            .hostPort(host: .init("192.168.1.2"), port: port)
        ], path: "/a%20b"))
        #expect(result.url.absoluteString == "ws://192.168.1.2:\(SendspinDefaults.serverPort)/a%20b")
        let ipv6 = try #require(DiscoveredEndpoint.resolve([.hostPort(host: .init("2001:db8::1"), port: port)], path: "/"))
        #expect(ipv6.url.absoluteString == "ws://[2001:db8::1]:\(SendspinDefaults.serverPort)/")
        #expect(DiscoveredEndpoint.resolve([.hostPort(host: .init("192.168.1.2"), port: port)], path: nil) == nil)
    }
}

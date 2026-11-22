import Network
import os
@testable import SendspinKit
import Testing

struct DiscoveryOrderingTests {
    private final class NetworkMock: Sendable {
        let browsers = OSAllocatedUnfairLock(initialState: [DiscoveryCallbackSequence]())
        let resolutions = OSAllocatedUnfairLock(initialState: [DiscoveryResolution]())

        func discovery() -> ServerDiscovery {
            ServerDiscovery(
                startBrowser: { browser in self.browsers.withLock { $0.append(browser) } },
                resolveService: { resolution in self.resolutions.withLock { $0.append(resolution) } }
            )
        }

        func browser() throws -> DiscoveryCallbackSequence {
            try #require(browsers.withLock { $0.last })
        }

        func resolution() throws -> DiscoveryResolution {
            try #require(resolutions.withLock { $0.last })
        }

        var resolveCount: Int {
            resolutions.withLock { $0.count }
        }

        var browserCount: Int {
            browsers.withLock { $0.count }
        }
    }

    private let name = "test-service"
    private var service: DiscoveryService {
        DiscoveryService(
            endpoint: .service(name: name, type: SendspinDefaults.serverServiceType, domain: "local.", interface: nil),
            metadata: ["path": SendspinDefaults.webSocketPath]
        )
    }

    private func remote(_ host: String) -> NWEndpoint {
        .hostPort(host: .init(host), port: .init(rawValue: SendspinDefaults.serverPort)!)
    }

    @Test
    func reversedAddRemoveAdmissionCannotResolveGoneService() async throws {
        let network = NetworkMock()
        let discovery = network.discovery()
        try await discovery.startDiscovery()
        let browser = try network.browser()
        let added = browser.snapshot([name: service])
        let removed = browser.snapshot([:])
        await discovery.handleBrowseSnapshot(removed)
        await discovery.handleBrowseSnapshot(added)
        #expect(network.resolveCount == 0)
        #expect(await discovery.sortedDiscoveries().isEmpty)
        await discovery.stopDiscovery()
    }

    @Test
    func newestWholeSnapshotRetainsServicesFromSkippedCallbacks() async throws {
        let network = NetworkMock()
        let discovery = network.discovery()
        try await discovery.startDiscovery()
        let browser = try network.browser()
        let added = browser.snapshot([name: service])
        let unchanged = browser.snapshot([name: service])
        await discovery.handleBrowseSnapshot(unchanged)
        await discovery.handleBrowseSnapshot(added)
        #expect(network.resolveCount == 1)
        try await discovery.completeResolution(network.resolution(), remoteEndpoint: remote("192.0.2.1"))
        #expect(await discovery.sortedDiscoveries().map(\.serviceName) == [name])
        await discovery.stopDiscovery()
    }

    @Test
    func oldGenerationCannotOverwriteReaddedIdenticalService() async throws {
        let network = NetworkMock()
        let discovery = network.discovery()
        try await discovery.startDiscovery()
        let browser = try network.browser()
        await discovery.handleBrowseSnapshot(browser.snapshot([name: service]))
        let old = try network.resolution()
        await discovery.handleBrowseSnapshot(browser.snapshot([:]))
        await discovery.completeResolution(old, remoteEndpoint: remote("192.0.2.1"))
        #expect(await discovery.sortedDiscoveries().isEmpty)
        await discovery.handleBrowseSnapshot(browser.snapshot([name: service]))
        let current = try network.resolution()
        await discovery.completeResolution(current, remoteEndpoint: remote("192.0.2.2"))
        await discovery.completeResolution(old, remoteEndpoint: remote("192.0.2.1"))
        #expect(await discovery.sortedDiscoveries().map(\.hostname) == ["192.0.2.2"])
        await discovery.stopDiscovery()
    }

    @Test
    func queuedCallbacksAfterStopCannotResolveOrRestart() async throws {
        let network = NetworkMock()
        let discovery = network.discovery()
        try await discovery.startDiscovery()
        let browser = try network.browser()
        await discovery.handleBrowseSnapshot(browser.snapshot([name: service]))
        let resolution = try network.resolution()
        let queued = browser.snapshot([name: service])
        await discovery.stopDiscovery()
        await discovery.handleBrowseSnapshot(queued)
        await discovery.completeResolution(resolution, remoteEndpoint: remote("192.0.2.1"))
        await discovery.handleStateChange(.failed(.posix(.ENETDOWN)), epoch: browser.epoch)
        #expect(network.resolveCount == 1)
        #expect(network.browserCount == 1)
        #expect(await discovery.sortedDiscoveries().isEmpty)
        #expect(await discovery.isTerminated)
    }

    @Test(arguments: [false, true])
    func failedBrowserWithdrawsPublishedServiceBeforeReplacement(hasUnrelatedService: Bool) async throws {
        let network = NetworkMock()
        let discovery = network.discovery()
        try await discovery.startDiscovery()
        let oldBrowser = try network.browser()
        await discovery.handleBrowseSnapshot(oldBrowser.snapshot([name: service]))
        let oldResolution = try network.resolution()
        await discovery.completeResolution(oldResolution, remoteEndpoint: remote("192.0.2.1"))
        #expect(await discovery.sortedDiscoveries().map(\.serviceName) == [name])

        await discovery.handleStateChange(.failed(.posix(.ENETDOWN)), epoch: oldBrowser.epoch)
        #expect(await discovery.sortedDiscoveries().isEmpty)
        #expect(await !(discovery.isTerminated))
        let current = try network.browser()
        let unrelatedName = "unrelated-service"
        let unrelated = DiscoveryService(
            endpoint: .service(name: unrelatedName, type: SendspinDefaults.serverServiceType, domain: "local.", interface: nil),
            metadata: ["path": SendspinDefaults.webSocketPath]
        )
        await discovery.handleBrowseSnapshot(current.snapshot(hasUnrelatedService ? [unrelatedName: unrelated] : [:]))
        #expect(await discovery.sortedDiscoveries().isEmpty)
        if hasUnrelatedService {
            try await discovery.completeResolution(network.resolution(), remoteEndpoint: remote("192.0.2.2"))
        }
        await discovery.handleBrowseSnapshot(oldBrowser.snapshot([name: service]))
        await discovery.completeResolution(oldResolution, remoteEndpoint: remote("192.0.2.1"))
        await discovery.handleStateChange(.failed(.posix(.ENETDOWN)), epoch: oldBrowser.epoch)
        let replacementNames = hasUnrelatedService ? [unrelatedName] : []
        #expect(await discovery.sortedDiscoveries().map(\.serviceName) == replacementNames)
        #expect(network.browserCount == 2)
        await discovery.stopDiscovery()
        #expect(await discovery.sortedDiscoveries().isEmpty)
        #expect(await discovery.isTerminated)

        var snapshots: [[String]] = []
        for await servers in await discovery.servers {
            snapshots.append(servers.map(\.serviceName))
        }
        let expected = hasUnrelatedService
            ? [[], [name], [], [], [unrelatedName], []]
            : [[], [name], [], []]
        #expect(snapshots == expected)
    }

    @Test
    func stopWithdrawsPublishedServiceBeforeFinishingStream() async throws {
        let network = NetworkMock()
        let discovery = network.discovery()
        try await discovery.startDiscovery()
        let browser = try network.browser()
        await discovery.handleBrowseSnapshot(browser.snapshot([name: service]))
        try await discovery.completeResolution(network.resolution(), remoteEndpoint: remote("192.0.2.1"))
        await discovery.stopDiscovery()
        #expect(await discovery.sortedDiscoveries().isEmpty)
        #expect(await discovery.isTerminated)
        var snapshots: [[String]] = []
        for await servers in await discovery.servers {
            snapshots.append(servers.map(\.serviceName))
        }
        #expect(snapshots == [[], [name], []])
    }

    @Test
    func replacedBrowserCannotRemovePublishOrRestartCurrentBrowser() async throws {
        let network = NetworkMock()
        let discovery = network.discovery()
        try await discovery.startDiscovery()
        let oldBrowser = try network.browser()
        await discovery.handleBrowseSnapshot(oldBrowser.snapshot([name: service]))
        let oldResolution = try network.resolution()
        let oldRemoved = oldBrowser.snapshot([:])
        let oldAdded = oldBrowser.snapshot([name: service])
        await discovery.handleStateChange(.failed(.posix(.ENETDOWN)), epoch: oldBrowser.epoch)
        let current = try network.browser()
        #expect(current.epoch != oldBrowser.epoch)
        #expect(await !(discovery.isTerminated))
        await discovery.handleBrowseSnapshot(current.snapshot([name: service]))
        try await discovery.completeResolution(network.resolution(), remoteEndpoint: remote("192.0.2.2"))
        await discovery.handleBrowseSnapshot(oldRemoved)
        await discovery.handleBrowseSnapshot(oldAdded)
        await discovery.completeResolution(oldResolution, remoteEndpoint: remote("192.0.2.1"))
        await discovery.handleStateChange(.failed(.posix(.ENETDOWN)), epoch: oldBrowser.epoch)
        #expect(network.resolveCount == 2)
        #expect(network.browserCount == 2)
        #expect(await discovery.sortedDiscoveries().map(\.hostname) == ["192.0.2.2"])
        await discovery.stopDiscovery()
    }
}

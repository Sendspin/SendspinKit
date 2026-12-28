import Foundation
@testable import SendspinKit
import Testing

/// Suspends chosen facade artwork applications, numbered by arrival, until the test releases them.
private actor SequencedArtworkObserver {
    private let heldArrivals: Set<Int>
    private var arrivals = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    /// Applications that ran to their end, whether or not they changed the facade.
    private(set) var finishedCount = 0

    init(holdingArrivals heldArrivals: Set<Int> = []) {
        self.heldArrivals = heldArrivals
    }

    var heldCount: Int {
        held.count
    }

    func willApply() async {
        arrivals += 1
        guard heldArrivals.contains(arrivals) else { return }
        await withCheckedContinuation { held.append($0) }
    }

    func didApply() {
        finishedCount += 1
    }

    func releaseHeld() {
        let waiting = held
        held.removeAll()
        for continuation in waiting {
            continuation.resume()
        }
    }
}

/// Suspends the facade's control events from `close()` until `open()`.
private actor ControlEventGate {
    private var closed = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var waitingCount: Int {
        waiting.count
    }

    func close() {
        closed = true
    }

    func pass() async {
        guard closed else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        closed = false
        let held = waiting
        waiting.removeAll()
        for continuation in held {
            continuation.resume()
        }
    }
}

/// How a second session takes over as primary from the session that showed an image.
enum ArtworkOwnerReplacement: Sendable, CaseIterable {
    /// The first session has playback, so the second session's playback retires it.
    case displaced
    /// The first session has no activities, so it stays admitted beside the new primary.
    case parked
}

/// How the primary session's artwork stops without delivering an image or a clear.
enum ArtworkEnding: Sendable, CaseIterable {
    case streamEnd
    case activationWithoutArtworkRole
}

@MainActor
struct ArtworkChannelClearTests {
    private static let pastTimestamp: Int64 = -1_000_000_000
    private static let album = StreamArtworkChannelConfig(source: .album, format: .jpeg, width: 300, height: 300)
    private static let artist = StreamArtworkChannelConfig(source: .artist, format: .png, width: 300, height: 300)
    private static let unstreamed = StreamArtworkChannelConfig(source: .none)

    private struct Session {
        let client: SendspinClient
        let server: MockNoiseServer
        let connection: SendspinConnection
    }

    /// A client streaming album artwork on channel 0 and artist artwork on channel 1.
    private func twoChannelSession(observer: SequencedArtworkObserver, activities: Set<Activity> = [.playback]) async throws -> Session {
        let client = try SendspinClient(
            clientId: "test-client",
            name: "Test Client",
            roles: [.artworkV1],
            artworkConfig: ArtworkConfiguration(channels: [
                ArtworkChannel(source: .album, format: .jpeg, width: 300, height: 300),
                ArtworkChannel(source: .artist, format: .png, width: 300, height: 300)
            ])
        )
        client.artworkObserverWillApply = { await observer.willApply() }
        client.artworkObserverDidApply = { await observer.didApply() }
        let server = try await connectClient(client, activeRoles: [.artworkV1], activities: activities)
        try await start(server, channels: [Self.album, Self.artist])
        try #require(await waitUntil { await MainActor.run { client.artworkStreamActive } })
        let connection = try #require(client.connection)
        try await connection.sendClientState()
        return Session(client: client, server: server, connection: connection)
    }

    private func start(_ server: MockNoiseServer, channels: [StreamArtworkChannelConfig]) async throws {
        let message = StreamStartMessage(payload: StreamStartPayload(
            player: nil, artwork: StreamStartArtwork(channels: channels), visualizer: nil
        ))
        try await server.sendJSON(#require(String(data: JSONEncoder().encode(message), encoding: .utf8)))
    }

    private func announce(channel: Int, size: Int) -> Data {
        var bytes = Data([BinaryMessageType.artworkChannel0.rawValue + UInt8(channel), ArtworkWireMessage.announceFlag])
        var timestamp = Self.pastTimestamp.bigEndian
        var totalSize = UInt32(size).bigEndian
        bytes.append(Data(bytes: &timestamp, count: MemoryLayout<Int64>.size))
        bytes.append(Data(bytes: &totalSize, count: MemoryLayout<UInt32>.size))
        return bytes
    }

    private func sendImage(_ image: Data, channel: Int, via server: MockNoiseServer) async {
        await server.injectBinary(announce(channel: channel, size: image.count))
        await server.injectBinary(Data([BinaryMessageType.artworkChannel0.rawValue + UInt8(channel), 0]) + image)
    }

    private func sendEmptyImage(channel: Int, via server: MockNoiseServer) async {
        await server.injectBinary(announce(channel: channel, size: 0))
    }

    /// Shows `image` on channel 0 as the session's first delivery.
    private func showFirstImage(_ image: Data, in session: Session, observer: SequencedArtworkObserver) async throws {
        await sendImage(image, channel: 0, via: session.server)
        try #require(await waitUntil { await observer.finishedCount == 1 })
        #expect(session.client.currentArtwork?.data == image)
    }

    @Test
    func stopClearAppliedAfterTheChannelRestartsStillClears() async throws {
        let observer = SequencedArtworkObserver(holdingArrivals: [2])
        let session = try await twoChannelSession(observer: observer)
        try await showFirstImage(Data([5]), in: session, observer: observer)

        try await start(session.server, channels: [Self.unstreamed, Self.artist])
        try #require(await waitUntil { await observer.heldCount == 1 })
        try await start(session.server, channels: [Self.album, Self.artist])
        try #require(await waitUntil { await session.connection.artworkStreamChannels.first == Self.album })

        await observer.releaseHeld()
        try #require(await waitUntil { await observer.finishedCount == 2 })
        #expect(session.client.currentArtwork == nil, "Restarting the channel must not cancel the clear its stop delivered")
        await session.client.disconnect()
    }

    @Test
    func emptyImageAppliedAfterTheChannelIsReconfiguredStillClears() async throws {
        let observer = SequencedArtworkObserver(holdingArrivals: [2])
        let session = try await twoChannelSession(observer: observer)
        try await showFirstImage(Data([6]), in: session, observer: observer)

        await sendEmptyImage(channel: 0, via: session.server)
        try #require(await waitUntil { await observer.heldCount == 1 })
        let changed = StreamArtworkChannelConfig(source: .album, format: .png, width: 300, height: 300)
        try await start(session.server, channels: [changed, Self.artist])
        try #require(await waitUntil { await session.connection.artworkStreamChannels.first == changed })

        await observer.releaseHeld()
        try #require(await waitUntil { await observer.finishedCount == 2 })
        #expect(session.client.currentArtwork == nil, "Reconfiguring the channel must not cancel a clear already delivered")
        await session.client.disconnect()
    }

    @Test
    func stopClearAppliedAfterANewerImageDoesNotWipeIt() async throws {
        let observer = SequencedArtworkObserver(holdingArrivals: [2])
        let session = try await twoChannelSession(observer: observer)
        try await showFirstImage(Data([7]), in: session, observer: observer)

        try await start(session.server, channels: [Self.unstreamed, Self.artist])
        try #require(await waitUntil { await observer.heldCount == 1 })
        try await start(session.server, channels: [Self.album, Self.artist])
        let newer = Data([8])
        await sendImage(newer, channel: 0, via: session.server)
        try #require(await waitUntil { await observer.finishedCount == 2 })
        #expect(session.client.currentArtwork?.data == newer)

        await observer.releaseHeld()
        try #require(await waitUntil { await observer.finishedCount == 3 })
        #expect(session.client.currentArtwork?.data == newer, "A clear delivered before the image must not empty it")
        await session.client.disconnect()
    }

    @Test
    func deliveredImageSurvivesItsChannelsReconfiguration() async throws {
        let observer = SequencedArtworkObserver(holdingArrivals: [1])
        let session = try await twoChannelSession(observer: observer)
        let image = Data([9])
        await sendImage(image, channel: 0, via: session.server)
        try #require(await waitUntil { await observer.heldCount == 1 })

        let changed = StreamArtworkChannelConfig(source: .album, format: .png, width: 300, height: 300)
        try await start(session.server, channels: [changed, Self.artist])
        try #require(await waitUntil { await session.connection.artworkStreamChannels.first == changed })

        await observer.releaseHeld()
        try #require(await waitUntil { await observer.finishedCount == 1 })
        #expect(session.client.currentArtwork?.channel == 0)
        #expect(session.client.currentArtwork?.data == image, "A configuration change discards only an undelivered image")
        await session.client.disconnect()
    }

    @Test
    func olderImageAppliedLateDoesNotReplaceANewerImageOnAnotherChannel() async throws {
        let observer = SequencedArtworkObserver(holdingArrivals: [1])
        let session = try await twoChannelSession(observer: observer)
        await sendImage(Data([10]), channel: 1, via: session.server)
        try #require(await waitUntil { await observer.heldCount == 1 })
        let newer = Data([11])
        await sendImage(newer, channel: 0, via: session.server)
        try #require(await waitUntil { await observer.finishedCount == 1 })
        #expect(session.client.currentArtwork?.data == newer)

        await observer.releaseHeld()
        try #require(await waitUntil { await observer.finishedCount == 2 })
        #expect(session.client.currentArtwork?.channel == 0)
        #expect(session.client.currentArtwork?.data == newer)
        await session.client.disconnect()
    }

    @Test
    func imageAppliedAfterItsChannelsLaterClearEmptiesAnotherChannelsOlderImage() async throws {
        let observer = SequencedArtworkObserver(holdingArrivals: [2])
        let session = try await twoChannelSession(observer: observer)
        let older = Data([16])
        await sendImage(older, channel: 1, via: session.server)
        try #require(await waitUntil { await observer.finishedCount == 1 })
        await sendImage(Data([17]), channel: 0, via: session.server)
        try #require(await waitUntil { await observer.heldCount == 1 })
        await sendEmptyImage(channel: 0, via: session.server)
        try #require(await waitUntil { await observer.finishedCount == 2 })
        #expect(session.client.currentArtwork?.data == older)

        await observer.releaseHeld()
        try #require(await waitUntil { await observer.finishedCount == 3 })
        #expect(session.client.currentArtwork == nil, "In delivery order the held image replaced the older one and was then cleared")
        await session.client.disconnect()
    }

    @Test(arguments: ArtworkOwnerReplacement.allCases, ArtworkEnding.allCases)
    func imageFromAReplacedSessionIsClearedWhenTheNewPrimarysArtworkStops(
        _ replacement: ArtworkOwnerReplacement, _ ending: ArtworkEnding
    ) async throws {
        let observer = SequencedArtworkObserver()
        let first = try await twoChannelSession(observer: observer, activities: replacement == .parked ? [] : [.playback])
        let client = first.client
        try await showFirstImage(Data([18]), in: first, observer: observer)

        let second = try await connectClient(client, activeRoles: [.artworkV1])
        try #require(client.connection != nil && client.connection !== first.connection)
        try #require((client.pairingConnection === first.connection) == (replacement == .parked))
        try #require(await waitUntil { await MainActor.run { client.currentActivities == [.playback] } })

        switch ending {
        case .streamEnd:
            try await start(second, channels: [Self.album])
            try #require(await waitUntil { await MainActor.run { client.artworkStreamActive } })
            try await endArtworkStream(via: second)
            try #require(await waitUntil { await MainActor.run { !client.artworkStreamActive } })
        case .activationWithoutArtworkRole:
            try await second.sendActivation(activities: [], activeRoles: [])
            try #require(await waitUntil { await MainActor.run { client.currentActivities.isEmpty } })
        }
        #expect(client.currentArtwork == nil, "Another session's image must not outlive the primary session's artwork")
        await client.disconnect()
    }

    private func endArtworkStream(via server: MockNoiseServer) async throws {
        let end = StreamEndMessage(payload: StreamEndPayload(roles: [StreamRole.artwork.rawValue]))
        try await server.sendJSON(#require(String(data: JSONEncoder().encode(end), encoding: .utf8)))
    }

    @Test
    func streamEndClearsTheCurrentImageAndDropsAQueuedOne() async throws {
        let observer = SequencedArtworkObserver(holdingArrivals: [2])
        let session = try await twoChannelSession(observer: observer)
        try await showFirstImage(Data([14]), in: session, observer: observer)
        await sendImage(Data([15]), channel: 0, via: session.server)
        try #require(await waitUntil { await observer.heldCount == 1 })

        try await endArtworkStream(via: session.server)
        try #require(await waitUntil { await MainActor.run { !session.client.artworkStreamActive } })
        #expect(session.client.currentArtwork == nil, "Ending the artwork stream clears the current image")

        await observer.releaseHeld()
        try #require(await waitUntil { await observer.finishedCount == 2 })
        #expect(session.client.currentArtwork == nil, "An image queued before the stream ended must not reappear")
        await session.client.disconnect()
    }

    @Test
    func streamEndAppliedAfterTheNextStreamsImageDoesNotWipeIt() async throws {
        let observer = SequencedArtworkObserver()
        let session = try await twoChannelSession(observer: observer)
        let gate = ControlEventGate()
        session.client.controlEventWillApply = { await gate.pass() }
        let streamEndApplied = TestBox(false)
        let events = session.client.events()
        let watcher = Task {
            for await event in events {
                if case .streamEnded = event {
                    await streamEndApplied.set(true)
                }
            }
        }
        defer { watcher.cancel() }
        try await showFirstImage(Data([12]), in: session, observer: observer)

        await gate.close()
        try await endArtworkStream(via: session.server)
        try #require(await waitUntil { await gate.waitingCount == 1 })
        try await start(session.server, channels: [Self.album, Self.artist])
        let next = Data([13])
        await sendImage(next, channel: 0, via: session.server)
        try #require(await waitUntil { await observer.finishedCount == 2 })
        #expect(session.client.currentArtwork?.data == next)

        await gate.open()
        try #require(await waitUntil { await streamEndApplied.value })
        #expect(session.client.currentArtwork?.data == next, "The ended stream's end must not empty the next stream's image")
        await session.client.disconnect()
    }

    @Test
    func queuedImageCannotRepopulateAStoppedChannel() async throws {
        let observer = SequencedArtworkObserver(holdingArrivals: [2])
        let session = try await twoChannelSession(observer: observer)
        let shown = Data([1])
        let queued = Data([2])
        await sendImage(shown, channel: 0, via: session.server)
        try #require(await waitUntil { await observer.finishedCount == 1 })
        #expect(session.client.currentArtwork?.data == shown)
        await sendImage(queued, channel: 0, via: session.server)
        try #require(await waitUntil { await observer.heldCount == 1 })

        try await start(session.server, channels: [Self.unstreamed, Self.artist])
        try #require(await waitUntil { await observer.finishedCount == 2 })
        #expect(session.client.currentArtwork == nil, "Stopping a channel clears its current image")

        await observer.releaseHeld()
        try #require(await waitUntil { await observer.finishedCount == 3 })
        #expect(session.client.currentArtwork == nil, "An image queued before the channel stopped must not reappear")
        await session.client.disconnect()
    }

    @Test
    func queuedImageOnAnUnchangedChannelSurvivesAnotherChannelsChange() async throws {
        let observer = SequencedArtworkObserver(holdingArrivals: [1])
        let session = try await twoChannelSession(observer: observer)
        let connection = session.connection
        let image = Data([3])
        await sendImage(image, channel: 1, via: session.server)
        try #require(await waitUntil { await observer.heldCount == 1 })

        let changed = StreamArtworkChannelConfig(source: .artist, format: .jpeg, width: 300, height: 300)
        try await start(session.server, channels: [changed, Self.artist])
        try #require(await waitUntil { await connection.artworkStreamChannels.first == changed })

        await observer.releaseHeld()
        try #require(await waitUntil { await observer.finishedCount == 1 })
        #expect(session.client.currentArtwork?.channel == 1)
        #expect(session.client.currentArtwork?.data == image)
        await session.client.disconnect()
    }

    @Test
    func clearingOneChannelKeepsAnotherChannelsCurrentImage() async throws {
        let observer = SequencedArtworkObserver()
        let session = try await twoChannelSession(observer: observer)
        let image = Data([4])
        await sendImage(image, channel: 0, via: session.server)
        try #require(await waitUntil { await observer.finishedCount == 1 })
        #expect(session.client.currentArtwork?.data == image)

        await sendEmptyImage(channel: 1, via: session.server)
        try #require(await waitUntil { await observer.finishedCount == 2 })
        #expect(session.client.currentArtwork?.channel == 0)
        #expect(session.client.currentArtwork?.data == image)

        // Omitting channel 1 stops it, which clears that channel only.
        try await start(session.server, channels: [Self.album])
        try #require(await waitUntil { await observer.finishedCount == 3 })
        #expect(session.client.currentArtwork?.data == image)

        await sendEmptyImage(channel: 0, via: session.server)
        try #require(await waitUntil { await observer.finishedCount == 4 })
        #expect(session.client.currentArtwork == nil)
        await session.client.disconnect()
    }
}

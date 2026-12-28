import Foundation
@testable import SendspinKit
import Testing

private let requestedRate = 30
private let requestedSpectrum = SpectrumConfiguration(nDispBins: 2, scale: .lin, fMin: 20, fMax: 20_000)

private func jsonText(_ value: some Encodable) throws -> String {
    try #require(String(data: JSONEncoder().encode(value), encoding: .utf8))
}

/// A `stream/start` whose role objects are given as JSON text, so a test can send what no model can encode.
private func streamStartJSON(artwork: String? = nil, visualizer: String? = nil, player: String? = nil) -> String {
    let members = [("artwork", artwork), ("visualizer", visualizer), ("player", player)]
        .compactMap { name, object in object.map { "\"\(name)\":\($0)" } }
    return "{\"type\":\"\(StreamStartMessage.typeString)\",\"payload\":{\(members.joined(separator: ","))}}"
}

private func visualizerObject(types: [VisualizerType], rateMax: Int = requestedRate, extraMembers: String = "") -> String {
    let typeList = types.map { "\"\($0.rawValue)\"" }.joined(separator: ",")
    return "{\"types\":[\(typeList)],\"rate_max\":\(rateMax)\(extraMembers)}"
}

/// A `stream/start` artwork or visualizer object the client must refuse by closing the connection.
struct RejectedPresentationStart: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var artwork = Self.validArtwork
    var visualizer = Self.validVisualizer
    let error: StreamStartProtocolError

    static let validArtwork = "{\"channels\":[\(streamedChannel(width: 64, height: 64))]}"
    static let validVisualizer = visualizerObject(types: [.loudness])

    var json: String {
        streamStartJSON(artwork: artwork, visualizer: visualizer)
    }

    var rejectsVisualizer: Bool {
        visualizer != Self.validVisualizer
    }

    private static func streamedChannel(width: Int, height: Int) -> String {
        "{\"source\":\"\(ArtworkSource.album.rawValue)\",\"format\":\"\(ImageFormat.jpeg.rawValue)\",\"width\":\(width),\"height\":\(height)}"
    }

    private static func artworkObject(_ channels: [String]) -> String {
        "{\"channels\":[\(channels.joined(separator: ","))]}"
    }

    private static let unstreamedChannel = "{\"source\":\"\(ArtworkSource.none.rawValue)\"}"
    private static let unstreamedChannelWithZeroWidth = "{\"source\":\"\(ArtworkSource.none.rawValue)\",\"width\":0}"

    static let all: [RejectedPresentationStart] = [
        RejectedPresentationStart(
            testDescription: "artwork width 0",
            artwork: artworkObject([streamedChannel(width: 0, height: 64)]), error: .artworkDimensionNotPositive
        ),
        RejectedPresentationStart(
            testDescription: "artwork height 0",
            artwork: artworkObject([streamedChannel(width: 64, height: 0)]), error: .artworkDimensionNotPositive
        ),
        RejectedPresentationStart(
            testDescription: "negative artwork width",
            artwork: artworkObject([streamedChannel(width: -1, height: 64)]), error: .artworkDimensionNotPositive
        ),
        RejectedPresentationStart(
            testDescription: "negative artwork height on a later channel",
            artwork: artworkObject([streamedChannel(width: 64, height: 64), streamedChannel(width: 64, height: -1)]),
            error: .artworkDimensionNotPositive
        ),
        RejectedPresentationStart(
            testDescription: "width 0 on an unstreamed channel",
            artwork: artworkObject([unstreamedChannelWithZeroWidth]), error: .artworkDimensionNotPositive
        ),
        RejectedPresentationStart(
            testDescription: "one artwork channel more than the role has",
            artwork: artworkObject(Array(repeating: unstreamedChannel, count: WireValidation.maximumArtworkChannels + 1)),
            error: .tooManyArtworkChannels
        ),
        RejectedPresentationStart(
            testDescription: "visualizer rate 0",
            visualizer: visualizerObject(types: [.loudness], rateMax: 0), error: .visualizerRateNotPositive
        ),
        RejectedPresentationStart(
            testDescription: "negative visualizer rate",
            visualizer: visualizerObject(types: [.loudness], rateMax: -1), error: .visualizerRateNotPositive
        ),
        RejectedPresentationStart(
            testDescription: "spectrum type without a spectrum object",
            visualizer: visualizerObject(types: [.loudness, .spectrum]), error: .missingVisualizerSpectrum
        ),
        RejectedPresentationStart(
            testDescription: "beat type without tracks_downbeats",
            visualizer: visualizerObject(types: [.beat]), error: .missingVisualizerDownbeatTracking
        )
    ]
}

/// A visualizer object the current request does not allow, which the client discards without closing.
struct MismatchedVisualizerStart: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let visualizer: String

    static func all() throws -> [MismatchedVisualizerStart] {
        let otherSpectrum = SpectrumConfiguration(
            nDispBins: requestedSpectrum.nDispBins + 1, scale: requestedSpectrum.scale,
            fMin: requestedSpectrum.fMin, fMax: requestedSpectrum.fMax
        )
        return try [
            MismatchedVisualizerStart(
                testDescription: "rate above the requested rate",
                visualizer: visualizerObject(types: [.loudness], rateMax: requestedRate + 1)
            ),
            MismatchedVisualizerStart(
                testDescription: "type that was not requested",
                visualizer: visualizerObject(types: [.peak])
            ),
            MismatchedVisualizerStart(
                testDescription: "spectrum differing from the requested one",
                visualizer: visualizerObject(types: [.spectrum], extraMembers: ",\"spectrum\":\(jsonText(otherSpectrum))")
            )
        ]
    }
}

struct StreamStartPresentationValidationTests {
    private static let presentationRoles: Set<VersionedRole> = [.artworkV1, .visualizerV1]

    private static func playerFormat() throws -> AudioFormatSpec {
        try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 44_100, bitDepth: 16)
    }

    private static func playerObject() throws -> String {
        let format = try playerFormat()
        return try jsonText(StreamStartPlayer(
            codec: format.codec.rawValue, sampleRate: format.sampleRate, channels: format.channels,
            bitDepth: format.bitDepth, codecHeader: nil
        ))
    }

    private static func artworkRequest() throws -> ArtworkStateObject {
        try ArtworkStateObject(channels: [ArtworkStateChannel(source: .album, format: .jpeg, width: 64, height: 64)])
    }

    private static func visualizerRequest() throws -> VisualizerStateObject {
        try VisualizerStateObject(types: [.loudness, .beat, .spectrum], rateMax: requestedRate, spectrum: requestedSpectrum)
    }

    /// A connection whose active roles and activities the test chooses; every role is declared and has a request.
    private static func connection(
        activities: Set<Activity> = [.playback], activeRoles: Set<VersionedRole>, startConnection: Bool = true
    ) async throws -> EstablishedConnectionFixture {
        try await makeEstablishedConnection(
            activities: activities, activeRoles: activeRoles, playerFormats: [playerFormat()],
            roles: presentationRoles.union([.playerV1]), initialArtworkState: artworkRequest(),
            initialVisualizerState: visualizerRequest(), startConnection: startConnection
        )
    }

    @Test(arguments: RejectedPresentationStart.all)
    func rejectedObjectOnTheWireClosesTheConnection(_ rejected: RejectedPresentationStart) async throws {
        let fixture = try await Self.connection(activeRoles: Self.presentationRoles)
        let connection = fixture.connection

        try await fixture.server.sendJSON(rejected.json)

        #expect(await waitUntil { await connection.disconnectReason == .incompatibleServer })
        #expect(await fixture.transport.disconnectCalled)
        await connection.shutdown()
    }

    @Test(arguments: RejectedPresentationStart.all)
    func rejectedObjectThrowsBeforeAnyRoleAppliesTheMessage(_ rejected: RejectedPresentationStart) async throws {
        let fixture = try await Self.connection(activeRoles: Self.presentationRoles.union([.playerV1]), startConnection: false)
        let connection = fixture.connection
        // The valid player object beside the rejected one must not be applied either.
        let json = try streamStartJSON(artwork: rejected.artwork, visualizer: rejected.visualizer, player: Self.playerObject())
        let message = try JSONDecoder().decode(StreamStartMessage.self, from: Data(json.utf8))

        await #expect(throws: rejected.error) {
            try await connection.handleStreamStart(message)
        }

        #expect(await connection.artworkStreamActive == false)
        #expect(await connection.artworkStreamChannels.isEmpty)
        #expect(await connection.visualizerStreamActive == false)
        #expect(await connection.visualizerStreamConfiguration == nil)
        #expect(await connection.playerStreamActive == false)
        #expect(await connection.announcedPlayerStream == nil)
        await connection.shutdown()
    }

    @Test(arguments: RejectedPresentationStart.all)
    func sameObjectForAnInactiveRoleIsIgnored(_ rejected: RejectedPresentationStart) async throws {
        let fixture = try await Self.connection(activeRoles: [.playerV1])
        let connection = fixture.connection
        let json = try streamStartJSON(artwork: rejected.artwork, visualizer: rejected.visualizer, player: Self.playerObject())

        try await fixture.server.sendJSON(json)

        // The player object in the same message is applied, so the message was read to its end.
        let playerFormat = try Self.playerFormat()
        #expect(await waitUntil { await connection.announcedPlayerStream?.format == playerFormat })
        #expect(await connection.disconnectReason == nil)
        #expect(await connection.artworkStreamActive == false)
        #expect(await connection.visualizerStreamActive == false)
        await connection.shutdown()
    }

    @Test(arguments: RejectedPresentationStart.all.filter(\.rejectsVisualizer))
    func visualizerObjectWithoutPlaybackIsIgnored(_ rejected: RejectedPresentationStart) async throws {
        let fixture = try await Self.connection(activities: [], activeRoles: Self.presentationRoles)
        let connection = fixture.connection

        try await fixture.server.sendJSON(rejected.json)

        // Artwork does not depend on playback, so its object in the same message is applied.
        #expect(await waitUntil { await connection.artworkStreamActive })
        #expect(await connection.disconnectReason == nil)
        #expect(await connection.visualizerStreamActive == false)
        await connection.shutdown()
    }

    @Test(arguments: try MismatchedVisualizerStart.all())
    func visualizerOutsideTheCurrentRequestIsDiscardedWithoutClosing(_ mismatched: MismatchedVisualizerStart) async throws {
        let fixture = try await Self.connection(activeRoles: [.playerV1, .visualizerV1])
        let connection = fixture.connection
        let json = try streamStartJSON(visualizer: mismatched.visualizer, player: Self.playerObject())

        try await fixture.server.sendJSON(json)

        let playerFormat = try Self.playerFormat()
        #expect(await waitUntil { await connection.announcedPlayerStream?.format == playerFormat })
        #expect(await connection.disconnectReason == nil)
        #expect(await connection.visualizerStreamActive == false)
        #expect(await connection.visualizerStreamConfiguration == nil)
        await connection.shutdown()
    }

    @Test func lowestPositiveVisualizerRateIsAccepted() async throws {
        let fixture = try await Self.connection(activeRoles: [.visualizerV1])
        let connection = fixture.connection
        let lowestRate = 1

        try await fixture.server.sendJSON(streamStartJSON(visualizer: visualizerObject(types: [.loudness], rateMax: lowestRate)))

        #expect(await waitUntil { await connection.visualizerStreamConfiguration?.rateMax == lowestRate })
        #expect(await connection.disconnectReason == nil)
        await connection.shutdown()
    }

    @Test func conditionalVisualizerFieldsWithoutTheirTypeAreTreatedAsAbsent() async throws {
        let fixture = try await Self.connection(activeRoles: [.visualizerV1])
        let connection = fixture.connection
        let unrequestedSpectrum = SpectrumConfiguration(
            nDispBins: requestedSpectrum.nDispBins + 1, scale: requestedSpectrum.scale,
            fMin: requestedSpectrum.fMin, fMax: requestedSpectrum.fMax
        )
        let strayMembers = try ",\"tracks_downbeats\":true,\"spectrum\":\(jsonText(unrequestedSpectrum))"

        try await fixture.server.sendJSON(streamStartJSON(visualizer: visualizerObject(types: [.loudness], extraMembers: strayMembers)))

        #expect(await waitUntil { await connection.visualizerStreamActive })
        #expect(await connection.visualizerStreamConfiguration == VisualizerStreamConfiguration(types: [.loudness], rateMax: requestedRate))
        #expect(await connection.disconnectReason == nil)
        await connection.shutdown()
    }

    @Test func discardedVisualizerUpdateKeepsFramesBufferedUnderThePreviousConfiguration() async throws {
        let mailbox = VisualizerFrameMailbox(capacityBytes: 1_024, now: { PresentationInstant(rawMicroseconds: 0) })
        let fixture = try await makeEstablishedConnection(
            clock: StubClock(), activeRoles: [.visualizerV1], visualizerDelivery: mailbox, roles: [.visualizerV1],
            initialVisualizerState: Self.visualizerRequest()
        )
        let connection = fixture.connection
        await connection.establishTestClockSync()
        try await connection.publishClientState()
        func loudnessFrame(_ timestamp: Int64) -> Data {
            var data = Data([BinaryMessageType.visualizerLoudness.rawValue])
            var timestamp = timestamp.bigEndian
            withUnsafeBytes(of: &timestamp) { data.append(contentsOf: $0) }
            data.append(contentsOf: [0, 1])
            return data
        }
        let frameBytes = WireValidation.visualizerHeaderBytes + 2
        let subscription = try VisualizerFrameSubscription(acquiring: mailbox)
        let first = MonotonicClock.absoluteMicroseconds() + 10_000_000
        let accepted = VisualizerStreamConfiguration(types: [.loudness], rateMax: requestedRate)
        await fixture.server.injectText(streamStartJSON(visualizer: visualizerObject(types: [.loudness])))
        await fixture.server.injectBinary(loudnessFrame(first))
        try #require(await waitUntil { mailbox.retainedByteCount == frameBytes })

        await fixture.server.injectText(streamStartJSON(visualizer: visualizerObject(types: [.loudness], rateMax: requestedRate + 1)))
        try #require(await waitUntil { await connection.visualizerStreamConfiguration == nil })
        #expect(mailbox.retainedByteCount == frameBytes, "A discarded update must not clear frames received before it")

        // A frame sent under the discarded configuration has no usable configuration and is dropped.
        await fixture.server.injectBinary(loudnessFrame(first + 1_000))
        let slowerRate = requestedRate - 1
        await fixture.server.injectText(streamStartJSON(visualizer: visualizerObject(types: [.loudness], rateMax: slowerRate)))
        try #require(await waitUntil { await connection.visualizerStreamConfiguration?.rateMax == slowerRate })
        #expect(mailbox.retainedByteCount == frameBytes, "The next usable configuration updates the same stream")
        await fixture.server.injectBinary(loudnessFrame(first + 2_000))
        try #require(await waitUntil { mailbox.retainedByteCount == frameBytes * 2 })

        var iterator = subscription.makeAsyncIterator()
        let kept = try #require(await iterator.next())
        let later = try #require(await iterator.next())
        #expect(kept.serverTimestamp == first)
        #expect(kept.configuration == accepted)
        #expect(kept.isValid)
        #expect(later.serverTimestamp == first + 2_000)
        #expect(later.configuration.rateMax == slowerRate)
        await connection.shutdown()
    }

    @MainActor @Test
    func repeatedDiscardThenRoleRemovalEndsTheFacadesVisualizerStreamOnce() async throws {
        let client = try SendspinClient(
            identity: .generate(), name: "Visualizer client", roles: [.visualizerV1],
            visualizerConfig: VisualizerConfiguration(types: [.loudness], rateMax: requestedRate)
        )
        let visualizerEnds = TestBox(0)
        let disconnected = TestBox(false)
        let events = client.events()
        let watcher = Task {
            for await event in events {
                if case let .streamEnded(roles) = event, roles == [StreamRole.visualizer.rawValue] {
                    await visualizerEnds.update { $0 += 1 }
                } else if case .disconnected = event {
                    await disconnected.set(true)
                }
            }
        }
        defer { watcher.cancel() }
        let server = try await connectClient(client, activeRoles: [.visualizerV1])
        let accepted = VisualizerStreamConfiguration(types: [.loudness], rateMax: requestedRate)
        try await server.sendJSON(streamStartJSON(visualizer: visualizerObject(types: [.loudness])))
        try #require(await waitUntil { await MainActor.run { client.currentVisualizerStreamConfiguration == accepted } })

        let outsideRequest = streamStartJSON(visualizer: visualizerObject(types: [.loudness], rateMax: requestedRate + 1))
        try await server.sendJSON(outsideRequest)
        try await server.sendJSON(outsideRequest)
        try await server.sendActivation(activities: [], activeRoles: [])
        try #require(await waitUntil { await MainActor.run { client.currentActivities.isEmpty } })

        await client.disconnect()
        try #require(await waitUntil { await disconnected.value })
        #expect(await visualizerEnds.value == 1)
    }

    @MainActor @Test
    func discardedVisualizerConfigurationEndsTheStreamOnTheFacade() async throws {
        let client = try SendspinClient(
            identity: .generate(), name: "Visualizer client", roles: [.visualizerV1],
            visualizerConfig: VisualizerConfiguration(types: [.loudness], rateMax: requestedRate)
        )
        let server = try await connectClient(client, activeRoles: [.visualizerV1])
        let accepted = VisualizerStreamConfiguration(types: [.loudness], rateMax: requestedRate)
        try await server.sendJSON(streamStartJSON(visualizer: visualizerObject(types: [.loudness])))
        try #require(await waitUntil { await MainActor.run { client.currentVisualizerStreamConfiguration == accepted } })

        try await server.sendJSON(streamStartJSON(visualizer: visualizerObject(types: [.loudness], rateMax: requestedRate + 1)))

        #expect(await waitUntil { await MainActor.run { client.currentVisualizerStreamConfiguration == nil } })
        #expect(client.connectionState == .connected)
        await client.disconnect()
    }
}

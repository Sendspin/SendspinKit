import Foundation
@testable import SendspinKit
import Testing

/// A `codec_header` value that is not Base64.
private let notBase64 = "%%%not-valid-base64%%%"

/// A `stream/start` player object the client must refuse by closing the connection.
struct RejectedPlayerStart: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let codec: String
    var sampleRate = 44_100
    var channels = 2
    var bitDepth = 16
    var codecHeader: String?
    let error: StreamStartProtocolError

    var player: StreamStartPlayer {
        StreamStartPlayer(codec: codec, sampleRate: sampleRate, channels: channels, bitDepth: bitDepth, codecHeader: codecHeader)
    }

    private static let pcm = AudioCodec.pcm.rawValue
    private static let flac = AudioCodec.flac.rawValue
    private static let opus = AudioCodec.opus.rawValue
    private static let monoHeader = FLACHeaderFixture.monoHeader

    static let all: [RejectedPlayerStart] = [
        RejectedPlayerStart(testDescription: "unrecognized codec", codec: "unrecognized", error: .formatNotAdvertised),
        RejectedPlayerStart(testDescription: "unadvertised sample rate", codec: pcm, sampleRate: 48_000, error: .formatNotAdvertised),
        RejectedPlayerStart(testDescription: "unadvertised channel count", codec: pcm, channels: 1, error: .formatNotAdvertised),
        RejectedPlayerStart(testDescription: "unadvertised PCM bit depth", codec: pcm, bitDepth: 24, error: .formatNotAdvertised),
        RejectedPlayerStart(testDescription: "zero channels", codec: pcm, channels: 0, error: .formatNotAdvertised),
        RejectedPlayerStart(testDescription: "unsupported PCM bit depth", codec: pcm, bitDepth: 7, error: .formatNotAdvertised),
        RejectedPlayerStart(testDescription: "unadvertised Opus sample rate", codec: opus, error: .formatNotAdvertised),
        RejectedPlayerStart(
            testDescription: "unadvertised FLAC bit depth", codec: flac, channels: 1, bitDepth: 24,
            codecHeader: monoHeader.base64EncodedString(), error: .formatNotAdvertised
        ),
        RejectedPlayerStart(testDescription: "FLAC without a header", codec: flac, channels: 1, error: .invalidFLACHeader),
        RejectedPlayerStart(
            testDescription: "FLAC header that is not Base64", codec: flac, channels: 1,
            codecHeader: notBase64, error: .invalidFLACHeader
        ),
        RejectedPlayerStart(
            testDescription: "FLAC header one byte short", codec: flac, channels: 1,
            codecHeader: monoHeader.dropLast().base64EncodedString(), error: .invalidFLACHeader
        ),
        RejectedPlayerStart(
            testDescription: "FLAC header describing another channel count", codec: flac,
            codecHeader: monoHeader.base64EncodedString(), error: .invalidFLACHeader
        )
    ]
}

struct StreamStartValidationTests {
    private static func catalog() throws -> [AudioFormatSpec] {
        try [
            AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 44_100, bitDepth: 16),
            AudioFormatSpec(codec: .flac, channels: 1, sampleRate: 44_100, bitDepth: 16),
            AudioFormatSpec(codec: .flac, channels: 2, sampleRate: 44_100, bitDepth: 16),
            AudioFormatSpec(codec: .opus, channels: 2, sampleRate: 48_000, bitDepth: 16)
        ]
    }

    private static let artwork = StreamStartArtwork(channels: [
        StreamArtworkChannelConfig(source: .album, format: .jpeg, width: 32, height: 32)
    ])

    private static func start(_ player: StreamStartPlayer, artwork: StreamStartArtwork? = nil) -> StreamStartMessage {
        StreamStartMessage(payload: StreamStartPayload(player: player, artwork: artwork, visualizer: nil))
    }

    private static func flacStart(header: Data, format: AudioFormatSpec? = nil) throws -> StreamStartMessage {
        let format = try format ?? FLACHeaderFixture.monoFormat()
        return start(StreamStartPlayer(
            codec: format.codec.rawValue, sampleRate: format.sampleRate, channels: format.channels,
            bitDepth: format.bitDepth, codecHeader: header.base64EncodedString()
        ))
    }

    private static func json(_ message: StreamStartMessage) throws -> String {
        try #require(String(data: JSONEncoder().encode(message), encoding: .utf8))
    }

    /// A started connection advertising `catalog()` whose engine hands its decoder calls to the returned output.
    private static func connectionWithObservedOutput() async throws -> (fixture: EstablishedConnectionFixture, output: SpyAudioOutput) {
        let clock = StubClock()
        let output = SpyAudioOutput()
        let engine = AudioEngine(output: output, scheduler: AudioScheduler(clockSync: clock), clock: clock)
        let fixture = try await makeEstablishedConnection(clock: clock, playerFormats: catalog(), engine: engine)
        return (fixture, output)
    }

    @Test func audioOutputReceivesTheFlagSetHeaderOnStartFormatChangeAndRouteRebuild() async throws {
        let (fixture, output) = try await Self.connectionWithObservedOutput()
        let stereo = try stereoFLACFixtureFormat()
        let monoWireHeader = FLACHeaderFixture.monoHeader
        let stereoWireHeader = FLACHeaderFixture.header(announcing: stereo)
        for wireHeader in [monoWireHeader, stereoWireHeader] {
            try #require(wireHeader[FLACHeaderFixture.flagOffset] & FLACStreamHeader.lastMetadataBlockFlag == 0)
        }

        try await fixture.server.sendJSON(Self.json(Self.flacStart(header: monoWireHeader)))
        try #require(await waitUntil { await output.startCodecHeaders.count == 1 })
        try await fixture.server.sendJSON(Self.json(Self.flacStart(header: stereoWireHeader, format: stereo)))
        try #require(await waitUntil { await output.swapCodecHeaders.count == 1 })

        #expect(await output.startCodecHeaders == [FLACHeaderFixture.settingLastBlockFlag(monoWireHeader)])
        #expect(await output.swapCodecHeaders == [FLACHeaderFixture.settingLastBlockFlag(stereoWireHeader)])

        // After the output route is invalidated, the same announcement restarts the output.
        await fixture.connection.armRouteInvalidationForTesting()
        try await fixture.server.sendJSON(Self.json(Self.flacStart(header: stereoWireHeader, format: stereo)))
        try #require(await waitUntil { await output.startCodecHeaders.count == 2 })
        #expect(await output.startCodecHeaders.last == FLACHeaderFixture.settingLastBlockFlag(stereoWireHeader))
        await fixture.connection.shutdown()
    }

    @Test(arguments: [AudioCodec.pcm, .opus], [notBase64, Data("stray".utf8).base64EncodedString()])
    func codecHeaderOnACodecThatDefinesNoneIsIgnored(codec: AudioCodec, strayHeader: String) async throws {
        let (fixture, output) = try await Self.connectionWithObservedOutput()
        let connection = fixture.connection
        let format = try #require(try Self.catalog().first { $0.codec == codec })
        func announcement(codecHeader: String?) -> StreamStartMessage {
            Self.start(StreamStartPlayer(
                codec: format.codec.rawValue, sampleRate: format.sampleRate, channels: format.channels,
                bitDepth: format.bitDepth, codecHeader: codecHeader
            ))
        }

        try await fixture.server.sendJSON(Self.json(announcement(codecHeader: strayHeader)))
        try #require(await waitUntil { await output.startCodecHeaders.count == 1 })
        #expect(await output.startCodecHeaders == [nil])
        let announced = try #require(await connection.announcedPlayerStream)
        #expect(announced.format == format)
        #expect(announced.codecHeader == nil)
        #expect(await connection.clientOperationalState != .error)
        #expect(await connection.disconnectReason == nil)

        // The header takes no part in stream identity: the same format without it is the same stream.
        let generation = await connection.playerStartGeneration
        try await connection.handleStreamStart(announcement(codecHeader: nil))
        #expect(await connection.playerStartGeneration == generation)
        await connection.shutdown()
    }

    @Test(arguments: RejectedPlayerStart.all)
    func rejectedPlayerObjectThrowsBeforeAnyRoleAppliesTheMessage(_ rejected: RejectedPlayerStart) async throws {
        let fixture = try await makeEstablishedConnection(
            activeRoles: [.playerV1, .artworkV1], playerFormats: Self.catalog(), roles: [.playerV1, .artworkV1],
            initialArtworkState: ArtworkStateObject(channels: [ArtworkStateChannel(source: .none)]), startConnection: false
        )
        let connection = fixture.connection
        let generation = await connection.playerStartGeneration

        await #expect(throws: rejected.error) {
            try await connection.handleStreamStart(Self.start(rejected.player, artwork: Self.artwork))
        }

        #expect(await connection.artworkStreamActive == false)
        #expect(await connection.artworkStreamChannels.isEmpty)
        #expect(await connection.playerStreamActive == false)
        #expect(await connection.announcedPlayerStream == nil)
        #expect(await connection.playerStartGeneration == generation)
        #expect(await connection.clientOperationalState != .error)
        await connection.shutdown()
    }

    @Test(arguments: RejectedPlayerStart.all)
    func rejectedPlayerObjectOnTheWireClosesTheConnection(_ rejected: RejectedPlayerStart) async throws {
        let fixture = try await makeEstablishedConnection(playerFormats: Self.catalog())
        let connection = fixture.connection
        let json = try #require(String(data: JSONEncoder().encode(Self.start(rejected.player)), encoding: .utf8))

        try await fixture.server.sendJSON(json)

        #expect(await waitUntil { await connection.disconnectReason == .incompatibleServer })
        #expect(await connection.announcedPlayerStream == nil)
        await connection.shutdown()
    }

    @Test func sessionWithoutACatalogAcceptsNoPlayerFormat() async throws {
        let fixture = try await makeEstablishedConnection(startConnection: false)
        let connection = fixture.connection
        let format = try #require(try Self.catalog().first)
        let player = StreamStartPlayer(
            codec: format.codec.rawValue, sampleRate: format.sampleRate, channels: format.channels,
            bitDepth: format.bitDepth, codecHeader: nil
        )

        await #expect(throws: StreamStartProtocolError.formatNotAdvertised) {
            try await connection.handleStreamStart(Self.start(player))
        }
        #expect(await connection.playerStreamActive == false)
        await connection.shutdown()
    }

    @Test func advertisedPCMFormatIsAccepted() async throws {
        let fixture = try await makeEstablishedConnection(playerFormats: Self.catalog())
        let connection = fixture.connection
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 44_100, bitDepth: 16)
        let player = StreamStartPlayer(
            codec: format.codec.rawValue, sampleRate: format.sampleRate, channels: format.channels,
            bitDepth: format.bitDepth, codecHeader: nil
        )
        let json = try #require(String(data: JSONEncoder().encode(Self.start(player)), encoding: .utf8))

        try await fixture.server.sendJSON(json)

        #expect(await waitUntil { await connection.announcedPlayerStream?.format == format })
        #expect(await connection.playerStreamActive)
        #expect(await connection.disconnectReason == nil)
        await connection.shutdown()
    }

    @Test func opusBitDepthIsIgnoredWhenMatchingTheCatalog() async throws {
        let fixture = try await makeEstablishedConnection(playerFormats: Self.catalog(), startConnection: false)
        let connection = fixture.connection
        let advertised = try #require(try Self.catalog().first { $0.codec == .opus })
        let wireBitDepth = advertised.bitDepth + 1
        let player = StreamStartPlayer(
            codec: advertised.codec.rawValue, sampleRate: advertised.sampleRate, channels: advertised.channels,
            bitDepth: wireBitDepth, codecHeader: nil
        )

        try await connection.handleStreamStart(Self.start(player))

        let announced = try #require(await connection.announcedPlayerStream)
        #expect(announced.format == advertised)
        #expect(announced.format.bitDepth == wireBitDepth)
        #expect(announced.codecHeader == nil)
        #expect(await connection.playerStreamActive)
        await connection.shutdown()
    }

    @Test func flacHeaderIsStoredWithItsLastBlockFlagSetWhateverTheWireValue() async throws {
        let flagClear = FLACHeaderFixture.monoHeader
        let flagSet = FLACHeaderFixture.settingLastBlockFlag(flagClear)
        for header in [flagClear, flagSet] {
            let fixture = try await makeEstablishedConnection(playerFormats: Self.catalog(), startConnection: false)
            let connection = fixture.connection
            try await connection.handleStreamStart(Self.flacStart(header: header))
            let announced = try #require(await connection.announcedPlayerStream)
            #expect(try announced.format == FLACHeaderFixture.monoFormat())
            #expect(announced.codecHeader == flagSet)
            await connection.shutdown()
        }
    }

    @Test func repeatedFLACAnnouncementDifferingOnlyInTheFlagIsNotAFormatChange() async throws {
        let fixture = try await makeEstablishedConnection(playerFormats: Self.catalog(), startConnection: false)
        let connection = fixture.connection
        let format = try FLACHeaderFixture.monoFormat()
        let flagClear = FLACHeaderFixture.monoHeader
        let flagSet = FLACHeaderFixture.settingLastBlockFlag(flagClear)

        try await connection.handleStreamStart(Self.flacStart(header: flagClear))
        let started = await connection.playerStartGeneration
        await connection.applyEngineReport(.started(format, startGeneration: started))

        try await connection.handleStreamStart(Self.flacStart(header: flagSet))
        #expect(await connection.playerStartGeneration == started)
        try await connection.handleStreamStart(Self.flacStart(header: flagClear))
        #expect(await connection.playerStartGeneration == started)

        // A header that differs outside the flag is a new configuration.
        let lastByte = FLACStreamHeader.byteCount - 1
        let otherSignature = FLACHeaderFixture.replacing(flagClear, at: lastByte, with: ~flagClear[lastByte])
        try await connection.handleStreamStart(Self.flacStart(header: otherSignature))
        #expect(await connection.playerStartGeneration == started + 1)
        #expect(await connection.announcedPlayerStream?.codecHeader == FLACHeaderFixture.settingLastBlockFlag(otherSignature))
        await connection.shutdown()
    }
}

import Foundation
@testable import SendspinKit
import Testing

/// The stream marker and STREAMINFO block of the existing mono FLAC fixture. A comment
/// block follows it in that stream, so its last-metadata-block flag is clear.
enum FLACHeaderFixture {
    static let monoStream = FLACChannelSafetyTests.monoFLAC
    static let monoHeader = Data(monoStream.prefix(FLACStreamHeader.byteCount))
    static let flagOffset = FLACStreamHeader.marker.count

    static func monoFormat() throws -> AudioFormatSpec {
        try AudioFormatSpec(codec: .flac, channels: 1, sampleRate: 44_100, bitDepth: 16)
    }

    static func replacing(_ header: Data, at offset: Int, with byte: UInt8) -> Data {
        var bytes = [UInt8](header)
        bytes[offset] = byte
        return Data(bytes)
    }

    static func settingLastBlockFlag(_ header: Data) -> Data {
        replacing(header, at: flagOffset, with: header[header.startIndex + flagOffset] | FLACStreamHeader.lastMetadataBlockFlag)
    }

    /// `monoHeader` with its sample rate, channel count and bit depth fields rewritten to `format`.
    static func header(announcing format: AudioFormatSpec) -> Data {
        var bytes = [UInt8](monoHeader)
        let packed = FLACStreamHeader.packedFormatOffset
        let rate = UInt32(format.sampleRate)
        let channelBits = UInt8(format.channels - 1)
        let depthBits = UInt8(format.bitDepth - 1)
        bytes[packed] = UInt8(rate >> 12)
        bytes[packed + 1] = UInt8(rate >> 4 & 0xFF)
        bytes[packed + 2] = UInt8(rate & 0xF) << 4 | channelBits << 1 | depthBits >> 4
        bytes[packed + 3] = (depthBits & 0xF) << 4 | bytes[packed + 3] & 0xF
        return Data(bytes)
    }

    /// A flag-set header for `format` whose final signature byte, which is never validated, is `signatureByte`.
    static func header(announcing format: AudioFormatSpec, signatureByte: UInt8) -> Data {
        replacing(settingLastBlockFlag(header(announcing: format)), at: FLACStreamHeader.byteCount - 1, with: signatureByte)
    }

    /// The `codec_header` a stream announcing `format` carries: a matching header for FLAC, none otherwise.
    static func codecHeaderField(announcing format: AudioFormatSpec) -> String? {
        format.codec == .flac ? header(announcing: format).base64EncodedString() : nil
    }

    /// The frames of `monoStream`, found by walking its metadata blocks.
    static func monoFrames() -> Data {
        let bytes = [UInt8](monoStream)
        var offset = FLACStreamHeader.marker.count
        var isLastBlock = false
        while !isLastBlock {
            isLastBlock = bytes[offset] & FLACStreamHeader.lastMetadataBlockFlag != 0
            let length = Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += FLACStreamHeader.blockHeaderLength + length
        }
        return Data(bytes[offset...])
    }
}

struct MalformedFLACHeader: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let header: Data

    private static let source = FLACHeaderFixture.monoHeader
    private static let block = FLACStreamHeader.marker.count
    private static let packed = FLACStreamHeader.packedFormatOffset

    static let all: [MalformedFLACHeader] = [
        MalformedFLACHeader(testDescription: "empty", header: Data()),
        MalformedFLACHeader(testDescription: "one byte short", header: Data(source.dropLast())),
        MalformedFLACHeader(testDescription: "one byte long", header: source + Data([0])),
        MalformedFLACHeader(testDescription: "whole stream", header: FLACHeaderFixture.monoStream),
        MalformedFLACHeader(
            testDescription: "wrong marker",
            header: FLACHeaderFixture.replacing(source, at: block - 1, with: ~source[block - 1])
        ),
        MalformedFLACHeader(testDescription: "padding block", header: FLACHeaderFixture.replacing(source, at: block, with: 1)),
        MalformedFLACHeader(
            testDescription: "last padding block",
            header: FLACHeaderFixture.replacing(source, at: block, with: FLACStreamHeader.lastMetadataBlockFlag | 1)
        ),
        MalformedFLACHeader(
            testDescription: "block length one short",
            header: FLACHeaderFixture.replacing(source, at: block + 3, with: UInt8(FLACStreamHeader.streamInfoLength - 1))
        ),
        MalformedFLACHeader(
            testDescription: "block length one long",
            header: FLACHeaderFixture.replacing(source, at: block + 3, with: UInt8(FLACStreamHeader.streamInfoLength + 1))
        ),
        MalformedFLACHeader(testDescription: "block length high byte", header: FLACHeaderFixture.replacing(source, at: block + 1, with: 1)),
        MalformedFLACHeader(testDescription: "block length middle byte", header: FLACHeaderFixture.replacing(source, at: block + 2, with: 1)),
        MalformedFLACHeader(
            testDescription: "sample rate high byte",
            header: FLACHeaderFixture.replacing(source, at: packed, with: source[packed] ^ 0x01)
        ),
        MalformedFLACHeader(
            testDescription: "sample rate middle byte",
            header: FLACHeaderFixture.replacing(source, at: packed + 1, with: source[packed + 1] ^ 0x01)
        ),
        MalformedFLACHeader(
            testDescription: "sample rate low bits",
            header: FLACHeaderFixture.replacing(source, at: packed + 2, with: source[packed + 2] ^ 0x10)
        ),
        MalformedFLACHeader(
            testDescription: "channel count",
            header: FLACHeaderFixture.replacing(source, at: packed + 2, with: source[packed + 2] ^ 0x02)
        ),
        MalformedFLACHeader(
            testDescription: "bit depth high bit",
            header: FLACHeaderFixture.replacing(source, at: packed + 2, with: source[packed + 2] ^ 0x01)
        ),
        MalformedFLACHeader(
            testDescription: "bit depth low bits",
            header: FLACHeaderFixture.replacing(source, at: packed + 3, with: source[packed + 3] ^ 0x10)
        )
    ]
}

struct FLACStreamHeaderTests {
    @Test func eitherFlagValueNormalizesToTheSameHeaderWithTheFlagSet() throws {
        let format = try FLACHeaderFixture.monoFormat()
        let flagClear = FLACHeaderFixture.monoHeader
        let flagSet = FLACHeaderFixture.settingLastBlockFlag(flagClear)
        try #require(flagClear != flagSet)
        try #require(flagClear[FLACHeaderFixture.flagOffset] & FLACStreamHeader.lastMetadataBlockFlag == 0)

        let fromClear = try #require(FLACStreamHeader.normalized(flagClear, matching: format))
        let fromSet = try #require(FLACStreamHeader.normalized(flagSet, matching: format))
        #expect(fromClear == flagSet)
        #expect(fromSet == flagSet)
    }

    @Test func acceptsASliceThatDoesNotStartAtIndexZero() throws {
        let format = try FLACHeaderFixture.monoFormat()
        let slice = (Data([0]) + FLACHeaderFixture.monoHeader).dropFirst()
        try #require(slice.startIndex != 0)
        #expect(FLACStreamHeader.normalized(slice, matching: format) == FLACHeaderFixture.settingLastBlockFlag(FLACHeaderFixture.monoHeader))
    }

    @Test(arguments: MalformedFLACHeader.all)
    func rejectsAHeaderThatIsNotTheDescribedStreamInfo(_ malformed: MalformedFLACHeader) throws {
        #expect(try FLACStreamHeader.normalized(malformed.header, matching: FLACHeaderFixture.monoFormat()) == nil)
    }

    @Test func rejectsAHeaderDescribingAnotherAnnouncedFormat() throws {
        let header = FLACHeaderFixture.monoHeader
        let described = try FLACHeaderFixture.monoFormat()
        let otherRate = try AudioFormatSpec(codec: .flac, channels: described.channels, sampleRate: 48_000, bitDepth: described.bitDepth)
        let otherChannels = try AudioFormatSpec(codec: .flac, channels: 2, sampleRate: described.sampleRate, bitDepth: described.bitDepth)
        let otherDepth = try AudioFormatSpec(codec: .flac, channels: described.channels, sampleRate: described.sampleRate, bitDepth: 24)
        #expect(FLACStreamHeader.normalized(header, matching: described) != nil)
        for format in [otherRate, otherChannels, otherDepth] {
            #expect(FLACStreamHeader.normalized(header, matching: format) == nil)
        }
    }

    @Test func acceptsAHeaderRewrittenForExactlyTheFormatItAnnounces() throws {
        let stereo = try AudioFormatSpec(codec: .flac, channels: 2, sampleRate: 48_000, bitDepth: 24)
        let header = FLACHeaderFixture.header(announcing: stereo)
        #expect(FLACStreamHeader.normalized(header, matching: stereo) == FLACHeaderFixture.settingLastBlockFlag(header))
        #expect(try FLACStreamHeader.normalized(header, matching: FLACHeaderFixture.monoFormat()) == nil)
    }

    @Test func leavesBlockSizesFrameSizesSampleTotalAndSignatureUnvalidated() throws {
        let format = try FLACHeaderFixture.monoFormat()
        let fieldsStart = FLACStreamHeader.marker.count + FLACStreamHeader.blockHeaderLength
        // The sample total and the signature follow the four bytes of packed format fields.
        let unvalidated = Array(fieldsStart ..< FLACStreamHeader.packedFormatOffset)
            + Array(FLACStreamHeader.packedFormatOffset + 4 ..< FLACStreamHeader.byteCount)
        for offset in unvalidated {
            let altered = FLACHeaderFixture.replacing(
                FLACHeaderFixture.monoHeader, at: offset, with: ~FLACHeaderFixture.monoHeader[offset]
            )
            #expect(FLACStreamHeader.normalized(altered, matching: format) == FLACHeaderFixture.settingLastBlockFlag(altered))
        }
    }

    @Test func normalizedHeaderLetsTheDecoderReachTheFirstFrame() throws {
        let format = try FLACHeaderFixture.monoFormat()
        let frames = FLACHeaderFixture.monoFrames()
        let normalized = try #require(FLACStreamHeader.normalized(FLACHeaderFixture.monoHeader, matching: format))

        let decoder = try FLACDecoder(
            sampleRate: format.sampleRate, channels: format.channels, bitDepth: format.bitDepth, header: normalized
        )
        let pcm = try decoder.decode(frames)
        #expect(!pcm.isEmpty)
        #expect(pcm.count % MemoryLayout<Int32>.size == 0)

        // With the flag left clear the decoder takes the first frame for another metadata block.
        let unnormalized = try FLACDecoder(
            sampleRate: format.sampleRate, channels: format.channels, bitDepth: format.bitDepth, header: FLACHeaderFixture.monoHeader
        )
        let withoutNormalization = try? unnormalized.decode(frames)
        #expect(withoutNormalization?.isEmpty ?? true)
    }
}

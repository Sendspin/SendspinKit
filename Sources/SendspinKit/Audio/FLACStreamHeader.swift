import Foundation

/// The `codec_header` of a FLAC `stream/start`: the `fLaC` stream marker followed by
/// one STREAMINFO metadata block.
enum FLACStreamHeader {
    static let marker = Data("fLaC".utf8)
    static let streamInfoBlockType: UInt8 = 0
    static let streamInfoLength = 34
    static let lastMetadataBlockFlag: UInt8 = 0x80
    /// The block type and flag byte plus the 24-bit block length.
    static let blockHeaderLength = 4
    static let byteCount = marker.count + blockHeaderLength + streamInfoLength
    /// STREAMINFO packs a 20-bit sample rate, 3-bit channel count minus one and 5-bit bit
    /// depth minus one after its ten bytes of block-size and frame-size fields.
    static let packedFormatOffset = marker.count + blockHeaderLength + 10

    /// Returns `header` with the last-metadata-block flag set, or `nil` unless it is exactly
    /// the stream marker and a STREAMINFO block describing `format`. The flag is ignored on
    /// input and set on output because this header is the only metadata the decoder reads.
    static func normalized(_ header: Data, matching format: AudioFormatSpec) -> Data? {
        var bytes = [UInt8](header)
        guard bytes.count == byteCount, bytes.starts(with: marker) else { return nil }

        let blockHeader = marker.count
        let blockLength = Int(bytes[blockHeader + 1]) << 16 | Int(bytes[blockHeader + 2]) << 8 | Int(bytes[blockHeader + 3])
        guard bytes[blockHeader] & ~lastMetadataBlockFlag == streamInfoBlockType, blockLength == streamInfoLength else {
            return nil
        }

        let packed = packedFormatOffset
        let sampleRate = Int(bytes[packed]) << 12 | Int(bytes[packed + 1]) << 4 | Int(bytes[packed + 2]) >> 4
        let channels = Int(bytes[packed + 2] >> 1 & 0x07) + 1
        let bitDepth = (Int(bytes[packed + 2] & 0x01) << 4 | Int(bytes[packed + 3]) >> 4) + 1
        guard sampleRate == format.sampleRate, channels == format.channels, bitDepth == format.bitDepth else {
            return nil
        }

        bytes[blockHeader] = lastMetadataBlockFlag | streamInfoBlockType
        return Data(bytes)
    }
}

import Foundation

/// Stored speaker assignments; the server remains responsible for stream channel mapping.
public struct MultichannelGroup: Codable, Sendable, Hashable {
    public let id: String
    public let name: String?
    public let speakers: [MultichannelSpeaker]

    public enum ValidationError: Error, Sendable, Equatable {
        case invalidID
        case nameTooLong
        case invalidSpeakerCount
        case channelTooLong
    }

    public init(id: String, name: String? = nil, speakers: [MultichannelSpeaker]) throws {
        guard Self.isValidID(id) else { throw ValidationError.invalidID }
        guard name.map({ $0.utf8.count <= 64 }) ?? true else { throw ValidationError.nameTooLong }
        guard (1 ... 8).contains(speakers.count) else { throw ValidationError.invalidSpeakerCount }
        self.id = id
        self.name = name
        self.speakers = speakers
    }

    public static func generateID() -> String {
        var random = SystemRandomNumberGenerator()
        return Data((0 ..< 32).map { _ in UInt8.random(in: .min ... .max, using: &random) })
            .base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func isValidID(_ id: String) -> Bool {
        id.utf8.count == 43 && id.utf8.allSatisfy {
            (65 ... 90).contains($0) || (97 ... 122).contains($0)
                || (48 ... 57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private enum CodingKeys: String, CodingKey { case id, name, speakers }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: values.decode(String.self, forKey: .id),
            name: values.decodeOptional(String.self, forKey: .name).map(PlainText.received),
            speakers: values.decode([MultichannelSpeaker].self, forKey: .speakers)
        )
    }
}

public struct MultichannelSpeaker: Codable, Sendable, Hashable {
    /// Open wire value. Unknown and empty channel names are preserved unchanged.
    public let channel: String

    public init(channel: String) throws {
        guard channel.utf8.count <= 32 else { throw MultichannelGroup.ValidationError.channelTooLong }
        self.channel = channel
    }

    private enum CodingKeys: String, CodingKey { case channel }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(channel: values.decode(String.self, forKey: .channel))
    }

    public static let frontLeft = Self(knownChannel: "front_left")
    public static let frontRight = Self(knownChannel: "front_right")
    public static let frontCenter = Self(knownChannel: "front_center")
    public static let lfe = Self(knownChannel: "lfe")
    public static let backLeft = Self(knownChannel: "back_left")
    public static let backRight = Self(knownChannel: "back_right")
    public static let frontLeftOfCenter = Self(knownChannel: "front_left_of_center")
    public static let frontRightOfCenter = Self(knownChannel: "front_right_of_center")
    public static let backCenter = Self(knownChannel: "back_center")
    public static let sideLeft = Self(knownChannel: "side_left")
    public static let sideRight = Self(knownChannel: "side_right")
    public static let topCenter = Self(knownChannel: "top_center")
    public static let topFrontLeft = Self(knownChannel: "top_front_left")
    public static let topFrontCenter = Self(knownChannel: "top_front_center")
    public static let topFrontRight = Self(knownChannel: "top_front_right")
    public static let topRearLeft = Self(knownChannel: "top_rear_left")
    public static let topRearCenter = Self(knownChannel: "top_rear_center")
    public static let topRearRight = Self(knownChannel: "top_rear_right")

    private init(knownChannel: String) {
        channel = knownChannel
    }
}

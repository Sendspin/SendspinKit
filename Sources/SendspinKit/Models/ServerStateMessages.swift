import Foundation

struct ServerColorState: Codable, Sendable, Equatable {
    let timestamp: Int64
    var backgroundDark: SendspinColor?
    var backgroundLight: SendspinColor?
    var primary: SendspinColor?
    var accent: SendspinColor?
    var onDark: SendspinColor?
    var onLight: SendspinColor?

    enum CodingKeys: String, CodingKey {
        case timestamp
        case backgroundDark = "background_dark"
        case backgroundLight = "background_light"
        case primary, accent
        case onDark = "on_dark"
        case onLight = "on_light"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timestamp = try container.decode(Int64.self, forKey: .timestamp)
        backgroundDark = try container.decodeOptional(SendspinColor.self, forKey: .backgroundDark)
        backgroundLight = try container.decodeOptional(SendspinColor.self, forKey: .backgroundLight)
        primary = try container.decodeOptional(SendspinColor.self, forKey: .primary)
        accent = try container.decodeOptional(SendspinColor.self, forKey: .accent)
        onDark = try container.decodeOptional(SendspinColor.self, forKey: .onDark)
        onLight = try container.decodeOptional(SendspinColor.self, forKey: .onLight)
    }

    init(
        timestamp: Int64,
        backgroundDark: SendspinColor? = nil,
        backgroundLight: SendspinColor? = nil,
        primary: SendspinColor? = nil,
        accent: SendspinColor? = nil,
        onDark: SendspinColor? = nil,
        onLight: SendspinColor? = nil
    ) {
        self.timestamp = timestamp
        self.backgroundDark = backgroundDark
        self.backgroundLight = backgroundLight
        self.primary = primary
        self.accent = accent
        self.onDark = onDark
        self.onLight = onLight
    }
}

struct ServerStateMessage: SendspinMessage, Equatable {
    static let typeString = "server/state"
    let type = Self.typeString
    let payload: ServerStatePayload

    private enum CodingKeys: String, CodingKey { case type, payload }
}

struct ServerStatePayload: Codable, Equatable {
    var metadata: ServerMetadataState?
    var controller: ServerControllerState?
    var color: ServerColorState?

    enum CodingKeys: String, CodingKey { case metadata, controller, color }

    init(metadata: ServerMetadataState? = nil, controller: ServerControllerState? = nil, color: ServerColorState? = nil) {
        self.metadata = metadata
        self.controller = controller
        self.color = color
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        metadata = try container.decodeOptional(ServerMetadataState.self, forKey: .metadata)
        controller = try container.decodeOptional(ServerControllerState.self, forKey: .controller)
        color = try container.decodeOptional(ServerColorState.self, forKey: .color)
    }
}

struct ServerControllerState: Codable, Equatable {
    let supportedCommands: [ControllerCommandType]
    let volume: Int
    let muted: Bool
    let `repeat`: RepeatMode
    let shuffle: Bool
    var seekMaxMs: Int?

    enum CodingKeys: String, CodingKey {
        case supportedCommands = "supported_commands"
        case volume, muted, `repeat`, shuffle
        case seekMaxMs = "seek_max_ms"
    }

    init(
        supportedCommands: [ControllerCommandType] = [], volume: Int = 100, muted: Bool = false,
        repeat: RepeatMode = .off, shuffle: Bool = false, seekMaxMs: Int? = nil
    ) {
        self.supportedCommands = supportedCommands
        self.volume = volume
        self.muted = muted
        self.repeat = `repeat`
        self.shuffle = shuffle
        self.seekMaxMs = seekMaxMs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        supportedCommands = try container.decode([String].self, forKey: .supportedCommands)
            .compactMap(ControllerCommandType.init(rawValue:))
        volume = try container.decode(Int.self, forKey: .volume)
        muted = try container.decode(Bool.self, forKey: .muted)
        `repeat` = try container.decode(RepeatMode.self, forKey: .repeat)
        shuffle = try container.decode(Bool.self, forKey: .shuffle)
        seekMaxMs = supportedCommands.contains(.seek)
            ? try container.decode(Int.self, forKey: .seekMaxMs)
            : try container.decodeOptional(Int.self, forKey: .seekMaxMs)
    }
}

struct ServerMetadataState: Codable, Equatable {
    let timestamp: Int64
    var title: String?
    var artist: String?
    var albumArtist: String?
    var album: String?
    var year: Int?
    var track: Int?
    var progress: MetadataProgress?

    enum CodingKeys: String, CodingKey {
        case timestamp, title, artist, album
        case albumArtist = "album_artist"
        case year, track, progress
    }

    init(
        timestamp: Int64, title: String? = nil, artist: String? = nil,
        albumArtist: String? = nil, album: String? = nil,
        year: Int? = nil, track: Int? = nil, progress: MetadataProgress? = nil
    ) {
        self.timestamp = timestamp
        self.title = title
        self.artist = artist
        self.albumArtist = albumArtist
        self.album = album
        self.year = year
        self.track = track
        self.progress = progress
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timestamp = try container.decode(Int64.self, forKey: .timestamp)
        title = try container.decodeOptional(String.self, forKey: .title)
        artist = try container.decodeOptional(String.self, forKey: .artist)
        albumArtist = try container.decodeOptional(String.self, forKey: .albumArtist)
        album = try container.decodeOptional(String.self, forKey: .album)
        year = try container.decodeOptional(Int.self, forKey: .year)
        track = try container.decodeOptional(Int.self, forKey: .track)
        progress = try container.decodeOptional(MetadataProgress.self, forKey: .progress)
    }
}

struct MetadataProgress: Codable, Equatable {
    let trackProgress: Int
    let trackDuration: Int
    let playbackSpeed: Int

    enum CodingKeys: String, CodingKey {
        case trackProgress = "track_progress"
        case trackDuration = "track_duration"
        case playbackSpeed = "playback_speed"
    }
}

extension KeyedDecodingContainer {
    /// Optional wire fields may be omitted, but explicit null is invalid.
    func decodeOptional<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        contains(key) ? try decode(type, forKey: key) : nil
    }
}

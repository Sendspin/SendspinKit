import Foundation

/// Fixed wire bounds are checked only after irrelevant role objects are removed.
enum WireValidation {
    static let nameBytes = 64
    static let maximumLanguages = 8
    static let languageTagBytes = 35
    static let metadataBytes = 255
    static let maximumArtworkChannels = 4
    static let pendingMessageBytes = 200
    static let groupIDBytes = 43
    static let helloBytes = 16_384
    static let helloDepth = 10
    static let audioHeaderBytes = 13
    static let visualizerHeaderBytes = 9

    enum Failure: Error {
        case invalidField
    }

    static func validate(_ data: Data, messageType: String, commands: Set<PlayerCommand> = []) throws {
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = envelope["payload"] as? [String: Any] else { throw Failure.invalidField }
        try rejectNullFields(payload, messageType: messageType)
        switch messageType {
        case ServerHelloMessage.typeString:
            try text(payload, "name", maximum: nameBytes)
            if let value = payload["languages"] {
                guard let languages = value as? [String],
                      (1 ... maximumLanguages).contains(languages.count),
                      languages.allSatisfy({ $0.utf8.count <= languageTagBytes }) else { throw Failure.invalidField }
            }
        case GroupUpdateMessage.typeString:
            try text(payload, "group_name", maximum: nameBytes)
            if let id = payload["group_id"] as? String {
                let bytes = Array(id.utf8)
                guard bytes.count == groupIDBytes, bytes.allSatisfy({
                    (65 ... 90).contains($0) || (97 ... 122).contains($0)
                        || (48 ... 57).contains($0) || $0 == 45 || $0 == 95
                }) else { throw Failure.invalidField }
            }
        case ServerStateMessage.typeString:
            if let metadata = payload["metadata"] as? [String: Any] {
                for key in ["title", "artist", "album_artist", "album"] {
                    try text(metadata, key, maximum: metadataBytes)
                }
                try number(metadata, "track", minimum: 1)
                try number(metadata, "year", minimum: 0)
                if let progress = metadata["progress"] as? [String: Any] {
                    for key in ["track_progress", "track_duration", "playback_speed"] {
                        try number(progress, key, minimum: 0)
                    }
                }
            }
            if let controller = payload["controller"] as? [String: Any] {
                try number(controller, "volume", minimum: 0, maximum: 100)
                try number(controller, "seek_max_ms", minimum: 0)
            }
        case ServerCommandMessage.typeString:
            if let client = payload["client"] as? [String: Any], client["command"] as? String == "set_name" {
                guard let name = client["name"] as? String, name.utf8.count <= nameBytes else { throw Failure.invalidField }
            }
            if let player = payload["player"] as? [String: Any],
               let command = player["command"] as? String,
               let known = PlayerCommand(rawValue: command), commands.contains(known) {
                try number(player, "volume", minimum: 0, maximum: 100)
                try number(player, "output_delay_ms", minimum: 0, maximum: maxOutputDelayMs)
                if known == .setMultichannelGroup, let group = player["multichannel_group"] {
                    do {
                        let data = try JSONSerialization.data(withJSONObject: group, options: [.fragmentsAllowed])
                        _ = try JSONDecoder().decode(MultichannelGroup.self, from: data)
                    } catch { throw Failure.invalidField }
                }
            }
        default:
            break
        }
    }

    private static func rejectNullFields(_ payload: [String: Any], messageType: String) throws {
        let fields: [String] = switch messageType {
        case ServerHelloMessage.typeString: ["name", "languages"]
        case ServerActivateMessage.typeString: ["activities", "active_roles"]
        case ServerStateMessage.typeString: ["metadata", "controller", "color"]
        case StreamStartMessage.typeString: ["player", "artwork", "visualizer"]
        case StreamEndMessage.typeString: ["roles"]
        case StreamClearMessage.typeString: ["roles", "server_transmitted", "from_timestamp"]
        case ServerCommandMessage.typeString: ["player", "client"]
        default: []
        }
        try rejectNull(payload, keys: fields)
        switch messageType {
        case ServerActivateMessage.typeString:
            if (payload["activities"] as? [String])?.contains(Activity.pairing.rawValue) == true {
                try rejectNull(payload, keys: ["pairing"])
                if let pairing = payload["pairing"] as? [String: Any] {
                    try rejectNull(pairing, keys: ["method", "format"])
                }
            }
        case StreamStartMessage.typeString:
            for (role, keys) in [
                "player": ["codec", "sample_rate", "channels", "bit_depth", "codec_header"],
                "artwork": ["channels"],
                "visualizer": ["types", "rate_max", "tracks_downbeats", "spectrum"]
            ] {
                if let object = payload[role] as? [String: Any] {
                    try rejectNull(object, keys: keys)
                }
            }
        case ServerCommandMessage.typeString:
            if let player = payload["player"] as? [String: Any] {
                try rejectNull(player, keys: ["command", "volume", "mute", "output_delay_ms", "multichannel_group"])
            }
            if let client = payload["client"] as? [String: Any] {
                try rejectNull(client, keys: ["command", "name"])
            }
        default: break
        }
    }

    private static func rejectNull(_ object: [String: Any], keys: [String]) throws {
        guard !keys.contains(where: { object[$0] is NSNull }) else { throw Failure.invalidField }
    }

    static func localDisplay(name: String, deviceInfo: DeviceInfo?) throws(ConfigurationError) {
        let strings = [
            name,
            deviceInfo?.productName,
            deviceInfo?.manufacturer,
            deviceInfo?.softwareVersion,
            deviceInfo?.macAddress
        ].compactMap(\.self)
        guard strings.allSatisfy({ $0.utf8.count <= nameBytes }) else {
            throw .invalidClientHello
        }
    }

    static func outbound(_ data: Data) throws {
        let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if envelope?["type"] as? String == ClientHelloMessage.typeString {
            try clientHello(data)
        }
        if SendspinEncoding.messageType(of: data) == ClientPairPendingMessage.typeString,
           let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           let payload = envelope["payload"] as? [String: Any],
           let message = payload["message"] as? String,
           message.utf8.count > pendingMessageBytes {
            throw ConfigurationError.pairingMessageTooLong
        }
    }

    static func clientHello(_ data: Data) throws {
        guard data.count <= helloBytes,
              let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = envelope["payload"] as? [String: Any],
              depth(envelope) <= helloDepth,
              let name = payload["name"] as? String, name.utf8.count <= nameBytes,
              let roles = payload["supported_roles"] as? [String],
              roles.allSatisfy({ VersionedRole(identifier: $0) != nil }) else {
            throw ConfigurationError.invalidClientHello
        }
        if let info = payload["device_info"] as? [String: Any],
           info.values.contains(where: { ($0 as? String)?.utf8.count ?? 0 > nameBytes }) {
            throw ConfigurationError.invalidClientHello
        }
    }

    private static func depth(_ value: Any) -> Int {
        if let object = value as? [String: Any] {
            return 1 + (object.values.map { depth($0) }.max() ?? 0)
        }
        if let array = value as? [Any] {
            return 1 + (array.map { depth($0) }.max() ?? 0)
        }
        return 0
    }

    private static func text(_ object: [String: Any], _ key: String, maximum: Int) throws {
        if let value = object[key] as? String, value.utf8.count > maximum {
            throw Failure.invalidField
        }
    }

    private static func number(_ object: [String: Any], _ key: String, minimum: Int, maximum: Int = .max) throws {
        if let value = object[key] as? NSNumber,
           value.doubleValue < Double(minimum) || value.doubleValue > Double(maximum) {
            throw Failure.invalidField
        }
    }
}

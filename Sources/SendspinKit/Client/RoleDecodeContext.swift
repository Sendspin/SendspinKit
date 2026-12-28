import Foundation

struct RoleDecodeContext {
    let activeRoles: Set<VersionedRole>
    let activities: Set<Activity>
    var supportedCommands: Set<PlayerCommand>?
    var remoteNamingAllowed = false

    func filtering(_ data: Data, messageType: String) throws -> Data {
        let candidates: [(String, VersionedRole)]
        switch messageType {
        case StreamStartMessage.typeString:
            candidates = [("player", .playerV1), ("artwork", .artworkV1), ("visualizer", .visualizerV1)]
        case ServerStateMessage.typeString:
            candidates = [("metadata", .metadataV1), ("controller", .controllerV1), ("color", .colorV1)]
        case ServerCommandMessage.typeString:
            candidates = [("player", .playerV1)]
        default:
            return data
        }
        guard var envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var payload = envelope["payload"] as? [String: Any] else { return data }
        for (key, role) in candidates {
            let needsPlayback = messageType == StreamStartMessage.typeString && (role == .playerV1 || role == .visualizerV1)
            if !activeRoles.contains(role) || (needsPlayback && !activities.contains(.playback)) {
                payload.removeValue(forKey: key)
            }
        }
        if messageType == ServerCommandMessage.typeString,
           let supportedCommands,
           let player = payload["player"] as? [String: Any],
           let rawCommand = player["command"] as? String,
           !supportedCommands.contains(where: { $0.rawValue == rawCommand }) {
            payload.removeValue(forKey: "player")
        }
        if messageType == ServerCommandMessage.typeString {
            if !remoteNamingAllowed || (payload["client"] as? [String: Any])?["command"] as? String != "set_name" {
                payload.removeValue(forKey: "client")
            }
        }
        envelope["payload"] = payload
        return try JSONSerialization.data(withJSONObject: envelope)
    }
}

import Foundation

struct RoleDecodeContext {
    let activeRoles: Set<VersionedRole>
    let activities: Set<Activity>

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
        envelope["payload"] = payload
        return try JSONSerialization.data(withJSONObject: envelope)
    }
}

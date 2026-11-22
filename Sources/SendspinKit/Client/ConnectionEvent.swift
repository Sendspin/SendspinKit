import Foundation

/// Control-plane lifecycle and state events emitted by `SendspinConnection`.
///
/// These are the control-plane events the facade consumes to apply `@Observable` state
/// before re-emitting the render-applied public `ClientEvent`. Binary role payloads
/// bypass this enum and are emitted on the facade's typed data streams.
///
/// The terminal event is `.disconnected(reason:)`, which completes the control stream.
enum ConnectionEvent: Equatable {
    case pairingPresentationRestored(SendspinConnection.ProjectionSnapshot)

    /// Server handshake completed, roles negotiated
    case serverConnected(ServerInfo)

    /// The client-owned capability service observed a new audio output snapshot.
    case audioOutputChanged(AudioOutputSnapshot)

    /// The current session's output-format negotiation status changed.
    case outputFormatStatusChanged(OutputFormatStatus)

    /// Track metadata received and accumulated from server updates
    case metadataReceived(TrackMetadata)

    /// The server cleared the complete metadata role state.
    case metadataCleared

    /// Controller state (volume, mute, supported commands, repeat, shuffle)
    case controllerStateUpdated(ControllerState)

    /// The server cleared the complete controller role state.
    case controllerStateCleared

    /// Color state derived from the current audio
    case colorStateUpdated(ColorState)

    /// The server cleared the entire color role state.
    case colorStateCleared

    /// Group membership and playback state
    case groupUpdated(GroupInfo)

    /// Artwork stream started with channel configs
    case artworkStreamStarted([StreamArtworkChannelConfig])

    /// Visualizer stream started with the server-negotiated configuration.
    case visualizerStreamStarted(VisualizerStreamConfiguration)

    /// Audio stream was accepted by the control plane and its format validated.
    case streamAccepted(AudioFormatSpec)

    /// Audio stream started (format was validated and applied)
    case streamStarted(AudioFormatSpec)

    /// Audio format changed mid-stream
    case streamFormatChanged(AudioFormatSpec)

    /// One or more streams end through `stream/end` or active-role removal; roles are optional.
    case streamEnded(roles: [String]?)

    /// Audio stream cleared (buffers flushed without ending), roles optional
    case streamCleared(roles: [String]?, fromTimestamp: Int64?)

    /// Output delay changed (command from server)
    case outputDelayChanged(milliseconds: Int)

    /// Last server with playback active (multi-server tracking)
    case lastPlayedServerChanged(serverId: String)

    /// Stream-start failure: unsupported codec, invalid format, or AudioQueue failure
    case streamError(StreamingError)

    /// Player volume changed (server command or local `setVolume`)
    case playerVolumeChanged(Int)

    /// Player mute state changed (server command or local `setMute`)
    case playerMutedChanged(Bool)

    /// Pairing persisted a new long-term record.
    case paired(PairingAttemptSnapshot)

    case pairingCodeChanged(PairingAttemptSnapshot)
    case pairingAttemptEnded(PairingAttemptSnapshot)
    case pairingAttemptSuperseded(PairingAttemptID)

    /// Server changed admitted activities or active roles.
    case serverActivated(activities: Set<Activity>, activeRoles: Set<VersionedRole>)

    /// Client operational state (synchronized, error, etc.)
    case operationalState(EngineSyncState)

    /// Clock synchronization established (first `server/time` convergence).
    case clockSyncEstablished

    /// Connection lost or explicit disconnect (terminal event)
    case disconnected(reason: DisconnectReason)
}

/// Connection lifecycle state: idleness, running, shutdown sequence, terminal stopped state.
enum ConnectionLifecycle {
    case idle
    case running
    case shuttingDown
    case stopped
}

# ``SendspinKit``

A Swift client library for the Sendspin Protocol — synchronized multi-room audio playback on Apple platforms.

## Overview

The Sendspin spec requires every player catalog to include FLAC or PCM; Opus is optional.

SendspinKit handles the full Sendspin protocol lifecycle: server discovery via mDNS/Bonjour, WebSocket transport, NTP-style clock synchronization, and timestamp-based audio scheduling with microsecond precision.

The library supports multiple client roles (player, controller, metadata, artwork, visualizer, and color) and audio codecs (PCM, Opus, FLAC) including hi-res formats up to 192kHz/24-bit.

Built with Swift 6 strict concurrency — all public types are ``Sendable``, mutable state is actor-isolated, and events flow through ``AsyncStream``.

A client can reuse ``SendspinClient/disconnect(reason:)`` across sessions. When its owner is finished with the instance, call and await ``SendspinClient/close()`` instead. Closing is permanent and idempotent: it tears down the connection and output-route listener, clears retained state, finishes all public streams, and makes later connection and command APIs throw ``TerminatedError``.

```swift
import SendspinKit

let client = try SendspinClient(
    device: SendspinDevice.ephemeral(), // demos and tests; open durable storage in production
    name: "Living Room Speaker",
    roles: [.playerV1],
    playerConfig: try PlayerConfiguration(
        bufferCapacity: 1_048_576,
        supportedFormats: [
            try AudioFormatSpec(codec: .opus, channels: 2, sampleRate: 48000, bitDepth: 16),
            try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48000, bitDepth: 16)
        ]
    ),
    access: .allowUnpaired
)

let discovery = ServerDiscovery()
try await discovery.startDiscovery()

for await servers in discovery.servers {
    if let server = servers.first {
        try await client.connect(to: server.url)
        break
    }
}
```

## API behavior

- `SendspinClientError.connectionRefused(ServerErrorReason)` exposes unauthenticated setup refusal reasons for diagnostics only.
- Player catalogs require FLAC or PCM, otherwise `ConfigurationError.missingLosslessFormat` is thrown.
- `requireCurrentOutput` requires FLAC or PCM in the output-filtered catalog, otherwise `OutputFormatError.noMatchingLosslessFormat` is thrown.
- `setVisualizerPreference(_:)` publishes dynamic preferences, including empty visualizer `types` to request no data.
- Controller commands require the latest controller state and its `supported_commands`, otherwise `controllerStateUnavailable` or `controllerCommandUnsupported` is thrown.
- Parameterless `PairingPresentation.speaker` and `.displayAndSpeaker` use host-provided speech selected with `PairingCodeEmission.languages`.
- `openPairingWindow()` records an attempt-free operator gesture; device window state is published through independent `pairingEvents` subscriptions.
- `ClientEvent.pairingAttemptSuperseded` clears the previous attempt's projection without reporting a client abort.
- `cancelPairing(attemptID:)` cancels only the active attempt; `cancelPairingWindow(_:)` closes device authorization by window ID.
- Dynamic pairing remains unavailable until internal output barriers are implemented; host acknowledgement alone does not enable it.

## Topics

### Essentials

- <doc:GettingStarted>
- ``SendspinClient``
- ``SendspinDefaults``

### Configuration

- ``SendspinDevice``
- ``KeychainSendspinDeviceStorage``
- ``PairingPresentation``
- ``AccessPolicy``
- ``PlayerConfiguration``
- ``ArtworkConfiguration``
- ``AudioFormatSpec``
- ``AudioCodec``
- ``OutputSampleRatePolicy``
- ``AudioOutputSnapshot``
- ``OutputFormatStatus``
- ``AudioSessionActivationState``
- ``VersionedRole``

### Discovery and Connection

- <doc:Discovery>
- ``ServerDiscovery``
- ``ClientAdvertiser``
- ``DiscoveredServer``
- ``ConnectionState``

### Events and State

- <doc:Events>
- ``ClientEvent``
- ``PlaybackState``
- ``TrackMetadata``
- ``PlaybackProgress``
- ``ControllerState``
- ``ServerInfo``
- ``GroupInfo``
- ``RepeatMode``

### Commands

- ``ControllerCommandType``
- ``DisconnectReason``
- ``GoodbyeReason``

### Audio

- <doc:AudioPipeline>

### Errors

- ``SendspinClientError``
- ``OutputFormatError``
- ``StreamingError``
- ``TerminatedError``

# Changelog

All notable changes to SendspinKit will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased] - Spec alignment

### Breaking
- Player catalogs require FLAC or PCM and report `missingLosslessFormat` otherwise.
- `requireCurrentOutput` reports `noMatchingLosslessFormat` when its output-filtered catalog contains neither FLAC nor PCM.
- `PairingPresentation.speaker` and `.displayAndSpeaker` are parameterless and require host-provided speech.
- Custom transports supply monotonic `receivedAt` metadata on every text/binary frame; untimed construction is unavailable.
- Partial-clear events carry the server-clock cutoff; retained audio, artwork and visualizer values require final-submission validity checks. Visualizer data requires its wire timestamp.
- Pairing windows use attempt-free async opening and `PairingWindowID` cancellation. Dynamic offering requires host acknowledgement of the current output hold after all host-retained presentation and external audio clear.
- Player catalogs accept sample rates at or above 1334 Hz; lower rates cannot satisfy the supported correction contract.

### Added

- Host-owned naming and multichannel-group restoration APIs, default-off remote editing, and ordered versioned settings notifications shared across server sessions. Validated speaker assignments preserve unknown channel strings without changing audio mapping.
- `refreshPairingState()` reloads host-mutated pairing records and republishes live capabilities without adding library-owned durable storage.
- `ServerErrorReason` and `SendspinClientError.connectionRefused(_:)` expose unauthenticated setup refusals for diagnostics.
- `ClientEvent.pairingAttemptSuperseded(_:)` identifies an attempt replaced or abandoned by server activation.
- Independent `pairingEvents` subscriptions expose device window and output-hold transitions across sequential client owners.
- `setVisualizerPreference(_:)` publishes dynamic visualizer preferences.
- Controller command errors distinguish `controllerStateUnavailable` from `controllerCommandUnsupported`.

### Changed
- Queue buffers are sized by duration so pipeline depth no longer depends on bit depth or sample rate.
- `PairingCodeEmission.languages` supplies the server's language priority list for host-provided speech.
- `openPairingWindow()` replaces device authorization and counters with a fresh operator gesture; attempt cancellation and disconnect preserve the window.
- Clock synchronization uses reply-driven sequential bursts, the best strictly positive error measurement and the normative time filter.
- Initial `client/state` waits for the first accepted clock sample for every role; availability remains an independent host policy.
- A `stream/start` whose player format is not one the session advertised, or whose FLAC `codec_header` is not the 42-byte stream marker and STREAMINFO block describing that format, closes the connection with `incompatibleServer`.
- `currentCodecHeader` reports the FLAC header with its last-metadata-block flag set, and is `nil` for PCM and Opus streams.
- Authenticated wire validation enforces envelope, UTF-8, bounds, fragmentation and binary-header rules while ignoring inactive role objects before typed decoding.
- A `stream/start` with more than four artwork channels, an artwork `width` or `height` below 1, a visualizer `rate_max` below 1, or a visualizer object missing `spectrum` or `tracks_downbeats` for its types closes the connection with `incompatibleServer`.
- A `server/state` with a negative metadata `year`, `track_progress`, `track_duration` or `playback_speed`, or a negative controller `seek_max_ms`, closes the connection with `incompatibleServer`.
- Well-formed artwork messages outside an active artwork stream are discarded instead of closing the connection.

### Removed
- Server-supplied digit audio descriptors, packs, clips, binary handling, and `PairingCodeEmission.digitAudioPack` are absent.
- `ConfigurationError.emptyVisualizerTypes` is absent because empty requests are valid.
- `TrackMetadata.artworkURL` is absent because the metadata role carries no artwork URL.
- `StreamingError.unsupportedCodec` is absent because an unrecognized codec closes the connection.
- `StreamingError.invalidFormat` is absent because a `codec_header` on PCM or Opus is ignored and every other invalid player format closes the connection.

### Fixed
- PCM recovery keeps source timestamps with queued samples, trims stale prefixes without deleting future audio, and waits for future samples at their scheduled output time.
- Rounded chunk timestamps retain fractional frame timing and correction cadence across continuous PCM boundaries.
- Output device gain diagnostics use cached background reads so slow HAL queries do not block PCM delivery.
- Startup correction grace preserves source PCM timestamps instead of masking alignment error by relabeling the playback cursor.
- A `stream/clear` without `from_timestamp` starts a new playback timeline, so audio after a seek plays at its own timestamps following a format change.
- A FLAC `codec_header` decodes regardless of its last-metadata-block flag, and a repeated announcement differing only in that flag is not a format change.
- Normal player stream end requests a 5 ms queue-local gain fade before disposing output, without changing device volume.
- Startup reports a start failure and stops prepared output when the device-live wait exceeds 20 seconds; cancellation releases the pending waiter.
- Player streams emit `streamStarted` once on their first successful engine outcome and `streamFormatChanged` on later outcomes.
- Server reactivation updates session state without repeating `serverConnected` with an empty name.
- Activation admission follows the credential activity table and permits simultaneous playback and pairing without quiescing playback.
- Removed versioned roles clear state, scheduled updates, buffers, and temporary output while unchanged roles retain state.
- Artwork stream end and role removal clear current artwork and invalidate pending image deliveries.
- The first metadata or color object after its role becomes active applies immediately, whatever its timestamp.
- A `stream/start` that stops streaming an artwork channel clears that channel, and a change to one channel's configuration no longer discards another channel's scheduled image.
- `currentArtwork` follows the order of the `artwork` stream: it is emptied only by a clear for the channel it shows, a channel configuration change keeps an image already delivered, and a stream end does not empty the next stream's image.
- A visualizer `stream/start` outside the current request emits `streamEnded` for the visualizer role and clears `currentVisualizerStreamConfiguration`; frames buffered before it are kept, and a conditional field sent without its type is treated as absent.
- Re-handshake preserves roles, streams, buffers, artwork transfers, and clock state without repeating either hello.
- New-key application messages wait for `server/activate` during re-handshake.
- Every activation uses the host's shared unpaired-access policy.
- Pairing PSK init includes the pairing index and remains adjacent to finalize under one outbound acquisition.
- CPace round numbers are attempt-local; the authorizing device window counts each dynamic round when it begins.
- Dynamic attempts send one `client/pair-init` and wait for the server's next round after `client/pair-retry`.
- Device pairing windows survive attempt timeout, supersession and disconnect. Five static attempts or twenty dynamic rounds exhaust without closing, counted at `server/pair-auth` receipt and at round start; window cancellation revokes authorization, while expiry preserves committed attempts and keeps counting their rounds against the expired window's limit.
- Every admissible activation arbitrates against both admitted sessions; primary disconnect preserves and promotes a surviving session without stale setup replay.
- Server-initiated WebSocket upgrades reject any Origin header before admission. Discovery validates destinations and paths, preserves scoped IPv6 URLs and withdraws invalidated resolutions; manual TLS URLs remain supported.
- Partial clears retain earlier receipts and stream format while invalidating discarded receipts and trimming replacement overlap at final audio submission.
- Rendered correction uses bounded cadence and disturbance recovery across supported rates; deterministic software evidence does not establish native acoustic quality.
- Superseding pairing activations replace attempt state without disconnecting or persisting an abandoned PSK.
- Only client abort opens the silent-discard interval, which ends at the next activation; other pairing sequence violations close silently.
- Active player configuration updates preserve buffered audio and identical announcements preserve the timeline.
- Opus validation and format matching ignore bit depth while PCM and FLAC retain depth validation.
- An advertised session is no longer disconnected when its admission task is cancelled or times out after adoption.
- Controller commands validate against the latest connection-owned `supported_commands`.
- Disabled artwork channels decode without format or dimensions.
- Visualizer streams accept empty type subsets and validate spectrum only when streamed.
- Unavailable clients discard audio, artwork, and visualizer data while preserving artwork byte accounting.

## [0.3.0] - 2025-10-26

### Added
- Opus audio codec support via native `AVAudioConverter` (`kAudioFormatOpus`)
- FLAC audio codec support using flac-binary-xcframework (v0.2.0)
- Comprehensive codec documentation in docs/CODEC_SUPPORT.md
- ogg-binary-xcframework dependency for FLAC framework support
- Native Opus decoding through AVAudioConverter with Int32 PCM output for the playback pipeline

### Changed
- AudioDecoder now uses codec-specific minimal conversion paths: PCM 16/32-bit passthrough, PCM 24-bit unpacking, and Int32 output for compressed codecs
- AudioDecoderFactory supports opus and flac codec types
- Updated README with codec support section and multi-codec examples
- Player configuration examples now advertise all supported codecs

### Fixed
- Critical FLAC decoder data accumulation bug (memory leak in pending buffer)
- Improved error handling in FLAC decoder with proper error callback
- FLAC decoder now correctly removes consumed bytes from pending buffer

## [0.2.0] - 2025-10-25

### Added
- Initial working implementation of ResonateKit
- Player role with synchronized audio playback
- Controller role for playback control
- Metadata role for track information display
- WebSocket-based communication with Resonate servers
- Clock synchronization using NTP-style algorithm with Kalman filtering
- AudioScheduler with timestamp-based playback scheduling
- PCM audio decoder (16-bit, 24-bit, 32-bit support)
- mDNS/Bonjour server discovery
- Example CLIPlayer application

### Changed
- Migrated from Go reference implementation to Swift
- Implemented Swift 6.0 strict concurrency model

### Fixed
- Critical race condition in WebSocket connection
- Binary message type 1 handling
- Connection continuation handling for server communication

## [0.1.0] - 2025-10-20

### Added
- Initial project structure
- Basic protocol message types
- WebSocket transport layer
- Core client architecture

[0.3.0]: https://github.com/YOUR_ORG/ResonateKit/releases/tag/v0.3.0
[0.2.0]: https://github.com/YOUR_ORG/ResonateKit/releases/tag/v0.2.0
[0.1.0]: https://github.com/YOUR_ORG/ResonateKit/releases/tag/v0.1.0

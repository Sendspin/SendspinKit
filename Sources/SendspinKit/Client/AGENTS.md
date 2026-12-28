# Client — Control/Data-Plane Split

## Purpose
Splits the protocol client into a thin UI-facing facade and an off-MainActor engine so all heavy
audio/control work runs off the MainActor, while `@Observable` state still updates on the MainActor
for SwiftUI.

## Architecture (the central invariant)
**One-way dependency: facade → connection → engine.**
- `SendspinClient` (`@MainActor @Observable final class`) — thin facade. Holds public API, observable
  state, and the public `events` stream. Owns nothing audio-related directly.
- `SendspinConnection` (`actor`) — owns the transport, the ordered message loop, protocol-intent
  gates, clock sync, and the `AudioEngine`. **Holds no `SendspinClient` reference and imports nothing
  `@MainActor`-isolated**. It is the single writer of session state.
- `AudioEngine` (`actor`, in `../Audio/`) — owns decode/schedule/output/sync-telemetry and the
  seamless-format state machine. No `@MainActor` / `MainActor.run` anywhere.

## Contracts
- **Control plane:** the connection emits `ConnectionEvent` on its control `AsyncStream`. The facade's
  `drainConnectionEvents()` consumes it on the MainActor, applies `@Observable` state, then re-emits
  the public `ClientEvent` (single public emission point). Terminal event: `.disconnected(reason:)`.
- **Data plane (binary):** audio/artwork/visualizer bytes bypass the facade and are yielded directly
  to the public continuation off-main via `SessionValidityToken.yieldIfValid(_:to:)`.
- **Facade → engine:** the message loop enqueues `DataPlaneCommand`s onto the engine's ordered
  `DataPlaneSink`; the engine emits `EngineReport`s, drained by the connection's `reportDrain()`
  into `ConnectionEvent`s. (Both enums are `internal`; tests use `@testable import`.)
- **Outbound sends:** the connection is the admitted transport's single writer; state preferences,
  availability, controller commands, group leave, pairing, clock sync, and goodbye use its FIFO slot.
  Pairing PSK `client/pair-init` and `client/pair-finalize` share one acquisition and remain adjacent.
  The facade stores no transport, channel, or CryptoKit reference; `HandshakeDriver` owns candidates
  through raw init, Noise establishment, encrypted hello, pairing setup, and activation admission,
  then transfers the channel to the connection.
- **Expects:** a `SendspinTransport` (pull interface — `nextFrame()`, `sendRawText`,
  `sendBinary`, `disconnect`; single-consumer receive, returns nil on close) and a
  `ClockSyncProtocol`. There is no `send(Codable)` transport contract.

## Key Decisions
- Internal `audioOutputFactory` injection follows the facade's setup-to-connection engine handoff;
  the engine owns the output, and protocol fixtures substitute hardware-free output.
- Binaries are dropped while the last successfully published `client/state` reports
  `available: false`, without disconnecting. Player/visualizer data also requires playback activity;
  losing playback clears buffered output without ending protocol streams. Artwork remains independent.
- Role-bearing JSON filters inactive built-in role objects before typed decoding. Only built-in v1
  handlers execute; arbitrary role identifiers do not provide custom JSON or binary dispatch.
- **Multiple-server ownership:** each live `SendspinClient` owns one `SessionAdmissionCoordinator`
  shared by all sessions created through common setup. Its capacity is two admitted sessions, not
  one connection; nonconflicting sessions survive installation. Initial admission and every admissible
  later activation reserve the complete decision before loser cleanup. Persistent per-connection gates
  transfer projection, drains, and data delivery by identity, including after promotion. Retired IDs
  cannot resume activation effects or nonterminal FIFO sends; teardown and transport close are run-once.
  Last-playback persistence is ordered by accepted coordinator decisions. Pairing protection starts at
  actual init-send reservation, survives an in-flight clear, and reconciles completion by attempt identity.
  A terminal primary retires only itself: an admitted side retains its transport, attempt, gate,
  delivery token and drain when promoted. Explicit client disconnect/close still retires both.
  Pre-install setup uses an epoch claim; installed setup instead revalidates admitted identity and
  its live validity token after every suspension. Projection promotion/demotion preserves that authority.
  Completion uses the current slot, preserves transferred drains and never publishes side state over
  a newer primary. An existing primary drain owns projection updates: resumed setup must not replay
  handshake projection over later activations. Abandoned setup invalidates and shuts down only its owner.
  If a survivor terminates while its promotion snapshot is pending, failed promotion finalizes an
  ownerless facade exactly once
  without clearing a newer owner.
  Competing handshakes use one provisional slot; the first activation has an absolute deadline of
  the smaller of the configured timeout and thirty seconds, lasting until the first admissible
  activation even after method rejection. Device-owned pairing windows outlive disconnect
  and sequential client leases; they are separate from client-owned admission lifetime.
- **Activation admission:** long-term PSKs admit empty or playback activities; pairing PSKs and
  Sentinel also admit pairing and combined playback/pairing, with playback requiring unpaired access.
  Adding pairing does not quiesce playback; omitted roles persist subject to the session's rules.
- **Role removal:** versioned-role differences clear metadata/color/controller state and scheduled
  updates, stop player/artwork/visualizer output, and discard their buffers; unchanged roles retain state.
  Artwork `stream/end` and role removal clear every channel's current image and discard pending ones.
- **First metadata/color object:** the connection's `currentMetadata`/`currentColorState` stay `nil`
  until the first object since the role became active. That object applies whatever its timestamp;
  later future-timestamped ones become the pending update. The facade's copies are not the key,
  because pairing holds and promotion rewrite them.
- **Artwork channels:** `artworkPendingValidity` holds one token per channel and never leaves the
  connection. A `stream/start` that changes a channel's streamed configuration replaces that token,
  discarding only the channel's undelivered image and in-flight transfer; an image already delivered
  stays current. `none` and omitted are the same configuration. A channel that stops being streamed
  is also cleared by an empty `ArtworkData`. Outside an active artwork stream, well-formed artwork
  messages are discarded and malformed ones still close.
- **Artwork delivery order:** each delivery carries `artworkStreamValidity`, replaced only at artwork
  `stream/end` and role removal, and a sequence number assigned under the lock that orders the public
  `artwork` stream. Facade applications run as separate main-actor tasks, so `ArtworkDeliveryOrder`
  (one per connection) makes `currentArtwork` match in-order application. A `stream/end` or role
  removal reaching the control drain late leaves an image only when the current primary session's
  still-open stream delivered it. The session is matched by token identity, not validity: a parked
  session's tokens stay valid, and another session's image is always cleared.
- **Artwork and visualizer `stream/start` objects are validated with the player's.** More artwork
  channels than `WireValidation.maximumArtworkChannels`, a `width`/`height` below 1, or a visualizer
  object missing `spectrum`/`tracks_downbeats` for its `types` throws before any role applies the
  message. A visualizer configuration outside the current request is discarded without closing and
  ends the facade's visualizer stream; a conditional field sent without its type is treated as absent.
  The server's stream stays open across that discard: buffered frames are kept, later frames are
  dropped, and the next usable `stream/start` updates the same stream.
- **Re-handshake:** only keys change; roles, streams, buffers, clock filter, and unchanged artwork
  transfers persist, neither hello repeats, and only `server/activate` is admitted under new keys first.
- **Lifetime = owned objects.** A supervisor task (`runLoop`), run-once teardown, an identity guard,
  and `SessionValidityToken` govern ownership; reconnect builds a new connection, engine, and token.
  `shutdown()` invalidates the retired token so its in-flight binary events are silently dropped.
  `AdvertisingTransportOwnership` is passed through internal acceptance, arbitration, and setup;
  the claim remains authoritative after admission returns, and `AdvertisingCandidateTransport` routes
  pre-adoption cleanup through it; adoption removes the pending candidate and installs its original transport.
- **Lifecycle events are render-applied, async.** The first successful engine outcome per announced player stream emits `.streamStarted`; later outcomes emit `.streamFormatChanged`.
  Binary delivery is not wire-ordered against these events; `playerStreamActive` gates receipt, and tests assert within-class order and counts.
- **A player `stream/start` is validated before any role applies it.** A format outside
  `effectivePlayerFormats`, or a FLAC `codec_header` that `FLACStreamHeader.normalized` rejects,
  throws and closes the connection; a session with no catalog accepts no player format.
- **Stream classification uses wire identity.** `announcedPlayerStream` stores format and codec header
  in `handleStreamStart`; identical active announcements preserve the timeline, changed configurations
  preserve buffered audio, and failed starts retry; render-applied `currentStreamFormat` is not the key.
  A FLAC header is stored with its last-metadata-block flag set, so that flag never changes identity;
  the same stored value is what the engine receives. A `codec_header` on PCM or Opus is ignored unread.
- **Initial `client/state` waits for one accepted clock sample for every role.** `publishClientState`
  leaves `clientStateDirty` set until then, and `applyClockSample` publishes it.
- **Start identity guards sibling tasks.** Engine start/format reports carry the start generation;
  the connection applies only the report matching its pending generation because the message loop
  and report drain are sibling tasks.
- **`EngineReport.operationalState` carries the full target state** (bidirectional in/out of
  `.error`/`.synchronized`) — a one-way edge would break the single-writer claim.
- **Stream-active mirrors are observational.** The facade's
  `playerStreamActive`/`artworkStreamActive` are render-applied observability mirrors that gate
  nothing. State preference publication is valid even when no stream is active; the server applies the
  preference to the next stream and does not start one in response. `stream/clear` clears buffers
  WITHOUT ending the stream (spec): mirrors and format survive it on both sides.
  Partial clears carry raw server-clock `fromTimestamp` through ordered engine commands and both
  clear events. Receipt segments invalidate only preceding chunks/frames starting at or after the
  cut; retained straddlers and later replacement receipts stay valid. Frame configuration is per
  receipt. Backend rendering tracks committed ends and trims replacement prefixes to prevent overlap;
  external renderers must apply the same rule under their own final submission barrier.
- **Pairing configuration has one runtime source of truth.** `PairingConfigurationRuntime` supplies
  the snapshot shared by handshake candidates and active sessions; updates do not rely on
  stale copies held by individual connections.
- **Device pairing authorization:** `PairingWindowRuntime` owns window lifetime and counters across
  sequential device client leases, or within a standalone client. Independent device subscriptions
  publish hold before window; session events never mutate window state. FIFO init commitment checks
  runtime authorization synchronously. The fifth static authentication receipt or twentieth dynamic round start
  exhausts without closing, and that attempt or round may still complete; disconnect frees
  ownership without resetting counters; expiry preserves committed attempts and keeps
  counting their rounds against the closed window (`closedWindow`); success closes its own window.
- **Pairing output transactions:** close registered data/facade gates before publishing a dynamic hold; opening awaits engine/backend suppression, native submission leases and queue stop/reset. Static-only windows expose no hold.
  Device attachment validates lease/configuration identity across suspension; configuration snapshots serialize with barriers. Failed updates throw and retain prior configuration behind closed gates.
  FIFO init checks current generation, internal readiness and host acknowledgement under authorization lock; cancellation revokes delivery and active attempts. See `docs/api-migration-pairing-windows.md`.
- **Connection pairing state:** the connection owns attempt identity, timeout, activation counter and
  client-abort discard state, not window authorization. Attempt cancellation leaves the device window
  open. Re-handshake clears attempt state and resets the activation counter.
- **The encoder has no key strategy.** Every outbound `Codable` model declares explicit `CodingKeys`,
  including keys whose wire spelling differs from Swift naming; never rely on encoder key-strategy
  configuration for protocol output.
- **Presentation validity:** retiring a generation invalidates retained media and queued artwork observers independently of primary/parked mode.
  Control receipts capture generation at enqueue; setup/promotion revalidate it before application.
  Release captures and enqueues authoritative protocol projection in one connection-actor operation; the ordered drain checks owner and release generation, without content replay.

## Invariants
- The connection never references the facade or any `@MainActor` type (one-way dependency).
- Exactly one public emission of each event (facade re-emits control; data plane emits binary).
- Permanent engine shutdown must call `audioScheduler.finish()` (not just `stop()`), else the
  scheduler output task hangs forever on `for await`.

## Key Files
- `SendspinClient.swift` — MainActor facade; connection lifecycle, observable state, events, and state-preference APIs.
- `HandshakeDriver.swift` — candidate Noise establishment, pairing setup, encrypted hello/activate admission, channel handoff.
- `SendspinConnection.swift` — encrypted message loop, state snapshots, gates, supervisor, `reportDrain`, binary emission.
- `SendspinClient+Commands.swift` — player/artwork/visualizer preferences, availability, pairing, group leave, and controller commands.
- `SendspinConnection+Outbound.swift` — FIFO encrypted sends, adjacent PSK pair, and controller validation.
- `SendspinConnection+MessageHandling.swift` — activation cleanup, re-handshake, pairing lifecycle, and stream configuration.
- `SendspinConnection+RequestFormat.swift` — output-route negotiation, preference snapshots, and fallback status.
- `ActivationAdmissibility.swift` / `SendspinPersistenceProvider.swift` — activity admission and shared pairing policy runtime.
- `SendspinConnection.artworkPendingValidity` / `artworkStreamValidity` — per-channel undelivered-image tokens and the stream token deliveries carry.
- `ArtworkDeliveryOrder.swift` — per-connection ordering of facade artwork applications.
- `../../../Tests/SendspinKitTests/Client/PlayerStreamConfigurationTests.swift` — active-stream identity and retry coverage.
- `ConnectionEvent.swift` — control-plane event enum + `ConnectionLifecycle`.
- `SessionValidityToken.swift` — atomic check-and-yield guard for stale binary events.
- `PlayerConfiguration.swift` — adds `requiredLeadTimeMs` / `minBufferMs` (player role, `client/state` player object).
- `../Audio/{AudioEngine,DataPlaneCommand,DataPlaneSink}.swift` — the engine and its channel.

## Gotchas
- Do not add MainActor-observable production surface just to make a test observable — it violates the
  off-main goal. Assert via the engine command/report channels instead.
- A new stream can set `playerStreamActive=true` before a stale prior-stream report drains;
  start/format reports require the matching pending start generation, not the stream-active flag.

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
  the smaller of the configured timeout and thirty seconds. Unsupported-method retries after the
  first activation use the ordinary phase timeout. The future device-wide pairing window is separate
  from this client-owned admission lifetime.
- **Activation admission:** long-term PSKs admit empty or playback activities; pairing PSKs and
  Sentinel also admit pairing and combined playback/pairing, with playback requiring unpaired access.
  Adding pairing does not quiesce playback; omitted roles persist subject to the session's rules.
- **Role removal:** versioned-role differences clear metadata/color/controller state and scheduled
  updates, stop player/artwork/visualizer output, and discard their buffers; unchanged roles retain state.
  Artwork end/removal/configuration changes invalidate pending image delivery and clear current artwork.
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
- **Stream classification uses wire identity.** `announcedPlayerStream` stores format and codec header
  in `handleStreamStart`; identical active announcements preserve the timeline, changed configurations
  preserve buffered audio, and failed starts retry; render-applied `currentStreamFormat` is not the key.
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
  runtime authorization synchronously. Static fifth failure exhausts without closing; disconnect frees
  ownership without resetting counters; expiry preserves committed attempts; success closes its own window.
- **Pairing output transactions:** opening with dynamic offering closes registered data/facade gates and
  awaits engine/backend suppression, including native submission leases and queue stop/reset. Static-only
  windows expose no output hold. Device attachment validates current lease/configuration identity across
  suspension; configuration snapshots serialize with barrier updates. Failed updates throw and keep prior
  usable configuration behind closed presentation gates. Production internal readiness stays false pending
  the full authenticated all-channel matrix; host acknowledgement alone cannot enable dynamic init.
  Dynamic failed-round counters remain window-owned; cancellation revokes delivery and active attempts.
  See `docs/api-migration-pairing-windows.md`.
- **Connection pairing state:** the connection owns attempt identity, timeout, activation counter and
  client-abort discard state, not window authorization. Attempt cancellation leaves the device window
  open. Re-handshake clears attempt state and resets the activation counter.
- **The encoder has no key strategy.** Every outbound `Codable` model declares explicit `CodingKeys`,
  including keys whose wire spelling differs from Swift naming; never rely on encoder key-strategy
  configuration for protocol output.
- **The `currentArtwork` MainActor observer honors session and presentation validity tokens.**
  `ConnectionDataDelivery` can retire a presentation generation independently of primary/parked mode;
  retained audio/artwork/visualizer values and queued artwork observers cannot survive that transition.
  Device-runtime transitions invoke these barriers. Control events carry enqueue-time presentation
  receipts; setup and promotion snapshots revalidate presentation generation. Release restores current
  protocol projection, not queued content. Dynamic pairing remains fail-closed pending full matrix proof.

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
- `SendspinConnection.artworkDeliveryValidity` — `SessionValidityToken` for pending artwork delivery invalidation.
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

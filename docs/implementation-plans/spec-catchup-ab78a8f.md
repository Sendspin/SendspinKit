# Spec alignment: ab78a8f

Target: local spec `ab78a8fbfb7d55c72010c25ccbffebe814371fed`, compared with `daf681a5ead313cde11ade933cbab71b1bc25b46`, then advanced to `50cee8902d4ef832dcf8302bff7bc051d442d52f`. The client follows the current revision directly; obsolete public APIs have no compatibility aliases. Durable settings remain host-owned.

## Implemented contracts

- JSON objects reject repeated decoded keys consistently before Foundation parsing. Recognized fields reject null, wrong types and missing required values; ignored role objects and unknown payload fields remain unvalidated. Plain-text display values remove C0 and C1 control characters without changing protocol identifiers.
- Pairing activations count even when rejected. Attempt messages retain their admitting index across suspension and supersession. Provisional admission retains its absolute deadline until an admissible activation. A returning server replaces its older connection; displaced sessions receive `another_server` goodbye.
- Static attempts count on authentication receipt and dynamic rounds count when they begin, independently of code delivery. A committed attempt retains its originating window's round budget after expiry. The exhausting attempt or round can complete; opening a new window revokes the old authorization.
- Initial client state waits for an accepted clock sample for every role. Player stream formats must match the advertised catalog. FLAC headers require the specified marker and STREAMINFO fields and are normalized before identity comparison and backend delivery. Full player clear resets the playback timeline.
- First metadata and color objects apply immediately after role activation. Artwork pending validity is per channel; delivered artwork follows stream order and current-session ownership despite asynchronous facade application. Stopped channels clear their images. Required artwork and visualizer fields are validated before any stream-start effects.
- Buffered visualizer frames retain their original configuration across an unusable updating announcement. Obsolete metadata artwork URLs are ignored, and `TrackMetadata.artworkURL` is removed.
- From `50cee89`: an active metadata object's `year`, `track_progress`, `track_duration` and `playback_speed`, and an active controller object's `seek_max_ms`, must be at least 0. A visualizer `stream/start` `rate_max` must be at least 1 and is checked before any role applies the message; a rate above the requested one is still discarded without closing. Player and visualizer `buffer_capacity` were already required to be positive at construction. The rest of that revision is permissive or directs servers.

## Verification

The integrated implementation passes 1,458 tests in 163 suites, three consecutive full strict-pool runs, whole-repository SwiftFormat lint and strict SwiftLint. All eight examples built at the `ab78a8f` target; the `50cee89` bounds change no public API, so the examples were not rebuilt for them. Mutation runs exercise wire boundaries and lower bounds, pairing indices and budgets, format/header validation, timeline reset, presentation ordering and session ownership.

A real transport test observes that HTTP 302 upgrade responses with absolute `ws` and `http` Location targets are not followed on the tested OS. Positive request/response controls and an identified target connection check guard the test. Other redirect codes and schemes are not covered; the negative connection observation has a residual asynchronous acceptance limit.

## Evidence limits

- The opt-in real-device latency test fails in isolation on this machine with `queueStartFailed(-66681)`. It remains explicitly hardware-gated; deterministic latency arithmetic coverage runs without hardware. Hardware playback has not been validated by these gates.
- Artwork can remain visible during a connection replacement until the new primary supplies artwork state or ends/removes its artwork role. Tests cover both retired and still-admitted old sessions at that boundary.
- The host application Spindle passed an operator-run smoke test against this revision. Protocol and interleaving tests additionally use local encrypted fixtures and forced suspension; the conformance suite has not been run against this revision.

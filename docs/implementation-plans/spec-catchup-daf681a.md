# Spec catch-up: daf681a

Baseline: SendspinKit `029fc3048c2ce936ec97e58b8e74437cbffedd43`; local spec `daf681a5ead313cde11ade933cbab71b1bc25b46`, delta from `2cfe197`.

## Required scope and acceptance

1. A clock request timeout ends and invalidates its entire burst, including a late matching reply. Only a complete timeout-free burst feeds its best sample. Preserve echo matching, cancellation, re-handshake retirement, and start-to-start spacing. Exercise encrypted replies with virtual time, including recovery in the next burst.
2. Derive `set_output_delay` support from device-wide pairing records and session trust. Republish full state across sessions after record changes and trust promotion; ignore unsupported commands before field validation. Define command-context linearization and an explicit refresh contract for host-driven store changes. Audit production record mutations.
3. Ignore unknown strings in controller `supported_commands` while retaining known commands. Preserve strict shape/type validation and inactive-role filtering. Exercise pure decoding and encrypted state application; verify regressions with decoder mutation.
4. Enforce role identifier length/ASCII restrictions at configuration and wire boundaries, and optional server language list/tag bounds during the initial handshake and established sequencing. Test exact boundaries, UTF-8 byte lengths, and protocol-error behavior without introducing custom-role execution.

## Verification and review

Implement serially in coherent chunks. Each commit requires full format/strict lint, timeout-protected build and two test runs, strict-pool tests, and release build. Public API changes also require all example builds. Mutation checks must demonstrate that behavior tests reject the previous implementation. Review concurrency, state publication, sequencing, and malformed-input handling independently; report incomplete scope explicitly.

## AC04 status: implemented, pending independent review

Role identifiers are bounded to 64 printable ASCII bytes excluding quote and backslash. Raw public constructors remain nonthrowing and do not trap; configuration, encoding, wire decoding and activation reject invalid values. Valid future identifiers remain representable without adding custom dispatch. The strict ASCII constraint is treated as part of the role identifier type, including recognized activation fields.

Optional server languages require a present string array of 1–8 entries, each at most 35 UTF-8 bytes; omission is accepted and explicit null is not an array. No locale parser, supported-language restriction, or extra empty-tag rule is imposed. Initial encrypted handshake tests cover hello admission and unsupported tag delivery; established hello still follows existing sequence rejection. Existing inactive-role JSON filtering is unchanged.

Mutation checks reject omitted role length, language count and language byte guards. Review includes all raw constructors, first-`@` compatibility, encoded hello and activation boundaries. Clock send-completion generation invalidation and the engine-start publication test race are separate follow-ups, not part of AC04.

## Follow-up verification

Discarding a clock burst advances its generation so a suspended send completion cannot count toward the next burst. An encrypted virtual-time held-completion test verifies zero discarded count and no filter feed before eight fresh replies; removing generation invalidation fails the test. The engine-start failure test settles initial publication before its baseline, then waits boundedly for a newer wire snapshot; removing failure publication fails that wait.

The retained AC04 strict-pool log records a concurrent mixed Origin-upgrade admission-count failure but omits the actual count. Twelve targeted strict-pool repetitions pass; full-pool follow-ups also expose an HTTP-400 Origin rejection handed off as a transport, and a peer reset. The fixture retains and explicitly closes admitted transports, reports actual counts, and serializes independent listener instances while preserving concurrent upgrades within each case. Two subsequent full strict-pool runs pass. This mitigates overlapping fixture resources; the underlying Network.framework/admission cause is not established. HTTP 400, no rejected handoff, and client-first delivery assertions remain required.

## Storage and exclusions

The host application owns durable storage, including optional name and multichannel preferences. This work adds no library durable storage and implements no optional name or multichannel capability. Future typed getters, setters, and change events are design-only. Preserve existing helper scripts; do not modify sibling repositories, launch playback servers, or mutate remotes.

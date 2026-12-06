# Spec catch-up: daf681a

Baseline: SendspinKit `029fc3048c2ce936ec97e58b8e74437cbffedd43`; local spec `daf681a5ead313cde11ade933cbab71b1bc25b46`, delta from `2cfe197`.

## Required scope and acceptance

1. A clock request timeout ends and invalidates its entire burst, including a late matching reply. Only a complete timeout-free burst feeds its best sample. Preserve echo matching, cancellation, re-handshake retirement, and start-to-start spacing. Exercise encrypted replies with virtual time, including recovery in the next burst.
2. Derive `set_output_delay` support from device-wide pairing records and session trust. Republish full state across sessions after record changes and trust promotion; ignore unsupported commands before field validation. Define command-context linearization and an explicit refresh contract for host-driven store changes. Audit production record mutations.
3. Ignore unknown strings in controller `supported_commands` while retaining known commands. Preserve strict shape/type validation and inactive-role filtering. Exercise pure decoding and encrypted state application; verify regressions with decoder mutation.
4. Enforce role identifier length/ASCII restrictions at configuration and wire boundaries, and optional server language list/tag bounds during the initial handshake and established sequencing. Test exact boundaries, UTF-8 byte lengths, and protocol-error behavior without introducing custom-role execution.

## Verification and review

Implement serially in coherent chunks. Each commit requires full format/strict lint, timeout-protected build and two test runs, strict-pool tests, and release build. Public API changes also require all example builds. Mutation checks must demonstrate that behavior tests reject the previous implementation. Review concurrency, state publication, sequencing, and malformed-input handling independently; report incomplete scope explicitly.

## Storage and exclusions

The host application owns durable storage, including optional name and multichannel preferences. This work adds no library durable storage and implements no optional name or multichannel capability. Future typed getters, setters, and change events are design-only. Preserve existing helper scripts; do not modify sibling repositories, launch playback servers, or mutate remotes.

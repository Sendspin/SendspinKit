# AC10 Origin upgrade admission: response metadata probe

Status: the earlier API blocker is superseded by an executed response-header
probe and a focused passing implementation. This is not complete AC10 acceptance
or a claim of a demonstrated browser confidentiality vulnerability. The pinned
spec requires rejecting Origin-bearing HTTP upgrades; suppressing transport
handoff is the additional project acceptance goal.

## Executed probe

`scripts/origin-ready-probe.swift` uses one OS-assigned TCP listener with the
system WebSocket protocol. It opens eight concurrent sockets, alternating four
Origin-free and four Origin-bearing requests. The request handler accepts the
former with a constant `X-Sendspin-Upgrade: accepted` response header and rejects
the latter. Each actual incoming `NWConnection` inspects its own WebSocket
metadata only in its existing `.ready` callback. The probe logs only decisions,
metadata availability and HTTP status classifications, not peer payloads or
credentials. No sleep, timer, polling, first-frame or Ping gate is used.

Observed in the timed execution:

- Eight request-handler decisions completed and eight ready callbacks ran.
- Every ready callback had WebSocket metadata and non-nil additional server
  headers. Four contained the acceptance marker and four did not.
- The four Origin-free requests returned HTTP 101; the four Origin-bearing
  requests returned HTTP 400.
- The first two ready callbacks observed two completed handler decisions; the
  remaining six observed all eight. Callback delivery interleaved across peers;
  no arrival-order association or global acceptance flag is used by admission.
- Accepted and rejected connections both become ready. Ready alone is not an
  acceptance predicate, but the connection's own response header distinguishes
  them in this probe.

## Minimal implementation and verification

`ClientAdvertiser.start` returns the constant acceptance header only from its
Origin-free handler result. `handleConnectionState` checks the actual
`NWConnection`'s `NWProtocolWebSocket.Metadata.additionalServerHeaders` at ready.
Absent metadata or marker cancels that pending connection without yielding a
transport. Fake handles retain the deterministic existing readiness behavior;
production and the real listener test seam both use actual `NWConnection`s.
Pending caps and timeout cleanup are unchanged.

A timed focused run passes 16 tests across four suites. This covers real HTTP
400 plus no transport yield for populated, empty and mixed-case Origin headers,
Origin-free acceptance, and pending lifecycle behavior. The acceptance test also
sends a `client/init` text message from the admitted transport before receiving
any application frame from its peer and verifies receipt at the peer. This tests
transport ordering, not full init schema validation or an encrypted Noise session.
The initial version of that assertion failed to compile because it assumed the
wrong frame shape; the corrected enum-pattern assertion compiles and passes.

## Supported API evidence and remaining limits

The installed Xcode SDK's `Network.swiftinterface` exposes
[`Metadata.additionalServerHeaders`](https://developer.apple.com/documentation/network/nwprotocolwebsocket/metadata/additionalserverheaders)
under handshake results. Its C `Network/ws_options.h` explicitly documents that
`nw_ws_metadata_copy_server_response` returns the server's own response when
called on a WebSocket server. The Swift header accessor supplies the equivalent
response-header observation used by this implementation; no C bridge is needed.

The request handler still has no connection identity or response-completion
callback. The implementation does not correlate it with connections: it reads
only the result belonging to each connection. Earlier configuration-mutation and
Ping-send experiments were ineffective and remain removed. The probe establishes
behavior on the installed SDK/runtime, not a cross-version guarantee about every
supported Apple OS. Older supported-OS runtime compatibility remains unverified: missing response metadata
fails closed and may prevent valid inbound connections on such systems. SDK declarations
place the used APIs at macOS 10.15/iOS 13/tvOS 13/watchOS 6 or earlier, below the
package's deployment minimums; no newer unguarded API is introduced.

The production regression now runs eight four-peer concurrent mixed batches within the
pending cap. Both required mutations compile and fail their intended assertions, then are
restored. Final two full suites and two strict-pool passes each run 1301 tests in 139
suites; release, eight examples, full format lint and strict lint pass. No testing helper
remains. These gates complete the bounded Origin component, not all of AC10.

Retain the standalone script as a diagnostic for reproducing response-metadata behavior
on a different OS without building the package. Run it from the repository root with
`set -o pipefail; timeout 30 swift scripts/origin-ready-probe.swift`. Its HTTP and marker
strings deliberately describe an independent wire experiment, not imported Kit policy.
It uses an ephemeral listener, prints no payloads or credentials, and cancels its sockets
before exiting. Its final formatted version was executed successfully.

No HTTP parser or WebSocket stack replacement is proposed. Discovery,
interoperability closure and CHUNK11 remain outside this bounded work.

# Discovery and host responsibilities

`ServerDiscovery` provides changing mDNS snapshots, not an autonomous connection
or reconnection service. Use one discovery instance until stopped; stopping finishes
its stream. A host selecting a discovered service should retain its service identity,
observe additions/updates/removals, and cancel retry work when that service disappears.
Do not retry that discovered destination until it is rediscovered. Rediscovery does
not override an explicit user stop or a decision to yield to another server.

After `client/goodbye` reason `shutdown`, a host should reconnect when appropriate;
`user_request` and `another_server` must not be converted into an automatic retry by
rediscovery. Keep a separate host stop/selection flag and cancel retry tasks on app
shutdown. Use bounded backoff for transient failures. Kit does not add a hidden daemon.

`ErrorRecovery` demonstrates backoff for a manually supplied URL. It retries shutdown
unless its existing quit flag is set; other explicit goodbye reasons stop its loop.
It does not browse mDNS, so it does not demonstrate discovery-removal cancellation.
`DiscoveryExample` takes a one-shot snapshot and never connects or retries. A long-lived
application must implement the snapshot/selection policy above rather than repeatedly
connecting to a stale snapshot returned by the one-shot convenience API.

## Discovery-derived URLs versus manual addresses

Connections derived from mDNS use `ws://`; Sendspin Noise supplies payload protection.
Discovery accepts resolved numeric addresses, skips IPv4/IPv6 loopback and unspecified
addresses (including IPv4-mapped IPv6 forms), and preserves IPv6 interface scope.
Link-local IPv6 without an interface is not usable. Local scoped URLs use the RFC 6874
`%25` zone delimiter, not an unescaped `%`. No unresolved endpoint becomes localhost.
The TXT field remains `path`, and must match RFC 3986 `path-absolute`: `/` or `/` followed
by a nonempty first segment, with pchar/slash and valid percent triplets. Queries,
fragments, raw whitespace, raw Unicode and a leading `//` are not paths of that rule.
Encoded pchar values remain encoded and are not double encoded. Invalid or missing
required paths are skipped, not replaced with a different endpoint.

These restrictions apply to discovery-derived addresses only. Explicit manual URLs
retain existing transport behavior, including `wss://`, paths and queries. Discovery
validation is not a new general network-connect authorization policy.

## Untrusted text and privacy

Peer friendly names (including TXT `name`), device-information strings, pairing pending
sentences, group names, and track title/artist/album-artist/album are plain text. Byte
limits are field-specific and enforced by the protocol receiver; they are not a reason
to strip or rewrite all text. Discovery names are hints; authenticated hello names are
authoritative. Do not interpret peer text as Markdown, HTML, attributed markup or links.
When embedding in HTML/XML or another structured format, escape for that context.
In SwiftUI use `Text(verbatim:)` or a String-valued plain-text initializer; never build
`LocalizedStringKey`, `AttributedString(markdown:)`, `Link` or `openURL` from a peer name
or track field. Artwork URLs remain URL fields with their separate size/handling policy.

Current console examples print strings without markup or link parsing. The visualizer's
peer description is explicitly verbatim; its other dynamic String text is not parsed
as Markdown. A terminal or log viewer may apply its own interpretation, so production
hosts must choose an appropriate plain-text presentation and context escaping. Kit does
not add an unrequested all-text sanitizer. Avoid logging pairing codes, tokens, PSKs,
private keys or other credentials; redact private peer information in diagnostics.

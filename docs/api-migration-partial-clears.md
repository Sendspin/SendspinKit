# Timestamped stream clears

`ClientEvent.streamCleared` now has two associated values:

```swift
case let .streamCleared(roles, fromTimestamp):
    // Update the targeted external queues using the server-clock cutoff.
```

`fromTimestamp` is raw server-clock microseconds, not a local presentation instant. Nil means a full clear. Nil roles means all targeted streams. A partial clear preserves earlier original chunks, including a chunk whose duration crosses the cutoff, and preserves stream activity and the latest negotiated format. Update exhaustive event switches; there is no legacy event case.

`VisualizerFrame` requires `serverTimestamp` in its public initializer. Keep each frame's own `configuration`; a later stream configuration must not reinterpret an earlier queued frame. Queues may retain earlier frames across partial clear and drop frames whose original server timestamp is at or after the cutoff.

Library-delivered `AudioChunk` and `VisualizerFrame` values expose selective `isValid`. A clear invalidates only previously received targeted items at or after the cutoff; replacement receipts at that same timestamp remain valid. A full clear, stream end/removal, or session retirement invalidates applicable preceding receipts. Publicly initialized values start valid. Payload equality does not change when validity changes.

External renderers must process roles and cutoff even when control and data consumers drain at different speeds. Check `isValid` immediately before final submission or presentation, under the host's own queue/render synchronization boundary. A check does not atomically retract bytes already committed to hardware or exclude a concurrent clear after that check. Use a host-controlled flush/submission barrier when changing queues.

Track the end of audio irrevocably committed to the external backend. If removed audio cannot be withdrawn, let it finish and discard replacements through that endpoint, including a replacement chunk's partial sample prefix. Preserve rate-specific fractional sample timing and output-delay/clock conversion. Also avoid replaying the overlap of a retained straddling original chunk. Kit cannot remove bytes already submitted to another renderer. Check presentation permission separately from media validity when using pairing-related output suppression.

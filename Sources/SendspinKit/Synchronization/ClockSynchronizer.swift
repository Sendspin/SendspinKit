import Foundation

/// Synchronizes local clock with server clock using a 2D Kalman filter.
///
/// Wraps `SendspinTimeFilter` with:
/// - NTP four-timestamp processing (client_tx, server_rx, server_tx, client_rx)
/// - Strictly positive integer error and increasing receive-time admission
/// - Absolute time conversion (process-relative → Unix epoch for Date construction)
actor ClockSynchronizer: ClockSyncProtocol {
    /// Point-in-time snapshot of clock sync diagnostics, returned by ``diagnosticSnapshot()``.
    ///
    /// `rtt` is the most recent accepted RTT. `rawRtt` is the most recent RTT including
    /// samples rejected by the filter admission check — useful for spotting connectivity spikes in
    /// telemetry where the gate would otherwise hide them. `rawRttWasRejected` is
    /// `true` when the most recent sample failed the filter admission check, so consumers don't
    /// have to infer rejection from `rawRtt != rtt` (which misses coincidental
    /// equality and is wrong while the latched values are both 0 at startup).
    ///
    /// `estimatedError` is non-optional here because this snapshot is only
    /// produced after `filter.isInitialized` is true — see ``diagnosticSnapshot()``.
    struct DiagnosticSnapshot {
        let offset: Int64
        let rtt: Int64
        let rawRtt: Int64
        let rawRttWasRejected: Bool
        let drift: Double
        let estimatedError: Double
        let sampleCount: Int64
    }

    // MARK: - State

    private var filter = SendspinTimeFilter()

    /// Most recent accepted round-trip time in microseconds.
    /// Only updated when a sample passes the filter admission check.
    private(set) var latestAcceptedRtt: Int64 = 0

    /// Most recent raw round-trip time in microseconds, including rejected samples.
    /// Useful for diagnosing connectivity spikes in telemetry — shows RTT for
    /// *every* server/time response, not just those accepted by the filter.
    private(set) var latestRawRtt: Int64 = 0

    /// Total number of samples accepted by the filter (unbounded). Unlike
    /// `SendspinTimeFilter.count`, which saturates at `minSamplesForForgetting`
    /// (default 100) as an internal warmup counter, this keeps counting so
    /// telemetry can show "we've processed N accepted samples since connect."
    private(set) var totalSamplesAccepted: Int64 = 0

    /// `true` when the most recent `processServerTime` call rejected its sample
    /// via the filter admission check. Lets consumers distinguish a coincidentally-equal
    /// `rawRtt == latestAcceptedRtt` from an actually-accepted sample.
    private(set) var lastSampleWasRejected: Bool = false

    /// Absolute anchor: converts process-relative client timestamps to Unix epoch.
    /// Uses `MonotonicClock.epochAnchorMicroseconds` which captures both clocks
    /// as close together as possible at process start — immune to NTP slew.
    private let clientProcessStartAbsolute: Int64

    init() {
        clientProcessStartAbsolute = MonotonicClock.epochAnchorMicroseconds
    }

    // MARK: - Public interface

    /// Current clock offset in microseconds (server - client).
    /// Used for both time conversion and telemetry reporting.
    /// `Int64(exactly:)` because `Int64(Double)` traps on NaN/±Inf, and this is read from
    /// the telemetry path. Matches the guarding in the sibling conversion methods.
    var currentOffset: Int64 {
        Int64(exactly: filter.offset.rounded()) ?? 0
    }

    /// Whether the filter is synchronized enough to convert times (count >= 2).
    var hasSynced: Bool {
        filter.isSynchronized
    }

    /// Process a server/time response to update the clock model.
    ///
    /// The four timestamps follow the NTP model:
    /// - t1: client_transmitted (client clock, μs)
    /// - t2: server_received (server clock, μs)
    /// - t3: server_transmitted (server clock, μs)
    /// - t4: client_received (client clock, μs)
    func processServerTime(
        clientTransmitted: Int64,
        serverReceived: Int64,
        serverTransmitted: Int64,
        clientReceived: Int64
    ) {
        let sample = ClockSyncMeasurement(
            clientTransmitted: clientTransmitted,
            serverReceived: serverReceived,
            serverTransmitted: serverTransmitted,
            clientReceived: clientReceived
        )
        latestRawRtt = sample.roundTripTime
        guard sample.timeAdded > filter.lastUpdate, sample.maxError > 0 else {
            lastSampleWasRejected = true
            return
        }

        filter.update(timeAdded: sample.timeAdded, measurement: sample.offset, maxError: sample.maxError)
        lastSampleWasRejected = false
        latestAcceptedRtt = sample.roundTripTime
        totalSamplesAccepted &+= 1
    }

    /// Convert a server timestamp to local absolute time (Unix epoch μs).
    ///
    /// Server timestamps are in the server's monotonic domain (μs since server clock epoch).
    /// Returns absolute Unix epoch microseconds suitable for `Date(timeIntervalSince1970:)`.
    ///
    /// - Important: Before the first successful sync (`hasSynced == false`), this returns
    ///   a best-effort value assuming zero offset. Callers **must** gate on `hasSynced`
    ///   before using the result for playback scheduling. `SendspinClient` enforces this
    ///   by dropping audio chunks until `hasSynced` is true.
    func serverTimeToLocal(_ serverTime: Int64) -> Int64 {
        guard filter.isSynchronized else {
            // No sync data yet — assume zero offset. This produces a value in the
            // correct absolute-time domain but with an unknown error equal to the
            // true server-client offset. Only useful as a placeholder until the
            // first sync completes.
            return clientProcessStartAbsolute.addingReportingOverflow(serverTime).partialValue
        }

        // Add the absolute anchor to get Unix epoch time. Saturating: the anchor is ~1.7e18,
        // and `BinaryMessage` admits any non-negative timestamp, so this can overflow.
        let clientRelative = filter.computeClientTime(serverTime)
        return clientProcessStartAbsolute.addingReportingOverflow(clientRelative).partialValue
    }

    /// Convert a local absolute time (Unix epoch μs) to a server timestamp.
    ///
    /// - Important: Before the first successful sync, assumes zero offset.
    ///   See ``serverTimeToLocal(_:)`` for details.
    func localTimeToServer(_ localTime: Int64) -> Int64 {
        guard filter.isSynchronized else {
            return localTime.subtractingReportingOverflow(clientProcessStartAbsolute).partialValue
        }

        let clientRelative = localTime.subtractingReportingOverflow(clientProcessStartAbsolute).partialValue
        return filter.computeServerTime(clientRelative)
    }

    /// Atomic snapshot of all diagnostic values for public telemetry.
    ///
    /// Returns offset, RTT, and filter stats in a single actor hop so callers
    /// get a consistent point-in-time view without multiple await boundaries.
    /// Returns `nil` before the first sample is accepted by the filter —
    /// callers use this as the "no data yet" signal.
    func diagnosticSnapshot() -> DiagnosticSnapshot? {
        guard filter.isInitialized, let estimatedError = filter.estimatedError else { return nil }
        return DiagnosticSnapshot(
            offset: currentOffset,
            rtt: latestAcceptedRtt,
            rawRtt: latestRawRtt,
            rawRttWasRejected: lastSampleWasRejected,
            drift: filter.drift,
            estimatedError: estimatedError,
            sampleCount: totalSamplesAccepted
        )
    }

    /// Create an immutable snapshot of the current filter state for audio-thread use.
    /// Returns `nil` before the first successful sync.
    func snapshot() -> TimeFilterSnapshot? {
        guard filter.isSynchronized else { return nil }
        return TimeFilterSnapshot(
            offset: filter.offset,
            drift: filter.drift,
            lastUpdate: filter.lastUpdate,
            useDrift: filter.useDrift,
            clientProcessStartAbsolute: clientProcessStartAbsolute
        )
    }
}

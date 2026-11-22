/// One four-timestamp exchange, before burst selection or filter admission.
struct ClockSyncMeasurement {
    let timeAdded: Int64
    let offset: Double
    let maxError: Double
    let roundTripTime: Int64

    init(clientTransmitted: Int64, serverReceived: Int64, serverTransmitted: Int64, clientReceived: Int64) {
        var offsetSum = TimestampSum()
        offsetSum.add(serverReceived)
        offsetSum.subtract(clientTransmitted)
        offsetSum.add(serverTransmitted)
        offsetSum.subtract(clientReceived)
        var roundTrip = TimestampSum()
        roundTrip.add(clientReceived)
        roundTrip.subtract(clientTransmitted)
        roundTrip.subtract(serverTransmitted)
        roundTrip.add(serverReceived)
        timeAdded = clientReceived
        offset = offsetSum.halfTruncated
        maxError = roundTrip.halfTruncated
        roundTripTime = roundTrip.clamped
    }
}

/// Signed two-word accumulator for sums of four Int64 timestamps.
/// This avoids requiring Int128, which is unavailable on the minimum supported OS.
private struct TimestampSum {
    private var high: Int64 = 0
    private var low: UInt64 = 0

    mutating func add(_ value: Int64) {
        let result = low.addingReportingOverflow(UInt64(bitPattern: value))
        low = result.partialValue
        high += (value < 0 ? -1 : 0) + (result.overflow ? 1 : 0)
    }

    mutating func subtract(_ value: Int64) {
        let result = low.subtractingReportingOverflow(UInt64(bitPattern: value))
        low = result.partialValue
        high -= (value < 0 ? -1 : 0) + (result.overflow ? 1 : 0)
    }

    var halfTruncated: Double {
        // Divide the magnitude before floating-point conversion; restoring its sign
        // implements truncation toward zero rather than negative arithmetic shift.
        var magnitudeLow = low
        var magnitudeHigh = UInt64(bitPattern: high)
        if high < 0 {
            let negated = (~magnitudeLow).addingReportingOverflow(1)
            magnitudeLow = negated.partialValue
            magnitudeHigh = ~magnitudeHigh &+ (negated.overflow ? 1 : 0)
        }
        let halfLow = (magnitudeLow >> 1) | (magnitudeHigh << 63)
        let halfHigh = magnitudeHigh >> 1
        let magnitude = Double(halfHigh) * 18_446_744_073_709_551_616 + Double(halfLow)
        return high < 0 ? -magnitude : magnitude
    }

    var clamped: Int64 {
        if high == 0, low <= UInt64(Int64.max) {
            return Int64(low)
        }
        if high == -1, low >= UInt64(bitPattern: Int64.min) {
            return Int64(bitPattern: low)
        }
        return high < 0 ? .min : .max
    }
}

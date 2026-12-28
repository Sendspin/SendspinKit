@testable import SendspinKit
import Testing

struct NormativeClockMathTests {
    @Test
    func fourTimestampIntegerVectorMatrix() {
        for (received, expectedOffset) in [(Int64(104), 1.0), (101, -1.0)] {
            let sample = ClockSyncMeasurement(
                clientTransmitted: 100, serverReceived: received,
                serverTransmitted: received, clientReceived: 105
            )
            #expect(sample.offset == expectedOffset)
            #expect(sample.maxError == 2)
            #expect(sample.timeAdded == 105)
        }
        let wide = ClockSyncMeasurement(
            clientTransmitted: .min, serverReceived: 0,
            serverTransmitted: 0, clientReceived: .max
        )
        #expect(wide.offset == 0)
        #expect(wide.maxError == Double(Int64.max))
        #expect(wide.roundTripTime == .max)
    }

    @Test
    func filterNormativeVectorMatrix() {
        var filter = SendspinTimeFilter(driftProcessStdDev: 0)
        for (time, error) in [(Int64(0), 2.0), (-1, 2), (1, 0), (1, -2)] {
            filter.update(timeAdded: time, measurement: 99, maxError: error)
            #expect(filter.count == 0)
            #expect(filter.lastUpdate == 0)
        }
        filter.update(timeAdded: 10, measurement: 4, maxError: 2)
        #expect(filter.count == 1)
        #expect(filter.offset == 4)
        #expect(filter.offsetCovariance == 1)
        #expect(filter.drift == 0)
        filter.update(timeAdded: 20, measurement: 6, maxError: 2)
        #expect(filter.count == 2)
        #expect(filter.offset == 6)
        #expect(filter.drift == 0.2)
        #expect(filter.driftCovariance == 0.02)
        #expect(!filter.useDrift)
        // Prediction: offset 8, Poo 3, Pod 0.2, Pdd 0.02; R 1, residual 2.
        filter.update(timeAdded: 30, measurement: 10, maxError: 2)
        #expect(filter.count == 3)
        #expect(abs(filter.offset - 9.5) < 1e-12)
        #expect(abs(filter.drift - 0.3) < 1e-12)
        #expect(abs(filter.offsetCovariance - 0.75) < 1e-12)
        #expect(abs(filter.offsetDriftCovariance - 0.05) < 1e-12)
        #expect(abs(filter.driftCovariance - 0.01) < 1e-12)
        #expect(filter.useDrift)
        for time: Int64 in [30, 29] {
            filter.update(timeAdded: time, measurement: -100, maxError: 2)
            #expect(filter.lastUpdate == 30)
            #expect(filter.offset == 9.5)
            #expect(filter.count == 3)
        }
    }

    @Test
    func largeTimestampRetainsSingleMicrosecondInterval() {
        var filter = SendspinTimeFilter()
        filter.update(timeAdded: Int64.max - 1, measurement: 4, maxError: 2)
        filter.update(timeAdded: Int64.max, measurement: 6, maxError: 2)
        #expect(filter.drift == 2)
        #expect(filter.driftCovariance == 2)
    }

    @Test
    func adaptiveCutoffAndSignificanceAreStrict() {
        for residual in [6.0, -6.0, 6.5, -6.5] {
            var filter = SendspinTimeFilter(driftProcessStdDev: 0, minSamples: 2)
            filter.update(timeAdded: 10, measurement: 0, maxError: 2)
            filter.update(timeAdded: 20, measurement: 0, maxError: 2)
            filter.update(timeAdded: 30, measurement: residual, maxError: 2)
            // Before forgetting Poo is 3. At the strict cutoff it stays 3;
            // outside it the factor squared gives 12, hence gains 3/4 or 12/13.
            let gain = abs(residual) == 6 ? 0.75 : 12.0 / 13.0
            #expect(abs(filter.offset - gain * residual) < 1e-12)
            #expect(filter.count == 2)
        }
        var filter = SendspinTimeFilter(driftProcessStdDev: 0, driftSignificanceThreshold: 0)
        for time: Int64 in [10, 20, 30] {
            filter.update(timeAdded: time, measurement: 0, maxError: 2)
        }
        #expect(!filter.useDrift)
    }

    @Test
    func nonzeroSignificanceEqualityAndSignificantConversions() {
        for finalMeasurement in [4.0, 4.5] {
            var filter = SendspinTimeFilter(driftProcessStdDev: 0)
            filter.update(timeAdded: 1, measurement: 0, maxError: 2)
            filter.update(timeAdded: 2, measurement: 2, maxError: 2)
            filter.update(timeAdded: 3, measurement: finalMeasurement, maxError: 2)
            #expect(filter.driftCovariance == 1)
            if finalMeasurement == 4 {
                #expect(filter.drift == 2)
                #expect(!filter.useDrift)
                #expect(filter.computeServerTime(7) == 11)
            } else {
                #expect(filter.drift == 2.25)
                #expect(filter.offset == 4.375)
                #expect(filter.useDrift)
                #expect(filter.computeServerTime(7) == 20)
                #expect(filter.computeClientTime(20) == 7)
            }
        }
    }

    @Test
    func count99And100RespectForgettingWarmup() {
        var filter = SendspinTimeFilter(driftProcessStdDev: 0)
        for time in 1 ... 99 {
            filter.update(timeAdded: Int64(time * 10), measurement: 0, maxError: 2)
        }
        #expect(filter.count == 99)
        let predictedVariance = filter.offsetCovariance
            + 20 * filter.offsetDriftCovariance + 100 * filter.driftCovariance
        filter.update(timeAdded: 1_000, measurement: 10, maxError: 2)
        #expect(filter.count == 100)
        #expect(abs(filter.offset - 10 * predictedVariance / (predictedVariance + 1)) < 1e-12)
        filter.update(timeAdded: 1_010, measurement: 0, maxError: 2)
        #expect(filter.count == 100)
    }

    @Test
    func filterRoundsHalfAwayFromZeroAndInverts() {
        for offset in [-0.5, 0.5] {
            var filter = SendspinTimeFilter()
            filter.update(timeAdded: 1, measurement: offset, maxError: 2)
            #expect(filter.computeServerTime(10) == (offset < 0 ? 9 : 11))
            #expect(filter.computeClientTime(0) == (offset < 0 ? 1 : -1))
        }
        var filter = SendspinTimeFilter()
        filter.update(timeAdded: 1, measurement: 7, maxError: 2)
        for time: Int64 in [-100, 0, 100] {
            #expect(filter.computeClientTime(filter.computeServerTime(time)) == time)
        }
    }

    @Test
    func synchronizerAcceptsLargeRTTAndRejectsTruncatedZeroError() async throws {
        let clock = ClockSynchronizer()
        await clock.processServerTime(
            clientTransmitted: 1, serverReceived: 100_004,
            serverTransmitted: 100_004, clientReceived: 200_002
        )
        let accepted = try #require(await clock.diagnosticSnapshot())
        #expect(accepted.offset == 2)
        #expect(accepted.estimatedError == 50_000)
        #expect(accepted.sampleCount == 1)
        await clock.processServerTime(
            clientTransmitted: 300_000, serverReceived: 300_001,
            serverTransmitted: 300_001, clientReceived: 300_001
        )
        #expect(await clock.lastSampleWasRejected)
        #expect(await clock.totalSamplesAccepted == 1)
        await clock.processServerTime(
            clientTransmitted: 1, serverReceived: 100_004,
            serverTransmitted: 100_004, clientReceived: 200_002
        )
        #expect(await clock.lastSampleWasRejected)
        #expect(await clock.totalSamplesAccepted == 1)
    }
}

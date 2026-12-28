@testable import SendspinKit
import Testing

struct SyncCorrectionTests {
    // Reference the planner's default constants so tests break if they change.
    private static let deadbandUs = CorrectionPlanner.defaultDeadbandUs
    private static let engageUs = CorrectionPlanner.defaultEngageUs
    private static let reanchorUs = CorrectionPlanner
        .accuracyFloorUs + Int64(CorrectionPlanner.recoverySeconds * CorrectionPlanner.defaultMaxSpeedCorrection * 1_000_000)
    private static let maxSpeedCorrection = CorrectionPlanner.defaultMaxSpeedCorrection

    @Test
    func decodedTimelineEngagesWhenWireCadenceUsesPreviousRate() {
        var timeline = AudioChunkPlaybackTimeline()
        let first = timeline.playTime(
            wireTimestampUs: 1_000_000,
            wirePlayTimeUs: 10_000_000,
            decodedDurationUs: 96_000
        )
        let second = timeline.playTime(
            wireTimestampUs: 1_104_490,
            wirePlayTimeUs: 10_104_490,
            decodedDurationUs: 96_000
        )
        let third = timeline.playTime(
            wireTimestampUs: 1_200_490,
            wirePlayTimeUs: 10_200_490,
            decodedDurationUs: 96_000
        )

        #expect(first.playTimeUs == 10_000_000)
        #expect(second.didEngageDecodedTimeline)
        #expect(second.playTimeUs == 10_096_000)
        #expect(third.playTimeUs == 10_192_000)
        #expect(timeline.usesDecodedTimeline)
    }

    @Test
    func decodedTimelineKeepsWireCadenceWhenDurationsMatch() {
        var timeline = AudioChunkPlaybackTimeline()
        _ = timeline.playTime(wireTimestampUs: 1_000_000, wirePlayTimeUs: 10_000_000, decodedDurationUs: 96_000)
        let second = timeline.playTime(
            wireTimestampUs: 1_096_000,
            wirePlayTimeUs: 10_096_000,
            decodedDurationUs: 96_000
        )

        #expect(second.playTimeUs == 10_096_000)
        #expect(!second.didEngageDecodedTimeline)
        #expect(!timeline.usesDecodedTimeline)
    }

    @Test
    func decodedTimelineRebasesLocalDelayOnceAndKeepsWireCadence() {
        var timeline = AudioChunkPlaybackTimeline()
        _ = timeline.playTime(wireTimestampUs: 1_000_000, wirePlayTimeUs: 10_000_000, decodedDurationUs: 96_000)
        _ = timeline.playTime(wireTimestampUs: 1_104_490, wirePlayTimeUs: 10_104_490, decodedDurationUs: 96_000)
        timeline.rebaseOutputDelay(from: 100_000, to: 350_000)
        let third = timeline.playTime(
            wireTimestampUs: 1_200_490,
            wirePlayTimeUs: 10_200_490 - 250_000,
            decodedDurationUs: 96_000
        )

        #expect(third.playTimeUs == 10_192_000 - 250_000)
        #expect(third.playTimeUs > 10_096_000 - 250_000)
        #expect(timeline.usesDecodedTimeline)
    }

    @Test
    func chunkTimingExactCadenceHasNoMismatch() {
        var diagnostics = ChunkTimingDiagnostics()
        diagnostics.record(timestampUs: 1_000_000, decodedFrameCount: 960, sampleRate: 48_000)
        diagnostics.record(timestampUs: 1_020_000, decodedFrameCount: 960, sampleRate: 48_000)
        diagnostics.record(timestampUs: 1_040_000, decodedFrameCount: 960, sampleRate: 48_000)

        let snapshot = diagnostics.takeSnapshot()
        #expect(snapshot.chunkCount == 3)
        #expect(snapshot.pairedCount == 2)
        #expect(snapshot.timestampDeltaMinUs == 20_000)
        #expect(snapshot.timestampDeltaMaxUs == 20_000)
        #expect(snapshot.decodedDurationMinUs == 20_000)
        #expect(snapshot.decodedDurationMaxUs == 20_000)
        #expect(snapshot.meanMismatchUs == 0)
        #expect(snapshot.meanAbsoluteMismatchUs == 0)
        #expect(snapshot.maximumAbsoluteMismatchUs == 0)
    }

    @Test
    func chunkTimingReportsSignedAndAbsoluteMismatch() {
        var diagnostics = ChunkTimingDiagnostics()
        diagnostics.record(timestampUs: 1_000_000, decodedFrameCount: 960, sampleRate: 48_000)
        diagnostics.record(timestampUs: 1_019_000, decodedFrameCount: 960, sampleRate: 48_000)
        diagnostics.record(timestampUs: 1_040_000, decodedFrameCount: 960, sampleRate: 48_000)

        let snapshot = diagnostics.takeSnapshot()
        #expect(snapshot.pairedCount == 2)
        #expect(snapshot.meanMismatchUs == 0)
        #expect(snapshot.meanAbsoluteMismatchUs == 1_000)
        #expect(snapshot.maximumAbsoluteMismatchUs == 1_000)
    }

    @Test
    func chunkTimingSnapshotResetsWindowButKeepsNoState() {
        var diagnostics = ChunkTimingDiagnostics()
        diagnostics.record(timestampUs: 1_000_000, decodedFrameCount: 960, sampleRate: 48_000)
        diagnostics.record(timestampUs: 1_020_000, decodedFrameCount: 960, sampleRate: 48_000)
        _ = diagnostics.takeSnapshot()
        diagnostics.record(timestampUs: 2_000_000, decodedFrameCount: 960, sampleRate: 48_000)

        let snapshot = diagnostics.takeSnapshot()
        #expect(snapshot.chunkCount == 1)
        #expect(snapshot.pairedCount == 0)
    }

    @Test
    func defaultsMatchPlayerSyncAccuracyPolicy() {
        #expect(Self.deadbandUs == 100, "soft correction should stop inside the dead band")
        #expect(Self.engageUs == 500, "soft correction should start at the recommended accuracy target")
        #expect(Self.reanchorUs == 51_000, "ten seconds at the speed cap plus the accuracy floor")
        #expect(Self.maxSpeedCorrection == 0.005, "soft correction should not exceed the playback speed cap")
    }

    // MARK: - Integration tests (from tests/sync_correction.rs)

    @Test
    func deadband_smallErrorProducesNoCorrection() {
        let planner = CorrectionPlanner()
        let schedule = planner.plan(errorMicroseconds: Self.deadbandUs - 1, sampleRate: 48_000, currentlyCorrecting: false)
        #expect(schedule == CorrectionSchedule())
    }

    @Test
    func correctionIntervalsStayBoundedAtSupportedSampleRates() {
        let planner = CorrectionPlanner()
        for sampleRate in [24_000, 32_000, 44_100, 48_000, 96_000] {
            let schedule = planner.plan(
                errorMicroseconds: 40_000,
                sampleRate: UInt32(sampleRate),
                currentlyCorrecting: false
            )
            #expect(schedule.dropEveryNFrames > 0)
            let maxInterval = UInt32(Double(sampleRate) / (Double(sampleRate) * CorrectionPlanner.defaultMaxSpeedCorrection))
            #expect(schedule.dropEveryNFrames >= maxInterval - 1)
        }
    }

    @Test
    func positiveErrorProducesDropSchedule() {
        let planner = CorrectionPlanner()
        let schedule = planner.plan(errorMicroseconds: Self.engageUs + 100, sampleRate: 48_000, currentlyCorrecting: false)
        #expect(schedule.dropEveryNFrames > 0)
        #expect(schedule.insertEveryNFrames == 0)
        #expect(!schedule.reanchor)
    }

    @Test
    func negativeErrorProducesInsertSchedule() {
        let planner = CorrectionPlanner()
        let schedule = planner.plan(errorMicroseconds: -(Self.engageUs + 100), sampleRate: 48_000, currentlyCorrecting: false)
        #expect(schedule.insertEveryNFrames > 0)
        #expect(schedule.dropEveryNFrames == 0)
        #expect(!schedule.reanchor)
    }

    @Test
    func largeErrorTriggersReanchor() {
        let planner = CorrectionPlanner()
        let schedule = planner.plan(errorMicroseconds: Self.reanchorUs + 100_000, sampleRate: 48_000, currentlyCorrecting: false)
        #expect(schedule.reanchor)
    }

    // MARK: - Unit tests (from src/audio/sync_correction.rs inline tests)

    @Test
    func noCorrectionWithinEngageThreshold() {
        let planner = CorrectionPlanner()
        // Below engage threshold — should not start correcting
        let schedule = planner.plan(errorMicroseconds: Self.engageUs - 500, sampleRate: 48_000, currentlyCorrecting: false)
        #expect(!schedule.isCorrecting, "should not engage below engage threshold")
    }

    @Test
    func correctionEngagesAboveThreshold() {
        let planner = CorrectionPlanner()
        let schedule = planner.plan(errorMicroseconds: Self.engageUs + 100, sampleRate: 48_000, currentlyCorrecting: false)
        #expect(schedule.isCorrecting, "should engage above engage threshold")
        #expect(schedule.dropEveryNFrames > 0, "positive error = drop")
    }

    @Test
    func hysteresisKeepsCorrectingAboveDeadband() {
        let planner = CorrectionPlanner()
        // Between deadband and engage — should keep correcting if already active
        let midpoint = Self.deadbandUs + (Self.engageUs - Self.deadbandUs) / 2
        let schedule = planner.plan(errorMicroseconds: midpoint, sampleRate: 48_000, currentlyCorrecting: true)
        #expect(schedule.isCorrecting, "should keep correcting above deadband")
    }

    @Test
    func hysteresisStopsBelowDeadband() {
        let planner = CorrectionPlanner()
        let schedule = planner.plan(errorMicroseconds: Self.deadbandUs - 1, sampleRate: 48_000, currentlyCorrecting: true)
        #expect(!schedule.isCorrecting, "should stop below deadband")
    }

    @Test
    func negativeErrorInsertsFrames() {
        let planner = CorrectionPlanner()
        let schedule = planner.plan(errorMicroseconds: -(Self.engageUs + 100), sampleRate: 48_000, currentlyCorrecting: false)
        #expect(schedule.insertEveryNFrames > 0, "negative error = insert")
        #expect(schedule.dropEveryNFrames == 0)
    }

    @Test
    func recoverableErrorPrefersSoftCorrectionWithinTenSeconds() {
        let planner = CorrectionPlanner()
        for sign: Int64 in [-1, 1] {
            let schedule = planner.plan(errorMicroseconds: sign * 50_958, sampleRate: 48_000, currentlyCorrecting: false)
            #expect(!schedule.reanchor)
            let outside = planner.plan(errorMicroseconds: sign * 50_959, sampleRate: 48_000, currentlyCorrecting: false)
            #expect(outside.reanchor)
            let steady = planner.plan(errorMicroseconds: sign * 600_000, sampleRate: 48_000, currentlyCorrecting: false, steadyState: true)
            #expect(!steady.reanchor)
            #expect(steady.isCorrecting)
        }
    }

    @Test
    func exactEngageThresholdDoesNotEngage() {
        let planner = CorrectionPlanner()
        let schedule = planner.plan(errorMicroseconds: Self.engageUs, sampleRate: 48_000, currentlyCorrecting: false)
        #expect(!schedule.isCorrecting, "exactly at engage threshold should not engage (<=)")
    }

    @Test
    func exactDeadbandThresholdDisengages() {
        let planner = CorrectionPlanner()
        let schedule = planner.plan(errorMicroseconds: Self.deadbandUs, sampleRate: 48_000, currentlyCorrecting: true)
        #expect(!schedule.isCorrecting, "exactly at deadband threshold should disengage (<=)")
    }

    @Test
    func negativeHysteresisKeepsInsertingAboveDeadband() {
        let planner = CorrectionPlanner()
        let midpoint = Self.deadbandUs + (Self.engageUs - Self.deadbandUs) / 2
        let schedule = planner.plan(errorMicroseconds: -midpoint, sampleRate: 48_000, currentlyCorrecting: true)
        #expect(schedule.isCorrecting, "should keep correcting negative error above deadband")
        #expect(schedule.insertEveryNFrames > 0, "negative error = insert")
        #expect(schedule.dropEveryNFrames == 0)
    }
}

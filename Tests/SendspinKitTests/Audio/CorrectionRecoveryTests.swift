import Foundation
@testable import SendspinKit
import Testing

@Suite(.serialized)
struct CorrectionRecoveryTests {
    @Test func staleRouteObservationsCannotReachRetiredEngine() async throws {
        let clock = StubClock(offsetMicroseconds: 0)
        let output = SpyAudioOutput()
        let engine = AudioEngine(output: output, scheduler: AudioScheduler(clockSync: clock), clock: clock)
        await engine.start()
        var current = AudioOutputSnapshot(sampleRate: 48_000, reportedBitDepth: 16, diagnosticDescription: "current")
        current.routeIdentity = "current"
        var stale = current
        stale.routeIdentity = "stale"
        engine.commands.enqueue(.outputRoute(current, sequence: 2))
        engine.commands.enqueue(.outputRoute(stale, sequence: 1))
        engine.commands.enqueue(.outputRoute(stale, sequence: 2))
        engine.commands.enqueue(.setOutputDelay(123))
        try #require(await waitUntil { await output.outputDelayUs == 123_000 })
        #expect(await output.routeObservations == [current])
        await engine.shutdown()
        engine.commands.enqueue(.outputRoute(stale, sequence: 3))
        #expect(await output.routeObservations == [current])
    }

    @Test func actualPlayerSuppressionPreservesSteadyStateClock() async throws {
        let player = AudioPlayer(nowMicroseconds: { 0 })
        #expect(await player.playbackDisturbance.lastTime == 0)
        try await player.setOutputSuppressed(true, authority: player.outputSubmissionGate.authority)
        #expect(await player.playbackDisturbance.lastTime == 0)
        try await player.setOutputSuppressed(false, authority: player.outputSubmissionGate.authority)
        #expect(await player.playbackDisturbance.lastTime == 0)
        #expect(await player.playbackDisturbance.reason == .newConnection)
    }

    @Test(arguments: [24_000, 32_000, 44_100, 48_000, 96_000, 192_000], [Int64(-1), Int64(1)])
    func signedRenderedRecoveryReachesFloorThenTarget(rate: Int, sign: Int64) async {
        let interval = (rate * 150 + (rate * 150 / 200_000) * 1_000 - 1) / ((rate * 150 / 200_000) * 1_000)
        let correctableFrames = rate * 10 / interval
        let initial = sign * (CorrectionPlanner.accuracyFloorUs + Int64((correctableFrames - 2) * 1_000_000 / rate))
        let start: Int64 = 1_000_000
        let count = rate * 13
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: count * 4), nowMicroseconds: { 0 })
        defer { state.deallocateResources() }
        state.sampleRate = rate
        state.frameSize = 4
        state.prewarming = false
        state.startupOffsetUs = 0
        state.timeSnapshot = TimeFilterSnapshot(offset: 0, drift: 0, lastUpdate: 0, useDrift: false, clientProcessStartAbsolute: 0)
        let input = (1 ... count).map(Int32.init)
        _ = state.enqueuePCM(input.withUnsafeBytes { Data($0) }, serverTimestamp: start)
        let frames = rate / 100
        var output = [Int32](repeating: 0, count: frames)
        var rendered = 0
        for callback in 0 ..< 1_200 {
            if callback.isMultiple(of: 10) {
                await Task.yield()
            }
            let now = start + initial + Int64(rendered) * 1_000_000 / Int64(rate)
            state.updateCorrectionSchedule(
                localNow: now,
                capacity: output.count * 4,
                frameSize: 4,
                sampleRate: rate,
                inFlightAtCallback: 0
            )
            let before = state.framesConsumed
            output.withUnsafeMutableBytes { pointer in
                #expect(state.fillFrames(into: pointer.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity: pointer.count) == pointer.count)
            }
            rendered += frames
            #expect(output.last == Int32(state.framesConsumed))
            #expect(state.framesConsumed >= before)
            #expect(state.cursorMicroseconds == start + state.framesConsumed * 1_000_000 / Int64(rate))
            #expect(state.flowDiagnostics.reanchors == 0)
            if callback == 999 {
                let residual = initial + Int64(rendered) * 1_000_000 / Int64(rate)
                    - state.framesConsumed * 1_000_000 / Int64(rate)
                #expect(abs(residual) <= CorrectionPlanner.accuracyFloorUs)
            }
        }
        let final = initial + Int64(rendered) * 1_000_000 / Int64(rate)
            - state.framesConsumed * 1_000_000 / Int64(rate)
        #expect(abs(final) <= CorrectionPlanner.defaultEngageUs)
        #expect(sign > 0 ? state.framesConsumed > Int64(rendered) : state.framesConsumed < Int64(rendered))
        #expect(state.underrunCount == 0)
    }

    @Test(arguments: [Int64(800), Int64(-800)])
    func filterDisturbanceUsesEffectiveErrorNotMappingDelta(existingError: Int64) {
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 4_096), nowMicroseconds: { 0 })
        defer { state.deallocateResources() }
        state.frameSize = 2
        state.sampleRate = 48_000
        state.cursorMicroseconds = 1_000_000
        state.lastSyncErrorUs = existingError
        state.timeSnapshot = TimeFilterSnapshot(offset: 0, drift: 0, lastUpdate: 0, useDrift: false, clientProcessStartAbsolute: 0)
        let changed = TimeFilterSnapshot(
            offset: Double(existingError.signum() * 400),
            drift: 0,
            lastUpdate: 0,
            useDrift: false,
            clientProcessStartAbsolute: 0
        )
        state.updateTimeSnapshot(changed, now: 123)
        #expect(state.disturbance.reason == .timeFilter)
        #expect(state.disturbance.lastTime == 123)
        state.updateTimeSnapshot(changed, now: 456)
        #expect(state.disturbance.lastTime == 123)
    }

    @Test func reconstructionPreservesCorrectionButLaterFullClearStartsFresh() {
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 4_096), nowMicroseconds: { 20_000_000 })
        defer { state.deallocateResources() }
        state.frameSize = 2
        state.sampleRate = 48_000
        state.startupOffsetUs = 321
        state.disturbance = PlaybackDisturbance(now: 0)
        state.clearPCM(markDisturbance: false)
        state.prepareCorrectionStartup(preservingTimeline: true, sampleRate: 44_100)
        #expect(state.startupOffsetUs == 321)
        #expect(state.correctionGraceFrames == 0)
        let samples: [Int16] = [1, 2]
        let data = samples.withUnsafeBytes { Data($0) }
        _ = state.enqueuePCM(data, serverTimestamp: 1_000_000)
        #expect(state.disturbance.isSteady(now: 20_000_000))
        state.clearPCM()
        state.prepareCorrectionStartup(preservingTimeline: false, sampleRate: 48_000)
        _ = state.enqueuePCM(data, serverTimestamp: 2_000_000)
        #expect(state.disturbance.reason == .emptyStreamStart)
        #expect(state.disturbance.lastTime == 20_000_000)
        #expect(state.startupOffsetUs == nil)
        #expect(state.correctionGraceFrames == 48_000)
    }

    @Test func filterMappingJumpThatCancelsErrorDoesNotDisturb() {
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 4_096), nowMicroseconds: { 0 })
        defer { state.deallocateResources() }
        state.cursorMicroseconds = 1_000_000
        state.lastSyncErrorUs = 1_500
        state.timeSnapshot = TimeFilterSnapshot(offset: 0, drift: 0, lastUpdate: 0, useDrift: false, clientProcessStartAbsolute: 0)
        state.updateTimeSnapshot(TimeFilterSnapshot(
            offset: -1_500,
            drift: 0,
            lastUpdate: 0,
            useDrift: false,
            clientProcessStartAbsolute: 0
        ), now: 123)
        #expect(state.disturbance.lastTime == 0)
    }
}

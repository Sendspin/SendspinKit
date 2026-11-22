import Foundation
@testable import SendspinKit
import Testing

struct CorrectionQualityTests {
    @Test func steadyStateBeginsTenSecondsAfterLatestDisturbance() {
        var tracker = PlaybackDisturbance(now: 0)
        #expect(!tracker.isSteady(now: 9_999_999))
        #expect(tracker.isSteady(now: 10_000_000))
        for reason in [
            PlaybackDisturbance.Reason.newConnection,
            .emptyStreamStart,
            .fullClear,
            .underrunRecovery,
            .outputDelay,
            .outputDeviceOrLatency,
            .timeFilter
        ] {
            tracker.mark(reason, now: 10_000_000)
            #expect(!tracker.isSteady(now: 19_999_999))
            #expect(tracker.isSteady(now: 20_000_000))
            #expect(tracker.reason == reason)
        }
    }

    @Test func partialClearAndFormatUpdateDoNotResetSteadyState() {
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 4_096), nowMicroseconds: { 20_000_000 })
        defer { state.deallocateResources() }
        state.disturbance = PlaybackDisturbance(now: 0)
        state.frameSize = 2
        state.sampleRate = 48_000
        state.clearPCM(fromTimestamp: 1_000_000)
        #expect(state.disturbance.isSteady(now: 20_000_000))
        state.clearPCM(markDisturbance: false)
        state.sampleRate = 44_100
        #expect(state.disturbance.isSteady(now: 20_000_000))
        state.clearPCM()
        #expect(state.disturbance.reason == .fullClear)
        #expect(!state.disturbance.isSteady(now: 20_000_000))
    }

    @Test func underrunAndFilterJumpMarkDisturbance() {
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 4_096), nowMicroseconds: { 20_000_000 })
        defer { state.deallocateResources() }
        state.disturbance = PlaybackDisturbance(now: 0)
        state.cursorMicroseconds = 1_000_000
        let first = TimeFilterSnapshot(offset: 0, drift: 0, lastUpdate: 0, useDrift: false, clientProcessStartAbsolute: 0)
        state.updateTimeSnapshot(first, now: 15_000_000)
        state.updateTimeSnapshot(first, now: 16_000_000)
        #expect(state.disturbance.lastTime == 0)
        let changed = TimeFilterSnapshot(offset: 2_000, drift: 0, lastUpdate: 0, useDrift: false, clientProcessStartAbsolute: 0)
        state.updateTimeSnapshot(changed, now: 17_000_000)
        #expect(state.disturbance.reason == .timeFilter)
        #expect(state.disturbance.lastTime == 17_000_000)
        state.updateTimeSnapshot(changed, now: 18_000_000)
        #expect(state.disturbance.lastTime == 17_000_000)
        state.sampleRate = 48_000
        state.frameSize = 2
        state.prewarming = false
        var sample: Int16 = 123
        let bytes = withUnsafeBytes(of: &sample) { Data($0) }
        _ = state.enqueuePCM(bytes, serverTimestamp: 1_000_000)
        withUnsafeMutableBytes(of: &sample) { pointer in
            _ = state.fillFrames(into: pointer.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity: pointer.count)
            _ = state.fillFrames(into: pointer.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity: pointer.count)
        }
        #expect(state.underrunCount == 1)
        _ = state.enqueuePCM(bytes, serverTimestamp: state.cursorMicroseconds)
        #expect(state.disturbance.reason == .underrunRecovery)
        #expect(state.disturbance.lastTime == 20_000_000)
    }

    @Test(arguments: [Int64(-600), Int64(600)])
    func timestampJitterDoesNotSnapContinuousPCM(error: Int64) {
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 4_096), nowMicroseconds: { 20_000_000 })
        defer { state.deallocateResources() }
        state.frameSize = 2
        state.sampleRate = 48_000
        state.startupOffsetUs = 0
        state.disturbance = PlaybackDisturbance(now: 0)
        state.timeSnapshot = TimeFilterSnapshot(offset: 0, drift: 0, lastUpdate: 0, useDrift: false, clientProcessStartAbsolute: 0)
        let samples: [Int16] = [101, 102, 103, 104]
        _ = state.enqueuePCM(samples.withUnsafeBytes { Data($0) }, serverTimestamp: 1_000_000)
        state.disturbance = PlaybackDisturbance(now: 0)
        state.updateCorrectionSchedule(localNow: 1_000_000 + error, capacity: 8, frameSize: 2, sampleRate: 48_000, inFlightAtCallback: 0)
        var output = [Int16](repeating: 0, count: 4)
        output.withUnsafeMutableBytes { pointer in
            #expect(state.fillFrames(into: pointer.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity: pointer.count) == 8)
        }
        #expect(output == samples)
        #expect(state.flowDiagnostics.reanchors == 0)
        #expect(state.cursorMicroseconds == 1_000_083)
    }

    @Test(arguments: [24_000, 32_000, 44_100, 48_000, 96_000, 192_000], [false, true])
    func renderedSliding150msSpeedBoundAcrossSupportedRates(rate: Int, insert: Bool) async {
        let count = rate / 2
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: count * 8), nowMicroseconds: { 0 })
        defer { state.deallocateResources() }
        state.sampleRate = rate
        state.frameSize = MemoryLayout<Int32>.size
        let input = (1 ... count).map(Int32.init)
        let bytes = input.withUnsafeBytes { Data($0) }
        #expect(state.enqueuePCM(bytes, serverTimestamp: 1_000_000) == bytes.count)
        state.correctionSchedule = CorrectionPlanner().plan(
            errorMicroseconds: insert ? -40_000 : 40_000,
            sampleRate: UInt32(rate),
            currentlyCorrecting: false
        )
        var events: [Int] = []
        var previous: Int32 = 0
        var output: Int32 = 0
        for frame in 0 ..< rate / 3 {
            if frame.isMultiple(of: 1_000) {
                await Task.yield()
            }
            let before = state.framesConsumed
            let written = withUnsafeMutableBytes(of: &output) { pointer in
                state.fillFrames(into: pointer.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity: pointer.count)
            }
            #expect(written == MemoryLayout<Int32>.size)
            let consumed = state.framesConsumed - before
            if consumed != 1 {
                events.append(frame)
            }
            #expect(output == previous + Int32(consumed))
            previous = output
        }
        #expect(!events.isEmpty)
        let windowFrames = (rate * 150 + 999) / 1_000
        var first = 0
        var last = 0
        for start in 0 ..< rate / 6 {
            while first < events.count, events[first] < start {
                first += 1
            }
            last = max(first, last)
            while last < events.count, events[last] < start + windowFrames {
                last += 1
            }
            #expect((last - first) * 200_000 <= rate * 150)
        }
        #expect(state.cursorMicroseconds == 1_000_000 + state.framesConsumed * 1_000_000 / Int64(rate))
    }
}

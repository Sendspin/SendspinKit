import Foundation
@testable import SendspinKit
import Testing

@Suite(.serialized)
struct CorrectionLayoutTests {
    @Test func packed24BitStereoConvertsToDistinctBackendSamples() throws {
        let decoder = PCMDecoder(bitDepth: 24, channels: 2)
        let decoded = try decoder.decode(Data([1, 0, 0, 254, 255, 255, 3, 0, 0, 252, 255, 255]))
        let expected: [Int32] = [256, -512, 768, -1_024]
        #expect(decoded == expected.withUnsafeBytes { Data($0) })
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 4_096), nowMicroseconds: { 0 })
        defer { state.deallocateResources() }
        state.sampleRate = 48_000
        state.frameSize = 8
        _ = state.enqueuePCM(decoded, serverTimestamp: 1_000_000)
        var rendered = [Int32](repeating: 0, count: 4)
        rendered.withUnsafeMutableBytes { pointer in
            #expect(state.fillFrames(into: pointer.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity: pointer.count) == 16)
        }
        #expect(rendered == expected)
    }

    @Test func noWholeFrameCorrectionWhenWindowBudgetIsBelowOneFrame() {
        let schedule = CorrectionPlanner().plan(
            errorMicroseconds: 1_001,
            sampleRate: 1_000,
            currentlyCorrecting: false,
            steadyState: true
        )
        #expect(!schedule.isCorrecting)
    }

    @Test(arguments: [24_000, 32_000, 44_100, 48_000, 96_000, 192_000], [false, true])
    func fractionalWindowsPreserveEveryChannelAndSampleByte(rate: Int, insert: Bool) async {
        for channels in [1, 2] {
            for width in [2, 3, 4] {
                let count = rate / 3
                let frameSize = channels * width
                var input = Data(count: count * frameSize)
                input.withUnsafeMutableBytes { pointer in
                    let bytes = pointer.bindMemory(to: UInt8.self)
                    for frame in 0 ..< count {
                        for channel in 0 ..< channels {
                            let value = UInt32((frame + 1) * 3 + channel)
                            for byte in 0 ..< width {
                                bytes[frame * frameSize + channel * width + byte] = UInt8(truncatingIfNeeded: value >> (byte * 8))
                            }
                        }
                    }
                }
                var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: input.count), nowMicroseconds: { 0 })
                defer { state.deallocateResources() }
                state.frameSize = frameSize
                state.sampleRate = rate
                _ = state.enqueuePCM(input, serverTimestamp: 1_000_000)
                state.correctionSchedule = CorrectionPlanner().plan(
                    errorMicroseconds: insert ? -40_000 : 40_000,
                    sampleRate: UInt32(rate),
                    currentlyCorrecting: false
                )
                var output = [UInt8](repeating: 0, count: frameSize)
                var events: [Int64] = []
                var contentMatches = true
                for frame in 0 ..< rate / 4 {
                    if frame.isMultiple(of: 1_000) {
                        await Task.yield()
                    }
                    let before = state.framesConsumed
                    output.withUnsafeMutableBufferPointer { pointer in
                        _ = state.fillFrames(into: pointer.baseAddress!, capacity: pointer.count)
                    }
                    if state.framesConsumed - before != 1 {
                        events.append(Int64(frame) * 1_000)
                    }
                    let source = Int(state.framesConsumed) - 1
                    if source >= 0 {
                        for byte in 0 ..< frameSize where output[byte] != input[source * frameSize + byte] {
                            contentMatches = false
                        }
                    }
                }
                #expect(contentMatches)
                #expect(!events.isEmpty)
                let duration = Int64(rate) * 150
                for event in events {
                    for phase: Int64 in [-1, 0, 1, 499, 999] {
                        let start = event + phase
                        let corrections = events.filter { $0 >= start && $0 < start + duration }.count
                        #expect(Int64(corrections) * 200_000 <= duration)
                    }
                }
                #expect(state.cursorMicroseconds == 1_000_000 + state.framesConsumed * 1_000_000 / Int64(rate))
                #expect(state.cursorRemainder == state.framesConsumed * 1_000_000 % Int64(rate))
            }
        }
    }

    @Test func adjacentRouteChangesResetButIdenticalOrDiagnosticUpdatesDoNot() {
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 4_096), nowMicroseconds: { 0 })
        defer { state.deallocateResources() }
        var route = AudioOutputSnapshot(sampleRate: 48_000, reportedBitDepth: 24, diagnosticDescription: "device")
        route.routeIdentity = "first"
        route.latencyMicroseconds = 1_000
        state.updateOutputRoute(route, now: 100)
        #expect(state.disturbance.lastTime == 100)
        route = changedDescription(route)
        state.updateOutputRoute(route, now: 200)
        #expect(state.disturbance.lastTime == 100)
        route.routeIdentity = "second"
        state.updateOutputRoute(route, now: 9_999_999)
        #expect(!state.disturbance.isSteady(now: 19_999_998))
        #expect(state.disturbance.isSteady(now: 19_999_999))
        route.latencyMicroseconds = 2_000
        state.updateOutputRoute(route, now: 10_000_000)
        #expect(!state.disturbance.isSteady(now: 19_999_999))
        #expect(state.disturbance.isSteady(now: 20_000_000))
    }

    private func changedDescription(_ route: AudioOutputSnapshot) -> AudioOutputSnapshot {
        var result = AudioOutputSnapshot(
            sampleRate: route.sampleRate,
            reportedBitDepth: route.reportedBitDepth,
            diagnosticDescription: "unchanged device, different diagnostic"
        )
        result.routeIdentity = route.routeIdentity
        result.latencyMicroseconds = route.latencyMicroseconds
        return result
    }
}

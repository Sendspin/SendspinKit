import Foundation
@testable import SendspinKit
import Testing

struct AudioSubmissionGateTests {
    @Test func revokedReleaseCannotReopenFinalSubmissionGate() throws {
        let gate = AudioSubmissionGate()
        gate.close()
        let lease = gate.authority
        gate.close()
        #expect(!gate.reopen(ifAuthorized: lease))
        #expect(gate.begin() == nil)
        #expect(gate.reopen(ifAuthorized: gate.authority))
        let fresh = try #require(gate.begin())
        #expect(gate.isCurrent(fresh))
        gate.end()
    }

    @Test func pausedBackendReleaseCannotOutliveSynchronousEngineHold() async throws {
        let output = SelectivePCMOutput()
        let clock = StubClock()
        let scheduler = AudioScheduler(clockSync: clock)
        let engine = AudioEngine(output: output, scheduler: scheduler, clock: clock)
        let format = try AudioFormatSpec(codec: .pcm, channels: 1, sampleRate: 48_000, bitDepth: 16)
        await output.prepare(format: format, codecHeader: nil)
        try await engine.setOutputSuppressed(true)
        await output.suspendRelease()
        let release = Task { () -> Bool in
            do {
                try await engine.setOutputSuppressed(false)
                return true
            } catch { return false }
        }
        let paused = await waitUntil { await output.releasePaused }
        #expect(paused)
        engine.closeOutputAdmission()
        #expect(output.outputSubmissionGate.begin() == nil)
        await output.resumeRelease()
        #expect(await release.value == false)
        #expect(await engine.outputSuppressed)
        #expect(output.outputSubmissionGate.begin() == nil)
        let pcm = [Int16](repeating: 22, count: 8).withUnsafeBytes { Data($0) }
        await output.playPCM(pcm, serverTimestamp: 1_000_000, playTimeMicroseconds: nil, timelineAdjustmentUs: nil)
        #expect(await output.handoffs == 0)
        try await engine.setOutputSuppressed(true)
        try await engine.setOutputSuppressed(false)
        await output.playPCM(pcm, serverTimestamp: 2_000_000, playTimeMicroseconds: nil, timelineAdjustmentUs: nil)
        #expect(await output.render(frames: 8) == [Int16](repeating: 22, count: 8))
        await engine.shutdown()
    }

    @Test func copiedBufferGenerationCannotSurviveHoldAndRelease() throws {
        let gate = AudioSubmissionGate()
        let copied = try #require(gate.begin())
        gate.close()
        #expect(!gate.isCurrent(copied))
        #expect(gate.begin() == nil)
        gate.end()
        gate.reopen()
        #expect(!gate.isCurrent(copied))
        let fresh = try #require(gate.begin())
        #expect(gate.isCurrent(fresh))
        gate.end()
    }

    @Test func closeDuringProcessCannotEnqueueCopiedPCM() throws {
        let gate = AudioSubmissionGate()
        let ticket = try #require(gate.begin())
        var processed = false
        var enqueued = false
        gate.submit(ticket) {
            processed = true
            gate.close()
        } enqueue: {
            enqueued = true
        }
        gate.end()
        #expect(processed)
        #expect(!enqueued)
    }

    @Test func closeBeforeFinalSubmissionRejectsProcessAndEnqueue() throws {
        let gate = AudioSubmissionGate()
        let ticket = try #require(gate.begin())
        gate.close()
        var processed = false
        var enqueued = false
        gate.submit(ticket) { processed = true } enqueue: { enqueued = true }
        gate.end()
        #expect(!processed)
        #expect(!enqueued)
    }

    @Test func acknowledgedCallbackCanFinishWithoutLockReentrancy() async throws {
        let gate = AudioSubmissionGate()
        let callback = try #require(gate.begin())
        gate.close()
        let completion = Task { await gate.waitUntilIdle() }
        #expect(await waitUntil { gate.pendingAcknowledgements == 1 })
        #expect(!gate.isCurrent(callback))
        gate.end()
        await completion.value
        #expect(gate.begin() == nil)
    }

    @Test func heldPCMIsDiscardedAndFreshPCMCanRender() async throws {
        let output = SelectivePCMOutput()
        let format = try AudioFormatSpec(codec: .pcm, channels: 1, sampleRate: 48_000, bitDepth: 16)
        await output.prepare(format: format, codecHeader: nil)
        let old = [Int16](repeating: 11, count: 8).withUnsafeBytes { Data($0) }
        let fresh = [Int16](repeating: 22, count: 8).withUnsafeBytes { Data($0) }
        await output.playPCM(old, serverTimestamp: 1_000_000, playTimeMicroseconds: nil, timelineAdjustmentUs: nil)
        try await output.setOutputSuppressed(true)
        await output.playPCM(old, serverTimestamp: 2_000_000, playTimeMicroseconds: nil, timelineAdjustmentUs: nil)
        try await output.setOutputSuppressed(false)
        await output.playPCM(fresh, serverTimestamp: 3_000_000, playTimeMicroseconds: nil, timelineAdjustmentUs: nil)
        #expect(await output.render(frames: 8) == [Int16](repeating: 22, count: 8))
    }
}

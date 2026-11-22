import Foundation
@testable import SendspinKit

private final class RenderStorage: @unchecked Sendable {
    var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 32_768))
    deinit { state.deallocateResources() }
}

actor SelectivePCMOutput: AudioOutput {
    private let storage = RenderStorage()
    private var outputSuppressed = false

    nonisolated let outputSubmissionGate = AudioSubmissionGate()
    private var releaseWaiter: OutputDeviceLiveWaiter?
    private var pauseRelease = false
    private(set) var releasePaused = false
    private var suppressionWaiter: OutputDeviceLiveWaiter?
    private var pauseSuppression = false
    private(set) var suppressionPaused = false

    func suspendSuppression() {
        pauseSuppression = true
    }

    func resumeSuppression() {
        suppressionWaiter?.resume()
    }

    func suspendRelease() {
        pauseRelease = true
    }

    func resumeRelease() {
        releaseWaiter?.resume()
    }

    func setOutputSuppressed(_ suppressed: Bool, authority: UInt64) async throws {
        if suppressed, pauseSuppression {
            pauseSuppression = false
            let waiter = OutputDeviceLiveWaiter()
            suppressionWaiter = waiter
            suppressionPaused = true
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter.install($0) }
            } onCancel: {
                waiter.resume()
            }
            suppressionPaused = false
            suppressionWaiter = nil
            try Task.checkCancellation()
        }
        if !suppressed, pauseRelease {
            pauseRelease = false
            let waiter = OutputDeviceLiveWaiter()
            releaseWaiter = waiter
            releasePaused = true
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter.install($0) }
            } onCancel: {
                waiter.resume()
            }
            releasePaused = false
            releaseWaiter = nil
        }
        if !suppressed {
            guard outputSubmissionGate.reopen(ifAuthorized: authority) else { throw CancellationError() }
        }
        outputSuppressed = suppressed
        storage.state.clearPCM()
    }

    private(set) var isPlaying = false
    private(set) var handoffs = 0
    private(set) var partialClears = 0
    private(set) var fullClears = 0
    private(set) var stops = 0
    private var blockedTimestamp: Int64?
    private var submissionWaiter: OutputDeviceLiveWaiter?
    private(set) var suspendedTimestamp: Int64?
    private(set) var submittedTimestamps: [Int64] = []

    func suspendSubmission(at timestamp: Int64) {
        blockedTimestamp = timestamp
    }

    func releaseSubmission() {
        submissionWaiter?.resume()
    }

    func playPCM(
        _ pcm: Data, serverTimestamp: Int64, playTimeMicroseconds: Int64?,
        timelineAdjustmentUs: Int64?, receiptSegment: MediaReceiptSegment?
    ) async throws {
        if blockedTimestamp == serverTimestamp {
            blockedTimestamp = nil
            let waiter = OutputDeviceLiveWaiter()
            submissionWaiter = waiter
            suspendedTimestamp = serverTimestamp
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter.install($0) }
            } onCancel: {
                waiter.resume()
            }
            submissionWaiter = nil
            suspendedTimestamp = nil
        }
        guard receiptSegment?.contains(serverTimestamp) ?? true else { return }
        playPCM(pcm, serverTimestamp: serverTimestamp, playTimeMicroseconds: playTimeMicroseconds, timelineAdjustmentUs: timelineAdjustmentUs)
    }

    var telemetrySnapshot: AudioPlayer.TelemetrySnapshot {
        AudioPlayer.TelemetrySnapshot(
            cursorMicroseconds: 0, sampleRate: storage.state.sampleRate, syncErrorUs: 0,
            correctionSchedule: CorrectionSchedule(), underrunCount: 0, pcmBytesDropped: 0,
            startupOffsetUs: nil, spinUpUs: -1, startupPadFrames: 0, framesConsumed: 0,
            silentBuffers: 0, enqueueFailures: 0, peakOutputLevel: 0, appliedVolume: 0,
            queueGain: -1, deviceVolume: -1, deviceMuted: false, framesInFlight: 0
        )
    }

    func prepare(format: AudioFormatSpec, codecHeader _: Data?) {
        storage.state.sampleRate = format.sampleRate
        storage.state.frameSize = format.channels * format.effectiveOutputBitDepth / 8
    }

    func startPrepared() {
        isPlaying = true
    }

    private var backendHoldUs: Int64 = 0
    func setBackendHold(_ microseconds: Int64) {
        backendHoldUs = microseconds
    }

    func pipelineLatencyMicroseconds() -> Int64 {
        backendHoldUs
    }

    func startupLeadMicroseconds() -> Int64 {
        0
    }

    func waitUntilOutputDeviceIsLive() async throws {}
    func start(format: AudioFormatSpec, codecHeader: Data?) {
        prepare(format: format, codecHeader: codecHeader)
        isPlaying = true
    }

    func stop() {
        isPlaying = false; stops += 1
    }

    func stopAfterFade() {
        stop()
    }

    func swapDecoder(format _: AudioFormatSpec, codecHeader _: Data?) {}
    func switchHardwareFormat(format: AudioFormatSpec) {
        prepare(format: format, codecHeader: nil)
    }

    func decode(_ data: Data) -> Data {
        data
    }

    func playPCM(_ pcm: Data, serverTimestamp: Int64, playTimeMicroseconds: Int64?, timelineAdjustmentUs: Int64?) {
        guard !outputSuppressed, let ticket = outputSubmissionGate.begin() else { return }
        defer { outputSubmissionGate.end() }
        guard outputSubmissionGate.isCurrent(ticket) else { return }
        storage.state.enqueuePCM(
            pcm,
            serverTimestamp: serverTimestamp,
            localPlayTime: playTimeMicroseconds,
            timelineAdjustmentUs: timelineAdjustmentUs
        )
        handoffs += 1
        submittedTimestamps.append(serverTimestamp)
    }

    func clearBuffer() {
        storage.state.clearPCM(); fullClears += 1
    }

    func clearBuffer(fromTimestamp: Int64) {
        storage.state.clearPCM(fromTimestamp: fromTimestamp); partialClears += 1
    }

    func setVolume(_: Float) {}
    func setMute(_: Bool) {}
    func setOutputDelayMicroseconds(_ delay: Int64) {
        storage.state.outputDelayUs = delay
    }

    func updateTimeSnapshot(_: TimeFilterSnapshot) {}
    func pollReanchor() -> Int64? {
        nil
    }

    func reanchorCursor(to _: Int64) {}

    func render(frames: Int) -> [Int16] {
        var samples = [Int16](repeating: 0, count: frames)
        samples.withUnsafeMutableBytes {
            _ = storage.state.fillFrames(into: $0.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity: $0.count)
        }
        return samples
    }
}

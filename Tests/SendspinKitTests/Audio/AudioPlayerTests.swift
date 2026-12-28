import Foundation
@testable import SendspinKit
import Testing

enum RealAudioTestGate {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["SENDSPIN_REAL_AUDIO_TESTS"] == "1"
    }

    static let reason: Comment = "Set SENDSPIN_REAL_AUDIO_TESTS=1 to run real AudioQueue hardware tests"
}

extension Tag {
    @Tag static var hardware: Self
}

@Suite(.tags(.hardware))
struct AudioPlayerTests {
    @Test
    func bufferSizingUsesDurationRateAndOutputWidth() throws {
        let components = audioQueueBufferDuration.components
        let milliseconds = components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
        for rate in [44_100, 48_000] {
            let expectedFrames = Int(milliseconds) * rate / 1_000
            for codec in [AudioCodec.pcm, .flac, .opus] {
                for bitDepth in [16, 24, 32] {
                    let format = try AudioFormatSpec(codec: codec, channels: 2, sampleRate: rate, bitDepth: bitDepth)
                    let size = audioQueueBufferSize(for: format)
                    // Only 16-bit PCM passes through; 24-bit PCM is unpacked and compressed codecs decode to Int32.
                    let sampleBytes = codec == .pcm && bitDepth == 16
                        ? MemoryLayout<Int16>.size : MemoryLayout<Int32>.size
                    #expect(size.frames == expectedFrames)
                    #expect(Int(size.bytes) == expectedFrames * format.channels * sampleBytes)
                }
            }
        }

        // A rate too low for one frame per buffer duration still allocates a single frame.
        let subFrameRate = Int(1_000 / milliseconds) / 2
        let tiny = try AudioFormatSpec(codec: .pcm, channels: 1, sampleRate: subFrameRate, bitDepth: 16)
        let tinySize = audioQueueBufferSize(for: tiny)
        #expect(tinySize.frames == 1)
        #expect(Int(tinySize.bytes) == MemoryLayout<Int16>.size)
    }

    @Test
    func initializeAudioPlayerWithDependencies() async {
        let player = AudioPlayer()

        let isPlaying = await player.isPlaying
        #expect(isPlaying == false)
    }

    @Test(.enabled(if: RealAudioTestGate.enabled, RealAudioTestGate.reason))
    func prepareCountsEachPrimedBufferOnce() async throws {
        let player = AudioPlayer()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        try await player.prepare(format: format, codecHeader: nil)
        let expected = Int64(audioQueueBufferCount) * Int64(audioQueueBufferSize(for: format).frames)
        let primedFrames = await player.totalFramesEnqueued
        await player.stop()
        #expect(primedFrames == expected)
    }

    @Test(.enabled(if: RealAudioTestGate.enabled, RealAudioTestGate.reason))
    func nativeStopFadePreservesVolumeAndAllowsRestart() async throws {
        let player = AudioPlayer()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        try await player.start(format: format, codecHeader: nil)
        await player.setVolume(0.5)
        await player.stopAfterFade()
        #expect(await !player.isPlaying)
        #expect(await player.volume == 0.5)
        try await player.start(format: format, codecHeader: nil)
        #expect(await player.isPlaying)
        #expect(await player.telemetrySnapshot.queueGain == 1)
        await player.stop()
    }

    @Test(.enabled(if: RealAudioTestGate.enabled, RealAudioTestGate.reason))
    func configureAudioFormat() async throws {
        let player = AudioPlayer()

        let format = try AudioFormatSpec(
            codec: .pcm,
            channels: 2,
            sampleRate: 48_000,
            bitDepth: 16
        )

        try await player.start(format: format, codecHeader: nil)

        let isPlaying = await player.isPlaying
        #expect(isPlaying == true)
    }

    @Test(.enabled(if: RealAudioTestGate.enabled, RealAudioTestGate.reason))
    func playPCMDataWithTimestamp() async throws {
        let player = AudioPlayer()

        let format = try AudioFormatSpec(
            codec: .pcm,
            channels: 2,
            sampleRate: 48_000,
            bitDepth: 16
        )

        try await player.start(format: format, codecHeader: nil)

        // Create 1 second of silence
        let bytesPerSample = format.channels * format.bitDepth / 8
        let samplesPerSecond = format.sampleRate
        let pcmData = Data(repeating: 0, count: samplesPerSecond * bytesPerSample)

        // Should not throw — timestamp 0 is fine for tests
        try await player.playPCM(pcmData, serverTimestamp: 0)

        await player.stop()
    }

    @Test(.enabled(if: RealAudioTestGate.enabled, RealAudioTestGate.reason))
    func verifyOldEnqueueMethodRemoved() async throws {
        // Exercise the scheduler-backed timestamped PCM path.

        let player = AudioPlayer()

        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        try await player.start(format: format, codecHeader: nil)

        let pcmData = Data(repeating: 0, count: 1_024)
        try await player.playPCM(pcmData, serverTimestamp: 0)

        await player.stop()
    }

    @Test(.enabled(if: RealAudioTestGate.enabled, RealAudioTestGate.reason))
    func sameFormatPrepareWhilePlayingRebuildsForPreparedRestart() async throws {
        let player = AudioPlayer()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)

        try await player.start(format: format, codecHeader: nil)
        #expect(await player.isPlaying)

        try await player.prepare(format: format, codecHeader: nil)
        #expect(await !(player.isPlaying), "prepare must stop a live same-format queue before a prepared restart")

        let frameBytes = format.channels * format.effectiveOutputBitDepth / 8
        try await player.playPCM(Data(repeating: 0, count: format.sampleRate * frameBytes / 10), serverTimestamp: 123_000)
        try await player.startPrepared()
        #expect(await player.isPlaying)

        await player.stop()
    }

    // MARK: - PCM decoding

    @Test
    func pcmDecoder16BitPassesThroughLittleEndianSamples() throws {
        let decoder = PCMDecoder(bitDepth: 16, channels: 1)
        let input = Data([0x34, 0x12, 0xCD, 0xAB])

        let decoded = try decoder.decode(input)

        #expect(decoded == input, "16-bit PCM wire bytes are already little-endian signed samples")
    }

    @Test
    func pcmDecoder24BitUnpacksLittleEndianSamplesIntoLeftJustifiedInt32() throws {
        let decoder = PCMDecoder(bitDepth: 24, channels: 1)
        let input = Data([
            0x56, 0x34, 0x12, // 0x123456 -> 0x12345600
            0xFF, 0xFF, 0x7F // max positive -> 0x7FFFFF00
        ])

        let decoded = try decoder.decode(input)

        #expect(Array(decoded) == [
            0x00, 0x56, 0x34, 0x12,
            0x00, 0xFF, 0xFF, 0x7F
        ])
    }

    @Test
    func pcmDecoder24BitSignExtendsNegativeSamples() throws {
        let decoder = PCMDecoder(bitDepth: 24, channels: 1)
        let input = Data([
            0x00, 0x00, 0x80, // min negative -> 0x80000000 after left shift
            0xFF, 0xFF, 0xFF // -1 -> 0xFFFFFF00 after left shift
        ])

        let decoded = try decoder.decode(input)

        #expect(Array(decoded) == [
            0x00, 0x00, 0x00, 0x80,
            0x00, 0xFF, 0xFF, 0xFF
        ])
    }

    @Test
    func pcmDecoderReturnsEmptyForEmptyInputAtEveryWidth() throws {
        // The empty→empty invariant is uniform across PCM widths. The 24-bit case is
        // load-bearing: without the front-door guard it would trap in withUnsafeBytes
        // (baseAddress is nil for empty Data).
        for bitDepth in [16, 24, 32] {
            let decoder = PCMDecoder(bitDepth: bitDepth, channels: 1)
            let decoded = try decoder.decode(Data())
            #expect(decoded.isEmpty, "bitDepth \(bitDepth): empty input must decode to empty output")
        }
    }

    /// The pipeline latency used by both the engine and sync corrector includes the buffers
    /// `prepare()` primes and the device path beyond them. Omitting the device path understates
    /// how far ahead of the speaker the cursor runs.
    @Test(
        "pipeline latency counts the device path, not just our buffers",
        .enabled(if: RealAudioTestGate.enabled, RealAudioTestGate.reason)
    )
    func pipelineLatencyIncludesDeviceLatency() async throws {
        let player = AudioPlayer(pcmBufferCapacity: 1 << 18)
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 44_100, bitDepth: 16)
        try await player.prepare(format: format, codecHeader: nil)
        defer { Task { await player.stop() } }

        let depth = Int64(audioQueueBufferCount) * Int64(audioQueueBufferSize(for: format).frames) * 1_000_000
            / Int64(format.sampleRate)
        let reported = await player.pipelineLatencyMicroseconds()

        #expect(reported >= depth, "latency must at least cover the buffers we prime")

        // Zero where the platform exposes no route (or no audio device is present), so the
        // device-term assertion only applies when there is one to report.
        let deviceLatency = OutputDeviceLatency.currentMicroseconds()
        if deviceLatency > 0 {
            #expect(
                reported == depth + deviceLatency,
                "expected depth \(depth) + device \(deviceLatency), got \(reported)"
            )
        }
    }

    // MARK: - Perceptual volume

    @Test
    func reanchorTargetUsesDriftAwareSharedEquilibrium() {
        let snapshot = TimeFilterSnapshot(
            offset: 5_000,
            drift: 0.1,
            lastUpdate: 500_000,
            useDrift: true,
            clientProcessStartAbsolute: 1_000_000
        )
        let localNow: Int64 = 2_000_000
        let pipelineLatencyUs: Int64 = 150_000
        let outputDelayUs: Int64 = 237_000
        let expectedLocalTarget = localNow + pipelineLatencyUs + outputDelayUs
        // Independent calculation of localTimeToServer for this deliberately amplified drift.
        let clientRelative = expectedLocalTarget - snapshot.clientProcessStartAbsolute
        let expectedOffset = snapshot.offset + snapshot.drift * (Double(clientRelative) - Double(snapshot.lastUpdate))
        let independentlyMappedTarget = clientRelative + Int64(expectedOffset.rounded())

        let correctionTarget = AudioPlayer.correctionEquilibriumServerTime(
            snapshot: snapshot,
            localNow: localNow,
            pipelineLatencyUs: pipelineLatencyUs,
            outputDelayUs: outputDelayUs
        )
        let rebaselinedCursor = AudioPlayer.graceExpiryRebaselineCursor(
            snapshot: snapshot,
            localNow: localNow,
            pipelineLatencyUs: pipelineLatencyUs,
            outputDelayUs: outputDelayUs
        )

        #expect(correctionTarget == independentlyMappedTarget)
        #expect(rebaselinedCursor == independentlyMappedTarget)
        #expect(correctionTarget != snapshot.localTimeToServer(localNow) + pipelineLatencyUs + outputDelayUs)
    }

    @Test
    func correctionEquilibriumSaturatesLocalLatencyBeforeSnapshotMapping() {
        let snapshot = TimeFilterSnapshot(
            offset: 0,
            drift: 0,
            lastUpdate: 0,
            useDrift: false,
            clientProcessStartAbsolute: 0
        )
        #expect(AudioPlayer.correctionEquilibriumServerTime(
            snapshot: snapshot,
            localNow: .max - 10,
            pipelineLatencyUs: 100,
            outputDelayUs: 100
        ) == .max)
    }

    @Test
    func perceptualGainAtBoundaries() {
        #expect(AudioPlayer.perceptualGain(0.0) == 0.0)
        #expect(AudioPlayer.perceptualGain(1.0) == 1.0)
    }

    @Test
    func perceptualGainIsNonLinear() {
        let halfLinear = AudioPlayer.perceptualGain(0.5)
        // (0.5)^1.5 ≈ 0.354 — quieter than linear 0.5
        #expect(halfLinear < 0.5)
        #expect(halfLinear > 0.0)
        // Should be close to 0.354
        #expect(abs(halfLinear - 0.354) < 0.01)
    }

    @Test
    func perceptualGainIsMonotonicallyIncreasing() {
        var previous: Float = -1.0
        for i in 0 ... 100 {
            let gain = AudioPlayer.perceptualGain(Float(i) / 100.0)
            #expect(gain >= previous, "Gain should increase: \(i)% gave \(gain), previous was \(previous)")
            previous = gain
        }
    }

    @Test(.enabled(if: RealAudioTestGate.enabled, RealAudioTestGate.reason))
    func decodeMethodStillAvailable() async throws {
        let player = AudioPlayer()

        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        try await player.start(format: format, codecHeader: nil)

        // Decode should work for PCM passthrough
        let inputData = Data(repeating: 0, count: 1_024)
        let decoded = try await player.decode(inputData)

        #expect(decoded.count == 1_024) // PCM passthrough should return same size

        await player.stop()
    }
}

// ABOUTME: Tests startup release timing helpers for primed AudioQueue startup.
// ABOUTME: Covers startup release timing and join-in-progress stale chunk selection.
import Foundation
@testable import SendspinKit
import Testing

@Suite("Audio startup release")
struct AudioStartupReleaseTests {
    /// Startup timing follows the server's schedule, not a local accumulation target.
    /// The server already schedules the first chunk far enough ahead; `min_buffer_ms` is a
    /// request for ongoing depth during playback, not a precondition for starting.
    @Test("startup releases on the first chunk's play time regardless of buffered span")
    func startupReleasesOnFirstChunkPlayTime() {
        let firstPlayTime: Int64 = 1_000_000
        let startupLeadUs: Int64 = 92_000
        let nowUs = firstPlayTime - 5_000_000 // well before playback is due

        // A single chunk — the shortest possible stream, far under any min-buffer.
        let single = AudioEngine.startupReleaseCandidate(
            playTimes: [firstPlayTime],
            nowUs: nowUs,
            startupLeadUs: startupLeadUs
        )
        #expect(single?.index == 0)
        #expect(single?.releaseTimeUs == firstPlayTime - startupLeadUs)

        // Adding more content does not change when we start.
        let longer = AudioEngine.startupReleaseCandidate(
            playTimes: [firstPlayTime, firstPlayTime + 20_000, firstPlayTime + 40_000],
            nowUs: nowUs,
            startupLeadUs: startupLeadUs
        )
        #expect(longer?.releaseTimeUs == single?.releaseTimeUs)
    }

    /// `buffer_capacity` caps queued duration below the requested `min_buffer_ms`,
    /// which the spec explicitly permits for high byte-rate codecs. Such a
    /// stream is perfectly normal and must start.
    @Test("a stream whose queued duration stays under min-buffer still starts")
    func capacityBoundStreamStillStarts() {
        let firstPlayTime: Int64 = 1_000_000
        let startupLeadUs: Int64 = 92_000
        let minBufferUs = Int64(defaultMinBufferMs) * 1_000
        // Queued duration permanently below the requested minimum.
        let playTimes = [firstPlayTime, firstPlayTime + minBufferUs / 4]

        let candidate = AudioEngine.startupReleaseCandidate(
            playTimes: playTimes,
            nowUs: firstPlayTime - 1_000_000,
            startupLeadUs: startupLeadUs
        )

        #expect(candidate?.index == 0)
        #expect(candidate?.releaseTimeUs == firstPlayTime - startupLeadUs)
    }

    @Test("startup release candidate skips stale join-in-progress chunks")
    func startupReleaseCandidateSkipsStaleJoinInProgressChunks() {
        let firstPlayTime: Int64 = 1_000_000
        let chunkStepUs: Int64 = 100_000
        let playTimes = (0 ... 7).map { firstPlayTime + Int64($0) * chunkStepUs }
        let startupLeadUs: Int64 = 90_000
        let nowUs = playTimes[0] - startupLeadUs + CorrectionPlanner.defaultEngageUs + 1

        let candidate = AudioEngine.startupReleaseCandidate(
            playTimes: playTimes,
            nowUs: nowUs,
            startupLeadUs: startupLeadUs
        )
        #expect(candidate?.index == 1)
        #expect(candidate?.releaseTimeUs == playTimes[1] - startupLeadUs)
    }

    /// Every buffered chunk is already too late to start on, so there is nothing to start:
    /// wait for a chunk far enough ahead rather than beginning mid-chunk.
    @Test("startup release candidate waits when every buffered chunk is stale")
    func startupReleaseCandidateWaitsWhenAllChunksAreStale() {
        let firstPlayTime: Int64 = 1_000_000
        let startupLeadUs: Int64 = 92_000
        let playTimes = [firstPlayTime, firstPlayTime + 20_000]
        // Past the last chunk's start moment, beyond the lateness tolerance.
        let nowUs = playTimes[1] - startupLeadUs + CorrectionPlanner.defaultEngageUs + 1

        let candidate = AudioEngine.startupReleaseCandidate(
            playTimes: playTimes,
            nowUs: nowUs,
            startupLeadUs: startupLeadUs
        )
        #expect(candidate == nil)
    }

    /// `serverTimeToLocal` saturates rather than trapping, so a malformed wire timestamp
    /// reaches this helper sitting at the `Int64` bounds. Unguarded, `playTime -
    /// startupLeadUs` traps at `Int64.min` and kills the engine actor.
    @Test("startup release candidate skips unrepresentable play times")
    func startupReleaseCandidateSkipsUnrepresentablePlayTimes() {
        let startupLeadUs: Int64 = 92_000
        let nowUs: Int64 = 1_700_000_000_000_000
        let viable = nowUs + 500_000

        let candidate = AudioEngine.startupReleaseCandidate(
            playTimes: [.min, Int64.min + 1, viable],
            nowUs: nowUs,
            startupLeadUs: startupLeadUs
        )

        #expect(candidate?.index == 2, "the saturated entries must be skipped, not selected")
        #expect(candidate?.releaseTimeUs == viable - startupLeadUs)
    }

    /// A play time saturated at `Int64.max` does not overflow, so it is selected — and the
    /// resulting release instant is ~292,000 years out. The wait must end so the release
    /// is re-examined instead of committing for the life of the process.
    @Test("an absurd release instant yields a bounded wait, not a permanent one")
    func absurdReleaseInstantYieldsBoundedWait() throws {
        let nowUs: Int64 = 1_700_000_000_000_000
        let candidate = AudioEngine.startupReleaseCandidate(
            playTimes: [.max],
            nowUs: nowUs,
            startupLeadUs: 92_000
        )
        let releaseTime = try #require(candidate?.releaseTimeUs)

        #expect(
            AudioEngine.startupWaitMicroseconds(releaseTimeUs: releaseTime, nowUs: nowUs)
                == AudioEngine.startupRecheckIntervalUs
        )
    }

    /// The wait stops short of the release instant so the final approach can use
    /// `yieldUntilReleaseInstant`. Sleeping the exact remainder can overshoot the target
    /// because timer granularity adds scheduling error.
    @Test("a wait stops short of the release instant")
    func waitStopsShortOfReleaseInstant() {
        let nowUs: Int64 = 1_700_000_000_000_000
        let remainingUs = AudioEngine.startupRecheckIntervalUs / 2
        let releaseTime = nowUs + remainingUs

        #expect(
            AudioEngine.startupWaitMicroseconds(releaseTimeUs: releaseTime, nowUs: nowUs)
                == remainingUs - AudioEngine.startupSpinThresholdUs
        )
    }

    /// Inside the spin window there is nothing left to sleep for: the remaining distance is
    /// closed by yielding, so any sleep here would only overshoot it.
    @Test("a release inside the spin window is not slept for at all")
    func imminentReleaseIsNotSlept() {
        let nowUs: Int64 = 1_700_000_000_000_000
        let releaseTime = nowUs + AudioEngine.startupSpinThresholdUs / 2

        #expect(AudioEngine.startupWaitMicroseconds(releaseTimeUs: releaseTime, nowUs: nowUs) == 0)
    }

    /// The yield loop handles only the final approach. A still-distant instant belongs to
    /// another sleep hop, so it must be declined without polling.
    @Test("the yield loop declines a distant release instant")
    func yieldLoopDeclinesDistantInstant() async {
        let distant = MonotonicClock.absoluteMicroseconds() + AudioEngine.startupSpinThresholdUs * 10

        let start = MonotonicClock.absoluteMicroseconds()
        await AudioEngine.yieldUntilReleaseInstant(distant)
        let elapsed = MonotonicClock.absoluteMicroseconds() - start

        // Between the cost of declining (an actor hop) and the cost of not declining
        // (the full budget), so neither load nor scheduling noise can flip the verdict.
        #expect(
            elapsed < AudioEngine.startupSpinThresholdUs * 2,
            "declining must not poll: took \(elapsed)us"
        )
    }

    /// A due wait releases the chunk it was armed for even when wake-up exceeds the lateness
    /// tolerance. Re-testing lateness would incorrectly slide a deliberately scheduled start
    /// to the next chunk.
    @Test("a release the wait was armed for survives a late wake")
    func awaitedReleaseSurvivesLateWake() {
        let startupLeadUs: Int64 = 100_000
        let playTimes: [Int64] = [1_000_000, 1_100_000]
        let awaited = playTimes[0] - startupLeadUs
        // Woken an order of magnitude later than the tolerance permits.
        let nowUs = awaited + CorrectionPlanner.defaultEngageUs * 10

        let honoured = AudioEngine.releaseSelection(
            playTimes: playTimes,
            nowUs: nowUs,
            startupLeadUs: startupLeadUs,
            awaitedReleaseTimeUs: awaited
        )
        #expect(honoured?.index == 0, "the awaited chunk must be released, not skipped")
        #expect(honoured?.releaseTimeUs == awaited)

        // With no wait to honour, the same chunk is correctly skipped as unplayable.
        let unawaited = AudioEngine.releaseSelection(
            playTimes: playTimes,
            nowUs: nowUs,
            startupLeadUs: startupLeadUs,
            awaitedReleaseTimeUs: nil
        )
        #expect(unawaited?.index == 1, "a chunk nobody waited for stays subject to the tolerance")
    }

    /// The wait sleeps through the schedule rather than polling it. Cancellation ends a
    /// superseded wait, and its token prevents a late continuation from re-arming it.
    @Test("the startup wait sleeps through the schedule rather than polling it")
    func startupWaitDoesNotPoll() async throws {
        let time = VirtualStartupClock()
        defer { Task { await time.releaseSleeps() } }
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()

        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        let firstTimestamp: Int64 = 500_000
        for index in 0 ..< 8 {
            await engine.commands.enqueue(
                .chunk(Data(repeating: UInt8(index), count: 100), ts: firstTimestamp + Int64(index) * 100_000)
            )
        }

        #expect(await waitUntil(timeout: audioProcessingBudget) { await engine.appliedCommandKinds().count(where: { $0 == .chunk }) == 8 })
        await time.releaseSleeps()
        #expect(
            await time.waitUntil(advancingTo: firstTimestamp) { await output.recordedCalls.contains("startPrepared()") },
            "the stream must start"
        )
        let evaluations = await engine.startupReleaseEvaluations
        await engine.shutdown()

        // One evaluation per chunk arrival plus one per sleep hop keeps this well below a
        // polling loop, while allowing for scheduling noise.
        #expect(evaluations < 200, "the release was evaluated \(evaluations) times — the wait is polling")
    }

    /// Later chunks must not replace a pending release timer when the earliest candidate is unchanged.
    @Test("later startup chunks keep the existing release timer")
    func laterChunksKeepExistingReleaseTimer() async throws {
        let time = VirtualStartupClock()
        defer { Task { await time.releaseSleeps() } }
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))

        let firstTimestamp: Int64 = 1_000_000
        await engine.commands.enqueue(.chunk(Data(repeating: 0x01, count: 100), ts: firstTimestamp))
        #expect(
            await waitUntil(timeout: audioProcessingBudget) { await engine.startupReleaseTimerArms == 1 },
            "the first chunk arms its release timer before later chunks arrive"
        )

        let laterChunkCount = 32
        for index in 0 ..< laterChunkCount {
            await engine.commands.enqueue(
                .chunk(
                    Data(repeating: UInt8(index + 2), count: 100),
                    ts: firstTimestamp + Int64(index + 1) * 100_000
                )
            )
        }
        let expectedChunkCount = laterChunkCount + 1
        #expect(
            await waitUntil(timeout: audioProcessingBudget) { await engine.appliedCommandKinds().count(where: { $0 == .chunk }) == expectedChunkCount
            },
            "the later chunks must be processed before checking release timer churn"
        )
        #expect(await engine.startupReleaseTimerArms == 1)
        let callsBeforeRelease = await output.recordedCalls
        #expect(!callsBeforeRelease.contains("startPrepared()"))
        await time.releaseSleeps()

        #expect(
            await time.waitUntil(advancingTo: firstTimestamp) { await output.recordedCalls.contains("startPrepared()") },
            "the original release timer must still produce one startup commit"
        )
        let commits = await engine.startupReleaseCommits
        let calls = await output.recordedCalls
        await engine.shutdown()

        #expect(commits == 1)
        #expect(calls.count(where: { $0 == "startPrepared()" }) == 1)
    }

    /// And the yield loop must genuinely wait for an imminent instant. Returning early is what
    /// a sleep does, and what leaves the release outside the tolerance.
    @Test("the yield loop waits for an imminent release instant")
    func yieldLoopWaitsForImminentInstant() async {
        // Inside the spin window, so the loop engages rather than declining.
        let target = MonotonicClock.absoluteMicroseconds() + AudioEngine.startupSpinThresholdUs / 4

        await AudioEngine.yieldUntilReleaseInstant(target)

        #expect(MonotonicClock.absoluteMicroseconds() >= target, "returned before the release instant")
    }

    /// A legitimately distant schedule (servers pre-buffer tens of seconds) is not an
    /// error: it sleeps one interval and re-checks, rather than being truncated to play
    /// early or rejected outright.
    @Test("a distant release sleeps one interval and re-checks")
    func distantReleaseSleepsOneInterval() {
        let nowUs: Int64 = 1_700_000_000_000_000
        let twentyFiveSecondsUs: Int64 = 25_000_000
        let releaseTime = nowUs + twentyFiveSecondsUs

        #expect(
            AudioEngine.startupWaitMicroseconds(releaseTimeUs: releaseTime, nowUs: nowUs)
                == AudioEngine.startupRecheckIntervalUs
        )
    }

    /// The all-stale branch deliberately arms no timer because advancing the clock cannot
    /// make stale chunks viable. A newly arrived chunk re-enters startup evaluation and can
    /// provide the first viable release point.
    @Test("a stream whose first chunks are stale still starts when a viable chunk arrives")
    func staleFirstChunksDoNotStallStartup() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        await time.releaseSleeps()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))

        // Past-dated on arrival, so every one is beyond the lateness tolerance.
        let staleCount = 3
        for index in 0 ..< staleCount {
            await engine.commands.enqueue(
                .chunk(Data(repeating: UInt8(index), count: 100), ts: -1_000_000 + Int64(index) * 20_000)
            )
        }

        // Wait until the engine has applied them so the next assertion observes processing,
        // not merely a delayed command queue.
        #expect(
            await waitUntil(timeout: audioProcessingBudget) { await engine.appliedCommandKinds().count(where: { $0 == .chunk }) == staleCount },
            "the stale chunks should have reached the engine"
        )
        #expect(
            await !output.recordedCalls.contains("startPrepared()"),
            "no buffered chunk is viable, so output must not have started"
        )

        // A viable, future-dated chunk arrives; appending it re-enters startup evaluation.
        let viableTimestamp: Int64 = 1_500_000
        await engine.commands.enqueue(.chunk(Data(repeating: 0xAA, count: 100), ts: viableTimestamp))

        #expect(
            await time.waitUntil(advancingTo: viableTimestamp) { await output.recordedCalls.contains("startPrepared()") },
            "the newly arrived viable chunk must start the stream"
        )
        await engine.shutdown()
    }

    /// With no self-wake in the all-stale branch, the coordinator parks after the stale
    /// chunks drain instead of re-scanning identical data; a new arrival re-enters it.
    @Test("an all-stale startup buffer parks without self-woken re-evaluation")
    func allStaleBufferParksWithoutSelfWake() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        await time.releaseSleeps()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))

        let staleCount = 3
        for index in 0 ..< staleCount {
            await engine.commands.enqueue(
                .chunk(Data(repeating: UInt8(index), count: 100), ts: -1_000_000 + Int64(index) * 20_000)
            )
        }
        #expect(
            await waitUntil(timeout: audioProcessingBudget) { await engine.appliedCommandKinds().count(where: { $0 == .chunk }) == staleCount },
            "the stale chunks should have reached the engine"
        )
        #expect(await !output.recordedCalls.contains("startPrepared()"), "nothing is viable yet")

        // Without parking, the self-signal would keep burning evaluations on the same
        // buffer; a tight spread here means the coordinator went back to waiting.
        let afterDrain = await engine.startupReleaseEvaluations
        try? await Task.sleep(for: .milliseconds(100))
        let afterQuiet = await engine.startupReleaseEvaluations
        #expect(
            afterQuiet - afterDrain <= staleCount,
            "the all-stale buffer kept re-evaluating (\(afterDrain) -> \(afterQuiet))"
        )

        // A single viable chunk arrival must restart the stalled release.
        let viableTimestamp: Int64 = 1_500_000
        await engine.commands.enqueue(.chunk(Data(repeating: 0xAA, count: 100), ts: viableTimestamp))
        #expect(
            await time.waitUntil(advancingTo: viableTimestamp) { await engine.startupReleaseCommits == 1 },
            "a fresh viable chunk must commit a release"
        )
        await engine.shutdown()
    }

    @Test("startup release remains single-flight while a release timer probe is suspended")
    func startupReleaseRemainsSingleFlightWhileReleaseTimerProbeIsSuspended() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupMinBufferMs: 200,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        await time.releaseSleeps()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))

        // Second arrival lands while the release timer task is suspended in the device-live probe;
        // without the deferred mailbox the stale snapshot drops or duplicates one timestamp.
        let firstTimestamp: Int64 = 1_000_000
        let secondTimestamp: Int64 = 1_100_000
        await output.blockNextOutputDeviceProbe()
        await engine.commands.enqueue(.chunk(Data(repeating: 0x01, count: 100), ts: firstTimestamp))
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.outputDeviceProbeCount >= 1 })
        await engine.commands.enqueue(.chunk(Data(repeating: 0x02, count: 100), ts: secondTimestamp))
        #expect(
            await waitUntil(timeout: audioProcessingBudget) { await engine.appliedCommandKinds().count(where: { $0 == .chunk }) == 2 },
            "the second chunk must be applied while the release probe is suspended"
        )
        await output.releaseBlockedOutputDeviceProbe()

        #expect(await time.waitUntil(advancingTo: firstTimestamp) { await output.recordedCalls.contains("startPrepared()") })
        #expect(
            await waitUntil(timeout: audioProcessingBudget) {
                let played = await output.playedPCMTimestamps
                let scheduled = await scheduler.queuedChunks.map(\.originalTimestamp)
                return played.count + scheduled.count == 2
            },
            "both chunks must be accounted for in output or deferred scheduling"
        )
        let calls = await output.recordedCalls
        let playedTimestamps = await output.playedPCMTimestamps
        let scheduledTimestamps = await scheduler.queuedChunks.map(\.originalTimestamp)
        let commits = await engine.startupReleaseCommits
        await engine.shutdown()

        #expect(calls.count(where: { $0 == "startPrepared()" }) == 1)
        #expect(commits == 1)
        #expect((playedTimestamps + scheduledTimestamps).sorted() == [firstTimestamp, secondTimestamp])
    }

    @Test("chunks arriving during PCM priming are scheduled after the startup commit")
    func chunksDuringPCMPrimingAreDeferredUntilAfterCommit() async throws {
        let startupNow = MonotonicClock.absoluteMicroseconds()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: startupNow)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupMinBufferMs: 200,
            startupNow: { startupNow }
        )
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        let firstTimestamp: Int64 = 0
        let deferredTimestamp: Int64 = 300_000
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        await output.blockNextPCM()
        defer {
            // Release the non-cancellable spy continuation before fallback shutdown, even when
            // an expectation fails while the startup coordinator is parked in PCM priming.
            Task {
                await output.releaseBlockedPCM()
                await engine.shutdown()
            }
        }
        await engine.commands.enqueue(.chunk(Data(repeating: 0x01, count: 100), ts: firstTimestamp))
        #expect(await waitUntil { await output.playedPCMTimestamps.contains(firstTimestamp) })

        await engine.commands.enqueue(.chunk(Data(repeating: 0x02, count: 100), ts: deferredTimestamp))
        #expect(await waitUntil { await engine.appliedCommandKinds().count(where: { $0 == .chunk }) == 2 })
        #expect(await !output.recordedCalls.contains("startPrepared()"))
        #expect(
            await scheduler.stats.received == 0,
            "the deferred chunk must not reach the scheduler before startup commit"
        )
        await output.releaseBlockedPCM()

        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.recordedCalls.contains("startPrepared()") })
        #expect(await waitUntil(timeout: audioProcessingBudget) { await scheduler.stats.received == 1 })
        let calls = await output.recordedCalls
        let timestamps = await output.playedPCMTimestamps
        let commits = await engine.startupReleaseCommits
        await engine.shutdown()

        let startIndex = try #require(calls.firstIndex(of: "startPrepared()"))
        #expect(timestamps == [firstTimestamp])
        #expect(calls[..<startIndex].filter { $0.hasPrefix("playPCM(") }.count == 1)
        #expect(commits == 1)
    }

    /// The prepared old-format output commits once; new PCM crosses the ordered
    /// format boundary without replacing the startup release.
    @Test("startup commits its prepared output once before applying the new format")
    func formatChangeDuringStartupCommitsPreparedOutputOnce() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        await time.releaseSleeps()
        let oldFormat = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 44_100, bitDepth: 16)
        let newFormat = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()

        await engine.commands.enqueue(.streamStart(oldFormat, codecHeader: nil))
        await output.blockNextOutputDeviceProbe()
        let firstTimestamp: Int64 = 1_000_000
        await engine.commands.enqueue(.chunk(Data(repeating: 0x01, count: 100), ts: firstTimestamp))
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.outputDeviceProbeCount == 1 })

        // The old release is suspended in the device probe when the format change lands.
        await engine.commands.enqueue(.formatChange(newFormat, codecHeader: nil))
        #expect(await waitUntil(timeout: audioProcessingBudget) { await engine.appliedCommandKinds().last == .formatChange })
        await output.releaseBlockedOutputDeviceProbe()

        for index in 0 ..< 8 {
            await engine.commands.enqueue(
                .chunk(Data(repeating: UInt8(index), count: 100), ts: 1_500_000 + Int64(index) * 100_000)
            )
        }
        let report = await awaitFirstReport(from: engine, advancing: time, to: firstTimestamp) { report in
            if case .started = report {
                return true
            }
            if case .startFailed = report {
                return true
            }
            return false
        }
        #expect(await waitUntil(timeout: audioProcessingBudget) { await scheduler.stats.received == 8 })
        for index in 0 ..< 8 {
            time.advance(to: 1_500_000 + Int64(index) * 100_000)
            await scheduler.checkQueue()
        }
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.recordedCalls.contains("switchHardwareFormat(pcm)") })
        let applied = await awaitFirstReport(from: engine, timeoutMs: audioProcessingBudgetMilliseconds) {
            if case .formatApplied = $0 {
                return true
            }
            return false
        }
        if case let .formatApplied(format, _) = applied {
            #expect(format == newFormat)
        } else {
            #expect(Bool(false), "the new format reaches its render boundary")
        }
        let commits = await engine.startupReleaseCommits
        await engine.shutdown()

        guard case let .started(format, _) = report else {
            #expect(Bool(false), "the stream must start, got \(String(describing: report))")
            return
        }
        #expect(format == oldFormat, "startup commits its prepared format before the ordered format boundary")
        #expect(commits == 1, "an active-stream format change preserves the single startup release")
    }

    @Test("stream end invalidates a suspended startup release")
    func streamEndInvalidatesSuspendedStartupRelease() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        await time.releaseSleeps()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        await output.blockNextOutputDeviceProbe()
        await engine.commands.enqueue(.chunk(Data(repeating: 0x01, count: 100), ts: 1_000_000))
        #expect(await waitUntil { await output.outputDeviceProbeCount == 1 })
        engine.commands.enqueue(.streamEnd(roles: ["player"]))
        #expect(await waitUntil { await engine.appliedCommandKinds().last == .streamEnd })
        await output.releaseBlockedOutputDeviceProbe()
        try? await Task.sleep(for: .milliseconds(100))

        let commits = await engine.startupReleaseCommits
        let calls = await output.recordedCalls
        await engine.shutdown()

        #expect(commits == 0)
        #expect(!calls.contains("startPrepared()"))
    }

    @Test("shutdown invalidates a suspended startup release")
    func shutdownInvalidatesSuspendedStartupRelease() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        await time.releaseSleeps()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        await output.blockNextOutputDeviceProbe()
        await engine.commands.enqueue(.chunk(Data(repeating: 0x01, count: 100), ts: 1_000_000))
        #expect(await waitUntil { await output.outputDeviceProbeCount == 1 })
        let shutdown = Task { await engine.shutdown() }
        await output.releaseBlockedOutputDeviceProbe()
        await shutdown.value

        let commits = await engine.startupReleaseCommits
        let calls = await output.recordedCalls
        #expect(commits == 0)
        #expect(!calls.contains("startPrepared()"))
    }

    @Test("startup buffering primes PCM before starting prepared output")
    func startupBufferingPrimesBeforeStartingOutput() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        await time.releaseSleeps()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        let firstTimestamp: Int64 = 500_000
        for index in 0 ..< 8 {
            await engine.commands.enqueue(.chunk(Data(repeating: UInt8(index), count: 100), ts: firstTimestamp + Int64(index) * 100_000))
        }
        #expect(await time.waitUntil(advancingTo: firstTimestamp) { await output.recordedCalls.contains("startPrepared()") })

        let calls = await output.recordedCalls
        await engine.shutdown()
        let prepare = try #require(calls.firstIndex { $0.hasPrefix("prepare(") })
        let play = try #require(calls.firstIndex { $0.hasPrefix("playPCM(") })
        let start = try #require(calls.firstIndex(of: "startPrepared()"))
        // The pre-fill inside startPrepared() reads the ring, so PCM must already be in it:
        // priming after the start is silence, and the corrector has to insert its way out.
        #expect(prepare < play && play < start)
    }

    /// End-to-end counterpart to `startupReleasesOnFirstChunkPlayTime`: a stream whose
    /// entire content is shorter than the requested min-buffer must still play.
    @Test("a stream shorter than min-buffer still starts")
    func shortStreamStarts() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        // Injected engines default this to 0, which would make the min-buffer irrelevant.
        let minBufferMs = 200
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupMinBufferMs: minBufferMs,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()

        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        // The lead leaves time for output latency and scheduling before the engine evaluates
        // the chunks, so this test exercises startup buffering rather than a late join.
        let leadUs: Int64 = 1_500_000
        for index in 0 ..< 3 {
            await engine.commands.enqueue(
                .chunk(Data(repeating: UInt8(index), count: 100), ts: leadUs + Int64(index) * 20_000)
            )
        }
        try #require(await waitUntil(timeout: audioProcessingBudget) {
            let chunks = await engine.appliedCommandKinds().filter { $0 == .chunk }.count
            let arms = await engine.startupReleaseTimerArms
            return chunks == 3 && arms == 1
        })
        #expect(await output.recordedCalls.contains("startPrepared()") == false)
        await time.releaseSleeps()

        let report = await awaitFirstReport(from: engine, advancing: time, to: leadUs) { report in
            if case .started = report {
                return true
            }
            if case .startFailed = report {
                return true
            }
            return false
        }
        let calls = await output.recordedCalls
        let evaluations = await engine.startupReleaseEvaluations
        let arms = await engine.startupReleaseTimerArms
        await engine.shutdown()

        guard case .started = report else {
            let diagnostic = "report=\(String(describing: report)) calls=\(calls)"
                + " evaluations=\(evaluations) arms=\(arms) virtualElapsed=\(time.now() - time.anchor)"
            #expect(Bool(false), "a short stream must eventually start: \(diagnostic)")
            return
        }
        #expect(
            calls.contains("startPrepared()"),
            "the prepared output must be started"
        )
        #expect(
            calls.contains { $0.hasPrefix("playPCM(") },
            "the buffered chunks must be primed into the ring, not discarded"
        )
    }

    @Test("device-live timeout reports its generation and permits a fresh start")
    func deviceLiveTimeoutRecovers() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        await output.blockNextOutputDeviceProbe()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output, scheduler: scheduler, clock: clock,
            enableStartupBuffering: true, startupNow: time.now, startupSleep: time.sleep,
            deviceLiveSleep: time.deviceLiveSleep
        )
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        let pendingGeneration: UInt64 = 42
        let chunkCount = 8
        let chunkBytes = 100
        let chunkSpacingUs: Int64 = 100_000
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil, startGeneration: pendingGeneration))
        for index in 0 ..< chunkCount {
            await engine.commands.enqueue(.chunk(Data(repeating: UInt8(index), count: chunkBytes), ts: Int64(index) * chunkSpacingUs))
        }
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.outputDeviceProbeCount > 0 })
        await time.expireDeviceLiveTimeout()
        let terminal = await awaitFirstReport(from: engine, timeoutMs: audioProcessingBudgetMilliseconds) {
            if case .startFailed = $0 {
                return true
            }
            if case .started = $0 {
                return true
            }
            return false
        }
        let calls = await output.recordedCalls
        #expect(calls.contains("stop()"))
        #expect(!calls.contains("startPrepared()"))
        guard case let .startFailed(reason, generation) = terminal else {
            await engine.shutdown()
            #expect(Bool(false), "device-live timeout must report failure before started")
            return
        }
        #expect(generation == pendingGeneration)
        #expect(reason.lowercased().contains("device-live timeout"))
        let freshGeneration = pendingGeneration + 1
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil, startGeneration: freshGeneration))
        let freshTimestamp = time.now() - time.anchor
        for index in 0 ..< chunkCount {
            await engine.commands.enqueue(.chunk(
                Data(repeating: UInt8(index), count: chunkBytes),
                ts: freshTimestamp + Int64(index) * chunkSpacingUs
            ))
        }
        await time.releaseSleeps()
        let recovered = await awaitFirstReport(from: engine, timeoutMs: audioProcessingBudgetMilliseconds) {
            if case .started = $0 {
                return true
            }
            if case .startFailed = $0 {
                return true
            }
            return false
        }
        await engine.shutdown()
        guard case let .started(_, generation) = recovered else {
            #expect(Bool(false), "fresh stream must recover after timeout")
            return
        }
        #expect(generation == freshGeneration)
    }

    @Test("expired device-live cleanup preserves a replacement stream")
    func staleDeviceLiveCleanupPreservesReplacement() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        await output.blockNextOutputDeviceProbe()
        await output.blockNextStop()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output, scheduler: scheduler, clock: clock,
            enableStartupBuffering: true, startupNow: time.now, startupSleep: time.sleep,
            deviceLiveSleep: time.deviceLiveSleep
        )
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        let retiredGeneration: UInt64 = 42
        let freshGeneration = retiredGeneration + 1
        let chunkBytes = 100
        let chunkSpacingUs: Int64 = 100_000
        let chunkCount = 8
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil, startGeneration: retiredGeneration))
        await engine.commands.enqueue(.chunk(Data(repeating: 0, count: chunkBytes), ts: 0))
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.outputDeviceProbeCount > 0 })
        await time.expireDeviceLiveTimeout()
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.recordedCalls.contains("stop()") })
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil, startGeneration: freshGeneration))
        let freshTimestamp = time.now() - time.anchor
        for index in 0 ..< chunkCount {
            await engine.commands.enqueue(.chunk(
                Data(repeating: UInt8(index), count: chunkBytes),
                ts: freshTimestamp + Int64(index) * chunkSpacingUs
            ))
        }
        #expect(await waitUntil(timeout: audioProcessingBudget) { await engine.appliedCommandKinds().count(where: { $0 == .chunk }) == chunkCount + 1
        })
        await output.releaseBlockedStop()
        await time.releaseSleeps()
        let terminal = await awaitFirstReport(from: engine, timeoutMs: audioProcessingBudgetMilliseconds) {
            if case .started = $0 {
                return true
            }
            if case .startFailed = $0 {
                return true
            }
            return false
        }
        guard case let .started(_, generation) = terminal else {
            await engine.shutdown()
            #expect(Bool(false), "stale cleanup must not emit failure before replacement starts")
            return
        }
        #expect(generation == freshGeneration)
        let probesBeforeChunk = await output.outputDeviceProbeCount
        let playsBeforeChunk = await output.playedPCMData.count
        time.advance(to: freshTimestamp + Int64(chunkCount) * chunkSpacingUs)
        await engine.commands.enqueue(.chunk(Data(repeating: 0, count: chunkBytes), ts: freshTimestamp + Int64(chunkCount) * chunkSpacingUs))
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.playedPCMData.count > playsBeforeChunk })
        #expect(await output.outputDeviceProbeCount == probesBeforeChunk, "started replacement must not re-enter startup")
        await engine.shutdown()
        for await report in engine.reports {
            if case let .startFailed(_, generation) = report {
                #expect(generation != freshGeneration)
            }
        }
    }

    @Test("device-live probe just inside the bound starts without failure")
    func deviceLiveProbeInsideBound() async throws {
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        await output.blockNextOutputDeviceProbe()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output, scheduler: scheduler, clock: clock,
            enableStartupBuffering: true, startupNow: time.now, startupSleep: time.sleep,
            deviceLiveSleep: time.deviceLiveSleep
        )
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        let timeout = AudioEngine.outputDeviceLiveTimeout.components
        let timeoutUs = timeout.seconds * 1_000_000 + timeout.attoseconds / 1_000_000_000_000
        let insideBoundUs = timeoutUs - AudioEngine.startupSpinThresholdUs
        let chunkBytes = 100
        await engine.start()
        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        await engine.commands.enqueue(.chunk(Data(repeating: 0, count: chunkBytes), ts: insideBoundUs))
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.outputDeviceProbeCount > 0 })
        time.advance(to: insideBoundUs)
        await output.releaseBlockedOutputDeviceProbe()
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.recordedCalls.contains { $0.hasPrefix("playPCM(") } })
        await time.expireDeviceLiveTimeout()
        await time.releaseSleeps()
        let terminal = await awaitFirstReport(from: engine, timeoutMs: audioProcessingBudgetMilliseconds) {
            if case .started = $0 {
                return true
            }
            if case .startFailed = $0 {
                return true
            }
            return false
        }
        await engine.shutdown()
        guard case .started = terminal else {
            #expect(Bool(false), "probe inside the timeout must start, not fail")
            return
        }
    }

    @Test("startup buffering does not report started if prepared output fails")
    func startupBufferingDoesNotReportStartedWhenPreparedOutputFails() async throws {
        struct TestError: Error {}
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        await output.setForcedStartPreparedThrow(TestError())
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        await time.releaseSleeps()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()

        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        let firstTimestamp: Int64 = 500_000
        for index in 0 ..< 8 {
            await engine.commands.enqueue(.chunk(Data(repeating: UInt8(index), count: 100), ts: firstTimestamp + Int64(index) * 100_000))
        }
        let firstTerminalReport = await awaitFirstReport(from: engine, advancing: time, to: firstTimestamp) { report in
            if case .started = report {
                return true
            }
            if case .startFailed = report {
                return true
            }
            return false
        }
        let callsBeforeShutdown = await output.recordedCalls
        await engine.shutdown()

        guard case .startFailed = firstTerminalReport else {
            #expect(Bool(false), "prepared-start failure must surface before any .started report")
            return
        }
        #expect(
            callsBeforeShutdown.contains("stop()"),
            "prepared-start failure must tear down the prepared output before shutdown cleanup"
        )
    }

    @Test("startup buffering does not report started if priming PCM fails")
    func startupBufferingDoesNotReportStartedWhenPrimingPCMFails() async throws {
        struct TestError: Error {}
        let time = VirtualStartupClock()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        await output.setForcedPlayPCMThrow(TestError())
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        await time.releaseSleeps()
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()

        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        let firstTimestamp: Int64 = 500_000
        for index in 0 ..< 8 {
            await engine.commands.enqueue(.chunk(Data(repeating: UInt8(index), count: 100), ts: firstTimestamp + Int64(index) * 100_000))
        }
        let firstTerminalReport = await awaitFirstReport(from: engine, advancing: time, to: firstTimestamp) { report in
            if case .started = report {
                return true
            }
            if case .startFailed = report {
                return true
            }
            return false
        }
        let callsBeforeShutdown = await output.recordedCalls
        await engine.shutdown()

        guard case .startFailed = firstTerminalReport else {
            #expect(Bool(false), "priming failure must surface before any .started report")
            return
        }
        #expect(
            callsBeforeShutdown.contains("stop()"),
            "priming failure must tear down the prepared output before shutdown cleanup"
        )
    }

    @Test("repeated stream start uses prepared startup buffering")
    func repeatedStreamStartUsesPreparedStartupBuffering() async throws {
        let startupNow = MonotonicClock.absoluteMicroseconds()
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: startupNow)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock)
        let engine = AudioEngine(output: output, scheduler: scheduler, clock: clock, enableStartupBuffering: true, startupNow: { startupNow })
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()

        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        for index in 0 ..< 8 {
            await engine.commands.enqueue(.chunk(Data(repeating: UInt8(index), count: 100), ts: Int64(index) * 100_000))
        }
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.recordedCalls.contains("startPrepared()") })

        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        for index in 0 ..< 8 {
            await engine.commands.enqueue(.chunk(Data(repeating: UInt8(index), count: 100), ts: Int64(index) * 100_000))
        }
        #expect(await waitUntil(timeout: audioProcessingBudget) { await output.recordedCalls.count(where: { $0 == "startPrepared()" }) == 2 })

        let calls = await output.recordedCalls
        await engine.shutdown()
        #expect(!calls.contains { $0.hasPrefix("start(") }, "prepared startup path must not fall back to direct start")
    }

    @Test("stream clear during startup buffering discards pre-clear chunks and re-primes")
    func streamClearDuringStartupBufferingReprimesWithPostClearChunks() async throws {
        let time = VirtualStartupClock()
        defer { Task { await time.releaseSleeps() } }
        let clock = StubClock(anchorToNow: true, absoluteAnchorMicroseconds: time.anchor)
        let output = SpyAudioOutput()
        let scheduler = AudioScheduler(clockSync: clock, now: time.now)
        let engine = AudioEngine(
            output: output,
            scheduler: scheduler,
            clock: clock,
            enableStartupBuffering: true,
            startupNow: time.now,
            startupSleep: time.sleep
        )
        let format = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        await engine.start()

        await engine.commands.enqueue(.streamStart(format, codecHeader: nil))
        await engine.commands.enqueue(.chunk(Data(repeating: 0xAA, count: 100), ts: 500_000))
        engine.commands.enqueue(.streamClear(roles: ["player"]))
        let postClearTimestamp: Int64 = 900_000
        for index in 0 ..< 8 {
            await engine.commands.enqueue(.chunk(Data(repeating: UInt8(index), count: 100), ts: postClearTimestamp + Int64(index) * 100_000))
        }
        #expect(await waitUntil(timeout: audioProcessingBudget) { await engine.appliedCommandKinds().count(where: { $0 == .chunk }) == 9 })
        await time.releaseSleeps()
        #expect(await time.waitUntil(advancingTo: postClearTimestamp) { await output.recordedCalls.contains("startPrepared()") })

        let calls = await output.recordedCalls
        await engine.shutdown()
        let clear = try #require(calls.firstIndex(of: "clearBuffer()"))
        let firstPlay = try #require(calls.firstIndex { $0.hasPrefix("playPCM(") })
        let start = try #require(calls.firstIndex(of: "startPrepared()"))
        #expect(clear < firstPlay && firstPlay < start)
    }

    /// Wait (up to `timeoutMs`) for the first report matching `predicate`, consuming
    /// the engine's single-consumer report stream. Returns nil on timeout.
    private func awaitFirstReport(
        from engine: AudioEngine,
        timeoutMs: Int,
        where predicate: @escaping @Sendable (EngineReport) -> Bool
    ) async -> EngineReport? {
        let result = await outcomeOfUnstructuredOperation(
            timeout: .milliseconds(timeoutMs),
            onTimeout: { await engine.shutdown() },
            operation: { () async -> EngineReport? in
                for await report in engine.reports where predicate(report) {
                    return report
                }
                return nil
            }
        )
        return try? result?.get()
    }

    /// Wait for the first report matching `predicate` while virtual time walks to `timestamp`.
    /// Shuts the engine down and returns nil when the walk stalls or ends without a match.
    private func awaitFirstReport(
        from engine: AudioEngine,
        advancing time: VirtualStartupClock,
        to timestamp: Int64,
        where predicate: @escaping @Sendable (EngineReport) -> Bool
    ) async -> EngineReport? {
        let observation = TestBox<DeadlineObservation<EngineReport?>>(.timedOut)
        let consumer = Task {
            for await report in engine.reports where predicate(report) {
                await observation.set(.completed(report))
                return
            }
            await observation.set(.completed(nil))
        }
        _ = await time.waitUntil(advancingTo: timestamp) {
            if case .completed = await observation.value {
                return true
            }
            return false
        }
        guard case let .completed(report) = await observation.value else {
            consumer.cancel()
            await engine.shutdown()
            return nil
        }
        return report
    }
}

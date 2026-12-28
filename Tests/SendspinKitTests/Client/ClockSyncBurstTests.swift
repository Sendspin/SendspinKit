import Foundation
@testable import SendspinKit
import Testing

struct ClockSyncBurstTests {
    private func requests(_ server: MockNoiseServer) async -> [Int64] {
        await server.sentTextMessages.compactMap { data in
            guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  message["type"] as? String == ClientTimeMessage.typeString,
                  let payload = message["payload"] as? [String: Any],
                  let transmitted = payload["client_transmitted"] as? Int64 else { return nil }
            return transmitted
        }
    }

    private func waitForRequests(_ count: Int, server: MockNoiseServer) async -> [Int64] {
        for _ in 0 ..< 10_000 {
            let values = await requests(server)
            if values.count >= count {
                return values
            }
            await Task.yield()
        }
        Issue.record("Clock requests did not reach \(count)")
        return await requests(server)
    }

    @Test
    func burstFeedsOnlyBestPositiveSampleWithOwnT4() async throws {
        let time = ManualClockSyncTime()
        let clock = ClockSynchronizer()
        let fixture = try await makeEstablishedConnection(
            clock: clock, clockSyncNow: { time.now }, clockSyncSleep: { try await time.sleep(until: $0) }
        )
        for index in 0 ..< ClockSyncBurstStateMachine.requestCount {
            let sent = await waitForRequests(index + 1, server: fixture.server)
            let transmitted = try #require(sent.last)
            #expect(sent.count == index + 1)
            #expect(await clock.totalSamplesAccepted == 0)
            let delay: Int64 = index == 2 ? 2 : 20
            time.advance(to: transmitted + delay)
            await fixture.connection.handleServerTime(
                ServerTimeMessage(payload: ServerTimePayload(
                    clientTransmitted: transmitted, serverReceived: transmitted + 100,
                    serverTransmitted: transmitted + 100
                )), clientReceived: time.now
            )
            // A duplicate with an apparently better error must not replace the candidate.
            await fixture.connection.handleServerTime(
                ServerTimeMessage(payload: ServerTimePayload(
                    clientTransmitted: transmitted, serverReceived: transmitted + 1,
                    serverTransmitted: transmitted + 1
                )), clientReceived: transmitted + 1
            )
        }
        for _ in 0 ..< 10_000 {
            if await clock.totalSamplesAccepted == 1 {
                break
            }
            await Task.yield()
        }
        let snapshot = try #require(await clock.diagnosticSnapshot())
        #expect(snapshot.sampleCount == 1)
        #expect(snapshot.offset == 99)
        #expect(snapshot.estimatedError == 0.5)
        #expect(await requests(fixture.server).count == ClockSyncBurstStateMachine.requestCount)
        await fixture.connection.shutdown()
        #expect(time.waiterCount == 0)
    }

    @Test
    func immediateReplyBeforeSendCompletionPreservesExactCount() async throws {
        let time = ManualClockSyncTime()
        let transport = MockTransport()
        let clock = ClockSynchronizer()
        let fixture = try await makeEstablishedConnection(
            transport: transport, clock: clock,
            clockSyncNow: { time.now }, clockSyncSleep: { try await time.sleep(until: $0) },
            startConnection: false
        )
        let connection = fixture.connection
        let server = fixture.server
        await transport.holdNextOutboundCompletion()
        await connection.start()
        for index in 0 ..< ClockSyncBurstStateMachine.requestCount {
            let sent = await waitForRequests(index + 1, server: server)
            let transmitted = try #require(sent.last)
            if index == 0 {
                try #require(await waitUntil { await transport.isOutboundCompletionHeld })
                #expect(await connection.clockBurst.sentCount == 0)
            }
            time.advance(to: transmitted + 2)
            let reply = ServerTimeMessage(payload: ServerTimePayload(
                clientTransmitted: transmitted, serverReceived: transmitted + 1, serverTransmitted: transmitted + 1
            ))
            var plaintext = Data([NoiseFrameType.json])
            try plaintext.append(JSONEncoder().encode(reply))
            try await server.sendEncrypted(plaintext, receivedAt: [PresentationInstant(
                rawMicroseconds: time.now + MonotonicClock.epochAnchorMicroseconds
            )])
            try #require(await waitUntil { await connection.clockBurst.pendingT1 != transmitted })
            if index == 0 {
                #expect(await requests(server).count == 1)
                #expect(await connection.clockBurst.sentCount == 0)
                await transport.releaseOutboundCompletion()
            }
        }
        try #require(await waitUntil { await clock.totalSamplesAccepted == 1 })
        #expect(await requests(server).count == ClockSyncBurstStateMachine.requestCount)
        #expect(await transport.isOutboundCompletionHeld == false)
        await connection.shutdown()
        #expect(time.waiterCount == 0)
        #expect(await connection.outboundWaiters.isEmpty)
    }

    @Test
    func discardedBurstIgnoresHeldSendCompletion() async throws {
        let time = ManualClockSyncTime()
        let transport = MockTransport()
        let clock = ClockSynchronizer()
        let fixture = try await makeEstablishedConnection(
            transport: transport, clock: clock,
            clockSyncNow: { time.now }, clockSyncSleep: { try await time.sleep(until: $0) },
            startConnection: false
        )
        await transport.holdNextOutboundCompletion()
        await fixture.connection.start()
        let first = try #require(await waitForRequests(1, server: fixture.server).first)
        try #require(await waitUntil { await transport.isOutboundCompletionHeld })
        try await sendReply(first, received: first + ClockSyncBurstStateMachine.replyTimeout, server: fixture.server)
        try #require(await waitUntil { await fixture.connection.clockBurst.pendingT1 == nil })
        await transport.releaseOutboundCompletion()
        try #require(await waitUntil { await fixture.connection.outboundInFlight == false })
        #expect(await fixture.connection.clockBurst.sentCount == 0)
        #expect(await fixture.connection.clockBurst.nextStart == first + ClockSyncBurstStateMachine.startInterval)
        #expect(await clock.totalSamplesAccepted == 0)
        time.advance(to: first + ClockSyncBurstStateMachine.startInterval)
        for index in 0 ..< ClockSyncBurstStateMachine.requestCount {
            let transmitted = try #require(await waitForRequests(index + 2, server: fixture.server).last)
            #expect(await clock.totalSamplesAccepted == 0)
            time.advance(to: transmitted + 2)
            try await sendReply(transmitted, received: time.now, server: fixture.server)
            try #require(await waitUntil { await fixture.connection.clockBurst.pendingT1 != transmitted })
        }
        try #require(await waitUntil { await clock.totalSamplesAccepted == 1 })
        #expect(await requests(fixture.server).count == ClockSyncBurstStateMachine.requestCount + 1)
        await fixture.connection.shutdown()
        #expect(time.waiterCount == 0)
        #expect(await fixture.connection.outboundWaiters.isEmpty)
    }

    @Test
    func invalidRepliesAndFullWidthEchoMatching() {
        var burst = ClockSyncBurstStateMachine()
        for index in 0 ..< ClockSyncBurstStateMachine.requestCount {
            let transmitted = Int64(index + 1) * 1_000
            #expect(burst.beginRequest(now: transmitted) == transmitted)
            burst.sentCountAfterSuccessfulSend()
            let wrong = transmitted + (1 << 32)
            let wrongMatched = burst.receive(ServerTimeMessage(payload: ServerTimePayload(
                clientTransmitted: wrong, serverReceived: wrong, serverTransmitted: wrong
            )), clientReceived: transmitted + 2)
            #expect(!wrongMatched)
            #expect(burst.pendingT1 == transmitted)
            let matched = burst.receive(ServerTimeMessage(payload: ServerTimePayload(
                clientTransmitted: transmitted, serverReceived: transmitted, serverTransmitted: transmitted + 10
            )), clientReceived: transmitted + 2)
            #expect(matched)
        }
        #expect(burst.isComplete)
        #expect(burst.complete() == nil)
        #expect(burst.nextStart == 1_000 + ClockSyncBurstStateMachine.startInterval)
        burst.reset()
        #expect(burst.beginRequest(now: 8_000) == nil)
        #expect(burst.beginRequest(now: 8_001) == 8_001)
    }

    @Test(arguments: [0, 1, 2])
    func fifoWaitingStampsAfterReleaseAndRetirementIsSafe(_ mode: Int) async throws {
        let time = ManualClockSyncTime()
        let fixture = try await makeEstablishedConnection(
            clockSyncNow: { time.now }, clockSyncSleep: { try await time.sleep(until: $0) }
        )
        let connection = fixture.connection
        let transport = fixture.transport
        let first = try #require(await waitForRequests(1, server: fixture.server).first)
        await transport.parkNextOutboundFrame()
        let writer = Task { try await connection.sendWrapped(ClientTimeMessage(payload: ClientTimePayload(clientTransmitted: -1))) }
        try #require(await waitUntil { await transport.isOutboundFrameParked })
        time.advance(to: first + 2)
        await connection.handleServerTime(
            ServerTimeMessage(payload: ServerTimePayload(clientTransmitted: first, serverReceived: first + 1, serverTransmitted: first + 1)),
            clientReceived: first + 2
        )
        try #require(await waitUntil { await connection.outboundWaiters.count == 1 })
        #expect(await connection.clockBurst.pendingT1 == nil)
        time.advance(to: time.now + 20_000_000)
        if mode == 1 {
            await connection.clockSyncTask?.cancel()
        } else if mode == 2 {
            await connection.retireClockBurst()
        }
        await fixture.transport.releaseOutboundFrame()
        try await writer.value
        if mode == 1 {
            await connection.clockSyncTask?.value
            #expect(await requests(fixture.server) == [first, -1])
        } else {
            let sent = await waitForRequests(3, server: fixture.server)
            #expect(sent == [first, -1, time.now])
            #expect(await connection.clockBurst.sentCount == (mode == 2 ? 1 : 2))
        }
        await connection.shutdown()
        #expect(time.waiterCount == 0)
    }

    @Test(arguments: [false, true])
    func timeoutDiscardsBestSampleAndNextBurstRecovers(lateReply: Bool) async throws {
        let time = ManualClockSyncTime()
        let clock = ClockSynchronizer()
        let fixture = try await makeEstablishedConnection(
            clock: clock, clockSyncNow: { time.now }, clockSyncSleep: { try await time.sleep(until: $0) }
        )
        let first = try #require(await waitForRequests(1, server: fixture.server).first)
        time.advance(to: first + 2)
        try await sendReply(first, received: time.now, server: fixture.server, serverOffset: 100)
        let second = try #require(await waitForRequests(2, server: fixture.server).last)
        let expired = second + ClockSyncBurstStateMachine.replyTimeout
        if lateReply {
            try await sendReply(second, received: expired, server: fixture.server)
        } else {
            time.advance(to: expired)
        }
        try #require(await waitUntil { await fixture.connection.clockBurst.started == nil })
        #expect(await fixture.connection.clockBurst.pendingT1 == nil)
        #expect(await fixture.connection.clockBurst.sentCount == 0)
        #expect(await clock.totalSamplesAccepted == 0)
        #expect(await requests(fixture.server).count == 2)
        time.advance(to: first + ClockSyncBurstStateMachine.startInterval)
        let next = try #require(await waitForRequests(3, server: fixture.server).last)
        #expect(next == first + ClockSyncBurstStateMachine.startInterval)
        try await sendReply(second, received: time.now, server: fixture.server)
        for index in 0 ..< ClockSyncBurstStateMachine.requestCount {
            let transmitted = try #require(await waitForRequests(index + 3, server: fixture.server).last)
            time.advance(to: transmitted + 2)
            try await sendReply(transmitted, received: time.now, server: fixture.server)
        }
        try #require(await waitUntil { await clock.totalSamplesAccepted == 1 })
        let snapshot = try #require(await clock.diagnosticSnapshot())
        #expect(snapshot.offset == 0)
        #expect(await requests(fixture.server).count == 2 + ClockSyncBurstStateMachine.requestCount)
        await fixture.connection.shutdown()
        #expect(time.waiterCount == 0)
    }

    private func sendReply(_ transmitted: Int64, received: Int64, server: MockNoiseServer, serverOffset: Int64 = 1) async throws {
        let reply = ServerTimeMessage(payload: ServerTimePayload(
            clientTransmitted: transmitted, serverReceived: transmitted + serverOffset, serverTransmitted: transmitted + serverOffset
        ))
        var plaintext = Data([NoiseFrameType.json])
        try plaintext.append(JSONEncoder().encode(reply))
        try await server.sendEncrypted(plaintext, receivedAt: [PresentationInstant(
            rawMicroseconds: received + MonotonicClock.epochAnchorMicroseconds
        )])
    }
}

/// Connection-owned request matching and burst selection; all times use raw monotonic microseconds.
struct ClockSyncBurstStateMachine {
    static let requestCount = 8
    static let startInterval: Int64 = 9_000_000
    static let replyTimeout: Int64 = 1_000_000

    struct Candidate {
        let message: ServerTimeMessage
        let received: Int64
        let error: Double
    }

    private(set) var generation: UInt64 = 0
    private(set) var sentCount = 0
    private(set) var pendingT1: Int64?
    private(set) var deadline: Int64?
    private(set) var nextStart: Int64 = 0
    private(set) var started: Int64?
    private var best: Candidate?
    private var lastT1: Int64?

    mutating func reset() {
        generation &+= 1
        sentCount = 0
        pendingT1 = nil
        deadline = nil
        nextStart = 0
        started = nil
        best = nil
    }

    var canSend: Bool {
        pendingT1 == nil && sentCount < Self.requestCount
    }

    mutating func beginRequest(now: Int64) -> Int64? {
        guard canSend, started != nil || now >= nextStart else { return nil }
        // Never reuse an echo identity, including across a key exchange. If the
        // clock has not advanced, wait for a real tick rather than inventing T1.
        guard lastT1.map({ now > $0 }) ?? true else { return nil }
        if started == nil {
            started = now
            nextStart = now + Self.startInterval
        }
        lastT1 = now
        pendingT1 = now
        return now
    }

    mutating func receive(_ message: ServerTimeMessage, clientReceived: Int64) -> Bool {
        let sample = ClockSyncMeasurement(
            clientTransmitted: message.payload.clientTransmitted,
            serverReceived: message.payload.serverReceived,
            serverTransmitted: message.payload.serverTransmitted,
            clientReceived: clientReceived
        )
        return receive(message: message, sample: sample, clientReceived: clientReceived)
    }

    private mutating func receive(message: ServerTimeMessage, sample: ClockSyncMeasurement, clientReceived: Int64) -> Bool {
        guard message.payload.clientTransmitted == pendingT1 else { return false }
        if let transmitted = pendingT1, clientReceived >= transmitted + Self.replyTimeout {
            discardBurst()
            return true
        }
        if sample.maxError > 0, best.map({ sample.maxError < $0.error }) ?? true {
            best = Candidate(message: message, received: clientReceived, error: sample.maxError)
        }
        pendingT1 = nil
        deadline = nil
        return true
    }

    mutating func sentCountAfterSuccessfulSend() {
        sentCount += 1
        if let transmitted = pendingT1 {
            deadline = transmitted + Self.replyTimeout
        }
    }

    mutating func expire(now: Int64) {
        guard let deadline, now >= deadline else { return }
        discardBurst()
    }

    private mutating func discardBurst() {
        generation &+= 1
        pendingT1 = nil
        deadline = nil
        best = nil
        started = nil
        sentCount = 0
    }

    var isComplete: Bool {
        sentCount == Self.requestCount && pendingT1 == nil
    }

    mutating func complete() -> Candidate? {
        guard isComplete else { return nil }
        let candidate = best
        best = nil
        started = nil
        sentCount = 0
        return candidate
    }
}

/// Rechecks the raw clock after each sleep because Task.sleep's clock may slew differently.
enum ClockSyncDeadline {
    static func sleep(until deadline: Int64) async throws {
        while true {
            try Task.checkCancellation()
            let now = MonotonicClock.nowMicroseconds()
            guard now < deadline else { return }
            try await Task.sleep(for: .microseconds(deadline - now))
        }
    }
}

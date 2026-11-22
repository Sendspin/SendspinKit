import Foundation

struct PlaybackDisturbance {
    enum Reason: Equatable {
        case newConnection
        case emptyStreamStart
        case fullClear
        case underrunRecovery
        case outputDelay
        case outputDeviceOrLatency
        case timeFilter
    }

    static let settlingMicroseconds: Int64 = 10_000_000
    private(set) var lastTime: Int64
    private(set) var reason: Reason = .newConnection

    init(now: Int64) {
        lastTime = now
    }

    mutating func mark(_ reason: Reason, now: Int64) {
        lastTime = max(lastTime, now)
        self.reason = reason
    }

    func isSteady(now: Int64) -> Bool {
        now >= lastTime && now.saturatingSubtracting(lastTime) >= Self.settlingMicroseconds
    }
}

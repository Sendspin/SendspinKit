import Foundation

final class MediaReceiptSegment: @unchecked Sendable {
    private let lock = NSLock()
    private var cutoff: Int64?
    private var valid = true

    func contains(_ timestamp: Int64) -> Bool {
        lock.withLock { valid && cutoff.map { timestamp < $0 } ?? valid }
    }

    func clear(fromTimestamp: Int64?) {
        lock.withLock {
            if let fromTimestamp {
                cutoff = min(cutoff ?? fromTimestamp, fromTimestamp)
            } else {
                valid = false
            }
        }
    }
}

final class MediaReceiptSegments {
    private final class Reference {
        weak var segment: MediaReceiptSegment?
        init(_ segment: MediaReceiptSegment) {
            self.segment = segment
        }
    }

    private var previous: [Reference] = []
    private(set) var current = MediaReceiptSegment()

    func clear(fromTimestamp: Int64?) {
        previous.removeAll { $0.segment == nil }
        for reference in previous {
            reference.segment?.clear(fromTimestamp: fromTimestamp)
        }
        current.clear(fromTimestamp: fromTimestamp)
        previous.append(Reference(current))
        current = MediaReceiptSegment()
    }
}

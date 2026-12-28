import Foundation

struct ControlEventReceipt: Sendable {
    let event: ConnectionEvent
    let presentationValidity: SessionValidityToken?
}

final class ControlEventSink: Sendable {
    static let highWatermark = 32

    let presentationGate: PairingPresentationGate
    private let sink: WatermarkedSink<ControlEventReceipt>

    init(presentationGate: PairingPresentationGate = PairingPresentationGate(), onWarning: (@Sendable (String) -> Void)? = nil) {
        self.presentationGate = presentationGate
        sink = WatermarkedSink(
            highWatermark: Self.highWatermark,
            onWarning: onWarning ?? { message in
                Log.client.warning("ControlEventSink: \(message)")
            }
        )
    }

    var elements: AsyncMapSequence<AsyncStream<ControlEventReceipt>, ConnectionEvent> {
        sink.elements.map(\.event)
    }

    var receipts: AsyncStream<ControlEventReceipt> {
        sink.elements
    }

    var depth: Int {
        sink.depth
    }

    func enqueue(_ event: ConnectionEvent) {
        sink.enqueue(ControlEventReceipt(event: event, presentationValidity: presentationGate.receipt()))
    }

    func enqueueRestoration(_ snapshot: SendspinConnection.ProjectionSnapshot, validity: SessionValidityToken) {
        sink.enqueue(ControlEventReceipt(event: .pairingPresentationRestored(snapshot), presentationValidity: validity))
    }

    func decrementDepth() {
        sink.decrementDepth()
    }

    func finish() {
        sink.finish()
    }
}

import Foundation
import SendspinKit

/// Compile with -D TRANSPORT_METADATA_MISSING to verify that untimed construction fails.
func transportFrameRequiresReceiveTimestamp() {
    #if TRANSPORT_METADATA_MISSING
        let text = TransportFrame.text("control")
        let binary = TransportFrame.binary(Data())
    #else
        let receivedAt = PresentationInstant.now
        let text = TransportFrame.text("control", receivedAt: receivedAt)
        let binary = TransportFrame.binary(Data(), receivedAt: receivedAt)
    #endif
    publicTransportMetadataCompileContract(text)
    publicTransportMetadataCompileContract(binary)
}

func publicTransportMetadataCompileContract(_ frame: TransportFrame) {
    switch frame {
    case let .text(_, receivedAt), let .binary(_, receivedAt):
        _ = receivedAt.rawMicroseconds
    }
}

import Foundation

/// One image or clear on its way to the facade, with its position in the connection's delivery order.
struct ArtworkDelivery: Sendable {
    let artwork: ArtworkData
    /// Position in the connection's delivery order, which is also the public `artwork` stream's order.
    let sequence: UInt64
    /// Valid until the artwork stream that delivered this ends or the role is removed.
    let streamValidity: SessionValidityToken
}

/// Reduces one connection's artwork deliveries to the facade's single current image.
/// Each delivery is applied by its own main-actor task, so applications can run out of
/// delivery order. The reported change always matches applying them in delivery order.
@MainActor
final class ArtworkDeliveryOrder {
    enum Change {
        case show
        case clear
        case none
    }

    private var newestImageSequence: UInt64 = 0
    private var newestClearSequence: [Int: UInt64] = [:]

    /// The change `delivery` makes to a facade currently showing an image on `shownChannel`.
    func change(for delivery: ArtworkDelivery, shownChannel: Int?) -> Change {
        let channel = delivery.artwork.channel
        if delivery.artwork.clearsArtwork {
            newestClearSequence[channel] = max(newestClearSequence[channel] ?? 0, delivery.sequence)
            // A clear older than the shown image belongs to an image that was already replaced.
            return delivery.sequence > newestImageSequence && shownChannel == channel ? .clear : .none
        }
        guard delivery.sequence > newestImageSequence else { return .none }
        newestImageSequence = delivery.sequence
        // A later clear for this channel already ran, so in delivery order this image is gone again.
        return (newestClearSequence[channel] ?? 0) > delivery.sequence ? .clear : .show
    }
}

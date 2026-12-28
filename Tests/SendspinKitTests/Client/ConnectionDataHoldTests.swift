import Foundation
@testable import SendspinKit
import Testing

struct ConnectionDataHoldTests {
    @Test func heldDeliverySuppressesEveryArtworkChannelAndAudio() async throws {
        let audio = AsyncStream<AudioChunk>.makeStream()
        let artwork = AsyncStream<ArtworkData>.makeStream()
        let mailbox = try VisualizerFrameMailbox(capacityBytes: VisualizerConfiguration(types: [], rateMax: 1).bufferCapacity)
        let delivery = ConnectionDataDelivery(audio: audio.continuation, artwork: artwork.continuation, visualizer: mailbox, artworkObserver: nil)
        let validity = SessionValidityToken()
        delivery.promoteToPrimary()
        let old = AudioChunk(data: Data([1]), serverTimestamp: 1)
        delivery.yieldAudioIfValid(old, validity: validity)
        for channel in 0 ..< 4 {
            delivery.yieldArtworkIfValid(
                ArtworkData(channel: channel, data: Data([1]), localDisplayTime: nil),
                validity: validity,
                streamValidity: SessionValidityToken()
            )
        }
        delivery.setOutputHold(PairingOutputHoldID())
        delivery.yieldAudioIfValid(old, validity: validity)
        for channel in 0 ..< 4 {
            delivery.yieldArtworkIfValid(
                ArtworkData(channel: channel, data: Data([2]), localDisplayTime: nil),
                validity: validity,
                streamValidity: SessionValidityToken()
            )
        }
        delivery.setOutputHold(nil)
        delivery.yieldAudioIfValid(AudioChunk(data: Data([3]), serverTimestamp: 3), validity: validity)
        audio.continuation.finish()
        artwork.continuation.finish()
        var audioValues: [AudioChunk] = []
        for await value in audio.stream {
            audioValues.append(value)
        }
        var artworkValues: [ArtworkData] = []
        for await value in artwork.stream {
            artworkValues.append(value)
        }
        #expect(audioValues.map(\.data) == [Data([1]), Data([3])])
        #expect(!audioValues[0].isValid)
        #expect(audioValues[1].isValid)
        #expect(artworkValues.map(\.channel) == Array(0 ..< 4))
        #expect(artworkValues.allSatisfy { !$0.isValid })
    }

    @Test func heldVisualizerDiscardsMailboxAndInvalidatesRetainedFrame() async throws {
        let audio = AsyncStream<AudioChunk>.makeStream()
        let artwork = AsyncStream<ArtworkData>.makeStream()
        let configuration = try VisualizerConfiguration(types: [], rateMax: 1)
        let mailbox = VisualizerFrameMailbox(capacityBytes: configuration.bufferCapacity, now: { PresentationInstant(rawMicroseconds: 0) })
        let subscription = try VisualizerFrameSubscription(acquiring: mailbox)
        var iterator = subscription.makeAsyncIterator()
        let delivery = ConnectionDataDelivery(audio: audio.continuation, artwork: artwork.continuation, visualizer: mailbox, artworkObserver: nil)
        let validity = SessionValidityToken()
        delivery.promoteToPrimary()
        let frame = VisualizerFrame(
            type: .beat, data: Data([1]), presentationTime: PresentationInstant(rawMicroseconds: 1_000_000),
            serverTimestamp: 1, configuration: VisualizerStreamConfiguration(types: [.beat], rateMax: 1)
        )
        delivery.offerVisualizerIfValid(frame, validity: validity)
        let retained = try #require(await iterator.next())
        delivery.offerVisualizerIfValid(frame, validity: validity)
        delivery.setOutputHold(PairingOutputHoldID())
        delivery.offerVisualizerIfValid(frame, validity: validity)
        delivery.setOutputHold(nil)
        mailbox.finish()
        #expect(!retained.isValid)
        #expect(await iterator.next() == nil)
    }

    @Test func queuedArtworkObserverRetainsInvalidatedGeneration() async throws {
        let audio = AsyncStream<AudioChunk>.makeStream()
        let artwork = AsyncStream<ArtworkData>.makeStream()
        let captured = TestBox<ArtworkData?>(nil)
        let validity = SessionValidityToken()
        let delivery = try ConnectionDataDelivery(
            audio: audio.continuation, artwork: artwork.continuation, visualizer: VisualizerFrameMailbox(capacityBytes: VisualizerConfiguration(
                types: [],
                rateMax: 1
            ).bufferCapacity),
            artworkObserver: { delivery in Task { await captured.set(delivery.artwork) } }
        )
        delivery.promoteToPrimary()
        delivery.yieldArtworkIfValid(
            ArtworkData(channel: 0, data: Data([1]), localDisplayTime: nil),
            validity: validity,
            streamValidity: SessionValidityToken()
        )
        #expect(await waitUntil { await captured.value != nil })
        let queued = try #require(await captured.value)
        delivery.setOutputHold(PairingOutputHoldID())
        delivery.setOutputHold(nil)
        let applied = await MainActor.run {
            var applied = false
            queued.presentationValidity?.performIfValid { applied = true }
            return applied
        }
        #expect(!applied)
        #expect(!queued.isValid)
    }
}

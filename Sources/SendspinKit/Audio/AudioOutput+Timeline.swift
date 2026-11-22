import Foundation

extension AudioOutput {
    func playPCM(
        _ pcm: Data,
        serverTimestamp: Int64,
        playTimeMicroseconds: Int64?,
        timelineAdjustmentUs: Int64?,
        receiptSegment: MediaReceiptSegment?
    ) async throws {
        guard receiptSegment?.contains(serverTimestamp) ?? true else { return }
        try await playPCM(
            pcm,
            serverTimestamp: serverTimestamp,
            playTimeMicroseconds: playTimeMicroseconds,
            timelineAdjustmentUs: timelineAdjustmentUs
        )
    }

    func playPCM(_ pcm: Data, serverTimestamp: Int64, playTimeMicroseconds: Int64?) async throws {
        try await playPCM(
            pcm, serverTimestamp: serverTimestamp, playTimeMicroseconds: playTimeMicroseconds,
            timelineAdjustmentUs: nil
        )
    }
}

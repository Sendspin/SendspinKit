import Foundation
@testable import SendspinKit
import Testing

struct PlayerSampleRateSupportTests {
    @Test func correctionBudgetMinimumIs1334Hz() throws {
        #expect(PlayerConfiguration.minimumSupportedSampleRate == 1_334)
        let minimum = PlayerConfiguration.minimumSupportedSampleRate
        let accepted = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: minimum, bitDepth: 16)
        let rejected = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: minimum - 1, bitDepth: 16)
        let configuration = try PlayerConfiguration(bufferCapacity: 4_096, supportedFormats: [accepted])
        #expect(configuration.supportedFormats == [accepted])
        #expect(throws: ConfigurationError.invalidSampleRate(minimum - 1)) {
            try PlayerConfiguration(bufferCapacity: 4_096, supportedFormats: [rejected])
        }
        let decoded = try JSONDecoder().decode(AudioFormatSpec.self, from: JSONEncoder().encode(rejected))
        #expect(decoded == rejected)
        #expect(ConfigurationError.invalidSampleRate(minimum - 1).errorDescription?
            .contains("PlayerConfiguration.minimumSupportedSampleRate") == true)
    }

    @Test(arguments: OutputSampleRatePolicy.allCases)
    func everyAdvertisementPolicyRejectsLowRateFallback(policy: OutputSampleRatePolicy) throws {
        let low = try AudioFormatSpec(
            codec: .pcm,
            channels: 1,
            sampleRate: PlayerConfiguration.minimumSupportedSampleRate - 1,
            bitDepth: 16
        )
        let ordinary = try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16)
        #expect(throws: ConfigurationError.invalidSampleRate(low.sampleRate)) {
            try PlayerConfiguration(bufferCapacity: 4_096, supportedFormats: [ordinary, low], outputSampleRatePolicy: policy)
        }
        let minimum = try AudioFormatSpec(
            codec: .pcm,
            channels: 1,
            sampleRate: PlayerConfiguration.minimumSupportedSampleRate,
            bitDepth: 16
        )
        let configuration = try PlayerConfiguration(bufferCapacity: 4_096, supportedFormats: [minimum], outputSampleRatePolicy: policy)
        #expect(configuration.supportedFormats == [minimum])
    }
}

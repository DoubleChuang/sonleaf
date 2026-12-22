import Foundation

/// Shared audio encoding profile ensuring 60-minute meetings stay under 25 MB
/// (~21.6 MB at 48 kbps AAC), compatible with Gemini inline/Files API and OpenAI/Groq limits.
public struct AudioCaptureConfig: Codable, Equatable, Sendable {
    public static let defaultBitrateBps = 48_000
    public static let defaultSampleRateHz = 44_100
    public static let defaultChannelCount = 1
    public static let recommendedMaxSizeBytes: Int64 = 25 * 1024 * 1024

    public let bitrateBps: Int
    public let sampleRateHz: Int
    public let channelCount: Int
    public let fileExtension: String

    public init(
        bitrateBps: Int = AudioCaptureConfig.defaultBitrateBps,
        sampleRateHz: Int = AudioCaptureConfig.defaultSampleRateHz,
        channelCount: Int = AudioCaptureConfig.defaultChannelCount,
        fileExtension: String = "m4a"
    ) {
        self.bitrateBps = bitrateBps
        self.sampleRateHz = sampleRateHz
        self.channelCount = channelCount
        self.fileExtension = fileExtension
    }

    public static let standard48kbpsAAC = AudioCaptureConfig()

    /// Estimates output file size in bytes for a given recording duration.
    public func estimatedFileSizeBytes(durationSeconds: TimeInterval) -> Int64 {
        guard durationSeconds > 0 else { return 0 }
        return Int64((Double(bitrateBps) / 8.0) * durationSeconds)
    }
}

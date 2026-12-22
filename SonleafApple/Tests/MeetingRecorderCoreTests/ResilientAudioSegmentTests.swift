import AVFoundation
import Foundation
import Testing
@testable import MeetingRecorderCore

@Suite("Resilient Audio Segment & Crash Recovery Tests")
struct ResilientAudioSegmentTests {
    private func makeSineSamples(frequency: Double, sampleRate: Double, durationSeconds: Double) -> [Float] {
        let count = Int(sampleRate * durationSeconds)
        var samples = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            samples[i] = 0.25 * Float(sin(2.0 * .pi * frequency * t))
        }
        return samples
    }

    @Test("RollingSegmentedAudioWriter rotates segments cleanly and stitches them losslessly")
    func rollingSegmentsRotateAndStitch() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-core-rolling-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let writer = try RollingSegmentedAudioWriter(
            stagingRootURL: tmpRoot,
            title: "長會議測試",
            meetingApp: "Teams",
            sourceTag: "external",
            inputSampleRate: 48_000,
            inputChannels: 1,
            config: .standard48kbpsAAC,
            segmentDurationSeconds: 1.0,
            fragmentIntervalSeconds: 1.0
        )

        // Feed 2.6 seconds of audio in 0.2s chunks -> triggers at least 2 segment rotations
        let chunk = makeSineSamples(frequency: 440, sampleRate: 48_000, durationSeconds: 0.2)
        for _ in 0..<13 {
            _ = writer.append(interleavedFloatSamples: chunk, sampleRate: 48_000, channels: 1)
        }

        let stitchedURL = tmpRoot.appendingPathComponent("final_stitched.m4a", isDirectory: false)
        let result = try await writer.finishAndStitch(to: stitchedURL)

        #expect(result.mergedSegmentCount >= 2)
        #expect(result.skippedCorruptCount == 0)
        #expect(result.byteSize > 4_000)
        #expect(result.durationSeconds >= 2.2)
        #expect(CoreAudioSegmentStitcher.probePlayableDuration(at: stitchedURL) >= 2.2)
    }

    @Test("Crash recovery rescues prior segments and skips corrupted tail files without losing audio")
    func crashRecoverySkipsCorruptTailAndPreservesAudio() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-core-crash-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let writer = try RollingSegmentedAudioWriter(
            stagingRootURL: tmpRoot,
            title: "崩潰救回實測",
            meetingApp: "Zoom",
            sourceTag: "external",
            inputSampleRate: 48_000,
            inputChannels: 1,
            config: .standard48kbpsAAC,
            segmentDurationSeconds: 1.0,
            fragmentIntervalSeconds: 1.0
        )

        let chunk = makeSineSamples(frequency: 520, sampleRate: 48_000, durationSeconds: 0.25)
        for _ in 0..<6 {
            _ = writer.append(interleavedFloatSamples: chunk, sampleRate: 48_000, channels: 1)
        }
        // Seal seg 0 explicitly (simulating normal rotation), then leave a corrupt tail file simulating hard crash
        await writer.sealCurrentSegmentNow()
        let corruptTail = writer.sessionDirectoryURL.appendingPathComponent("seg_0099.m4a", isDirectory: false)
        try Data("not-a-valid-m4a-tail".utf8).write(to: corruptTail)

        let store = SegmentedAudioSessionStore(rootDirectoryURL: tmpRoot)
        let recoveredSessions = store.discoverRecoverableSessions()
        #expect(recoveredSessions.count == 1)
        #expect(recoveredSessions[0].manifest?.title == "崩潰救回實測")

        let recoveredOut = tmpRoot.appendingPathComponent("recovered.m4a", isDirectory: false)
        let stitched = try await CoreAudioSegmentStitcher.stitchSegments(
            recoveredSessions[0].segmentURLs,
            outputURL: recoveredOut
        )
        #expect(stitched.mergedSegmentCount >= 1)
        #expect(stitched.skippedCorruptCount >= 1)
        #expect(stitched.durationSeconds >= 1.0)
        #expect(CoreAudioSegmentStitcher.probePlayableDuration(at: recoveredOut) >= 1.0)
    }

    @Test("WatchRecordingTransferMetadata round-trips multi-segment session fields cleanly")
    func watchMultiSegmentMetadataRoundTrip() {
        let meta = WatchRecordingTransferMetadata(
            recordingID: "watch_seg_0002",
            title: "手錶長會議",
            recordedAtEpoch: 1_765_000_500,
            durationSeconds: 180.0,
            sourceDevice: "AppleWatch",
            sessionID: "watch_session_abc",
            segmentIndex: 2,
            isFinalSegment: false,
            totalSegments: 4
        )
        #expect(meta.isMultiSegmentSession == true)
        let decoded = WatchRecordingTransferMetadata.fromDictionary(meta.toDictionary())
        #expect(decoded == meta)
        #expect(decoded.sessionID == "watch_session_abc")
        #expect(decoded.segmentIndex == 2)
        #expect(decoded.isFinalSegment == false)
        #expect(decoded.totalSegments == 4)
    }
}

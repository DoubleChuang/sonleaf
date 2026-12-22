import AVFoundation
import Foundation

/// Metadata describing a single sealed or in-progress audio segment inside a crash-safe session folder.
public struct RecordedSegmentEntry: Codable, Equatable, Sendable {
    public let index: Int
    public let fileName: String
    public var durationSeconds: TimeInterval
    public var byteSize: Int64
    public let createdAtEpoch: TimeInterval
    public var finalized: Bool

    public init(
        index: Int,
        fileName: String,
        durationSeconds: TimeInterval = 0,
        byteSize: Int64 = 0,
        createdAtEpoch: TimeInterval = Date().timeIntervalSince1970,
        finalized: Bool = false
    ) {
        self.index = index
        self.fileName = fileName
        self.durationSeconds = durationSeconds
        self.byteSize = byteSize
        self.createdAtEpoch = createdAtEpoch
        self.finalized = finalized
    }
}

/// Persistent session manifest written atomically to `<sessionDir>/session.json` so any crash,
/// Jetsam kill, or battery loss can recover and stitch every previously recorded segment.
public struct RecordingSessionManifest: Codable, Equatable, Sendable {
    public static let fileName = "session.json"

    public let sessionID: String
    public var title: String
    public var meetingApp: String
    public var sourceTag: String
    public let startedAtEpoch: TimeInterval
    public var updatedAtEpoch: TimeInterval
    public var segmentIntervalSeconds: TimeInterval
    public var isActive: Bool
    public var segments: [RecordedSegmentEntry]

    public init(
        sessionID: String = UUID().uuidString,
        title: String,
        meetingApp: String,
        sourceTag: String,
        startedAtEpoch: TimeInterval = Date().timeIntervalSince1970,
        updatedAtEpoch: TimeInterval = Date().timeIntervalSince1970,
        segmentIntervalSeconds: TimeInterval = 180,
        isActive: Bool = true,
        segments: [RecordedSegmentEntry] = []
    ) {
        self.sessionID = sessionID
        self.title = title
        self.meetingApp = meetingApp
        self.sourceTag = sourceTag
        self.startedAtEpoch = startedAtEpoch
        self.updatedAtEpoch = updatedAtEpoch
        self.segmentIntervalSeconds = max(1, segmentIntervalSeconds)
        self.isActive = isActive
        self.segments = segments
    }

    public var startedAt: Date {
        Date(timeIntervalSince1970: startedAtEpoch)
    }
}

/// Result of stitching one or more recorded audio segments into a single finalized `.m4a` file.
public struct StitchedAudioResult: Equatable, Sendable {
    public let outputURL: URL
    public let mergedSegmentCount: Int
    public let skippedCorruptCount: Int
    public let durationSeconds: TimeInterval
    public let byteSize: Int64
    public let method: String

    public init(
        outputURL: URL,
        mergedSegmentCount: Int,
        skippedCorruptCount: Int,
        durationSeconds: TimeInterval,
        byteSize: Int64,
        method: String
    ) {
        self.outputURL = outputURL
        self.mergedSegmentCount = mergedSegmentCount
        self.skippedCorruptCount = skippedCorruptCount
        self.durationSeconds = durationSeconds
        self.byteSize = byteSize
        self.method = method
    }
}

/// Discovered unfinished recording session left on disk after a crash, kill, or power loss.
public struct RecoverableAudioSession: Equatable, Sendable {
    public let directoryURL: URL
    public let manifest: RecordingSessionManifest?
    public let segmentURLs: [URL]

    public init(directoryURL: URL, manifest: RecordingSessionManifest?, segmentURLs: [URL]) {
        self.directoryURL = directoryURL
        self.manifest = manifest
        self.segmentURLs = segmentURLs
    }

    public var sessionID: String {
        manifest?.sessionID ?? directoryURL.lastPathComponent
    }
}

/// Ensures lock-screen / wrist-down writability on iOS and watchOS (no-op attribute on macOS).
public enum AudioFileProtectionHelper {
    public static func createProtectedDirectory(at url: URL) throws {
        let fm = FileManager.default
        #if os(iOS) || os(watchOS)
        try fm.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #else
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
    }

    public static func markAccessibleAfterFirstUnlock(at url: URL) {
        #if os(iOS) || os(watchOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #else
        _ = url
        #endif
    }
}

/// Manages persistent crash-safe recording session folders (`session_<id>/seg_0000.m4a`, `session.json`).
public struct SegmentedAudioSessionStore: Sendable {
    public static let sessionPrefix = "session_"
    public static let broadcastPrefix = ".broadcast_"
    private static let supportedSegmentExtensions: Set<String> = ["m4a", "caf", "wav", "aac", "mp4"]

    public let rootDirectoryURL: URL

    public init(rootDirectoryURL: URL) {
        self.rootDirectoryURL = rootDirectoryURL
    }

    public func sessionDirectoryURL(for sessionID: String, prefix: String = SegmentedAudioSessionStore.sessionPrefix) -> URL {
        let safe = sessionID.replacingOccurrences(of: "/", with: "_")
        let name = safe.hasPrefix(prefix) ? safe : "\(prefix)\(safe)"
        return rootDirectoryURL.appendingPathComponent(name, isDirectory: true)
    }

    public func createSession(
        sessionID: String = UUID().uuidString,
        title: String,
        meetingApp: String,
        sourceTag: String,
        startedAt: Date = Date(),
        segmentIntervalSeconds: TimeInterval = 180,
        prefix: String = SegmentedAudioSessionStore.sessionPrefix
    ) throws -> (directoryURL: URL, manifest: RecordingSessionManifest) {
        try AudioFileProtectionHelper.createProtectedDirectory(at: rootDirectoryURL)
        let dir = sessionDirectoryURL(for: sessionID, prefix: prefix)
        try AudioFileProtectionHelper.createProtectedDirectory(at: dir)
        let manifest = RecordingSessionManifest(
            sessionID: sessionID,
            title: title,
            meetingApp: meetingApp,
            sourceTag: sourceTag,
            startedAtEpoch: startedAt.timeIntervalSince1970,
            updatedAtEpoch: startedAt.timeIntervalSince1970,
            segmentIntervalSeconds: segmentIntervalSeconds,
            isActive: true,
            segments: []
        )
        try saveManifest(manifest, in: dir)
        return (dir, manifest)
    }

    public static func segmentFileName(index: Int, fileExtension: String = "m4a") -> String {
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        let finalExt = ext.isEmpty ? "m4a" : ext
        return String(format: "seg_%04d.%@", max(0, index), finalExt)
    }

    public func segmentURL(in sessionDir: URL, index: Int, fileExtension: String = "m4a") -> URL {
        sessionDir.appendingPathComponent(
            Self.segmentFileName(index: index, fileExtension: fileExtension),
            isDirectory: false
        )
    }

    public func saveManifest(_ manifest: RecordingSessionManifest, in sessionDir: URL) throws {
        try AudioFileProtectionHelper.createProtectedDirectory(at: sessionDir)
        let manifestURL = sessionDir.appendingPathComponent(RecordingSessionManifest.fileName, isDirectory: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)
        try data.write(to: manifestURL, options: .atomic)
        AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: manifestURL)
    }

    public func loadManifest(in sessionDir: URL) -> RecordingSessionManifest? {
        let manifestURL = sessionDir.appendingPathComponent(RecordingSessionManifest.fileName, isDirectory: false)
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        return try? JSONDecoder().decode(RecordingSessionManifest.self, from: data)
    }

    public func listSegmentURLs(in sessionDir: URL) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: sessionDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey],
            options: []
        ) else {
            return []
        }

        let candidates = entries.filter { url in
            let name = url.lastPathComponent
            if name.hasPrefix("._") || name == RecordingSessionManifest.fileName { return false }
            let ext = url.pathExtension.lowercased()
            guard Self.supportedSegmentExtensions.contains(ext) else { return false }
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            return vals?.isRegularFile == true && (vals?.fileSize ?? 0) > 0
        }

        return candidates.sorted { lhs, rhs in
            lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
        }
    }

    /// Discovers any unfinished session directories left behind by a crash, Jetsam kill, or reboot.
    public func discoverRecoverableSessions(
        excludingDirectory: URL? = nil,
        prefixes: [String] = [SegmentedAudioSessionStore.sessionPrefix, SegmentedAudioSessionStore.broadcastPrefix]
    ) -> [RecoverableAudioSession] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectoryURL.path),
              let entries = try? fm.contentsOfDirectory(
                at: rootDirectoryURL,
                includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
                options: []
              ) else {
            return []
        }

        let excludedPath = excludingDirectory?.standardizedFileURL.path
        var found: [RecoverableAudioSession] = []

        for entry in entries {
            let stdPath = entry.standardizedFileURL.path
            if let excludedPath, stdPath == excludedPath { continue }
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let name = entry.lastPathComponent
            guard prefixes.contains(where: { name.hasPrefix($0) }) else { continue }

            let manifest = loadManifest(in: entry)
            let segments = listSegmentURLs(in: entry)
            if segments.isEmpty {
                // Clean up empty abandoned directories older than 2 minutes
                let created = (try? entry.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                if Date().timeIntervalSince(created) > 120 {
                    try? fm.removeItem(at: entry)
                }
                continue
            }
            found.append(RecoverableAudioSession(directoryURL: entry, manifest: manifest, segmentURLs: segments))
        }

        return found.sorted { lhs, rhs in
            let lt = lhs.manifest?.startedAtEpoch ?? 0
            let rt = rhs.manifest?.startedAtEpoch ?? 0
            return lt < rt
        }
    }

    public func removeSessionDirectory(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }
}

/// Serializes `AVAssetExportSession` calls across tasks to avoid concurrent `mediaserverd` races on macOS.
public actor CoreMediaExportGate {
    public static let shared = CoreMediaExportGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    public func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            busy = false
        }
    }
}

/// Cross-platform (iOS / watchOS / macOS) resilient audio segment validator & stitcher.
/// Guarantees that a single corrupted trailing segment after a hard crash NEVER causes
/// earlier finalized segments to be lost.
public enum CoreAudioSegmentStitcher {
    /// Returns playable duration in seconds, or 0 if the file is unreadable/corrupted.
    public static func probePlayableDuration(at url: URL) -> TimeInterval {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { return 0 }

        if let audioFile = try? AVAudioFile(forReading: url),
           audioFile.fileFormat.sampleRate > 0,
           audioFile.length > 0 {
            let dur = Double(audioFile.length) / audioFile.fileFormat.sampleRate
            if dur.isFinite && dur > 0.02 {
                return dur
            }
        }
        #if !os(watchOS)
        let asset = AVURLAsset(url: url)
        let seconds = CMTimeGetSeconds(asset.duration)
        if seconds.isFinite && seconds > 0.02 {
            return seconds
        }
        #endif
        return 0
    }

    /// Stitches all playable segments into a single valid `.m4a` file.
    /// Automatically skips unreadable/corrupt tail segments and falls back to PCM re-encode
    /// when segments have heterogeneous sample rates (e.g. Bluetooth HFP <-> built-in mic switch).
    public static func stitchSegments(
        _ segmentURLs: [URL],
        outputURL: URL,
        config: AudioCaptureConfig = .standard48kbpsAAC
    ) async throws -> StitchedAudioResult {
        var playable: [(url: URL, duration: TimeInterval)] = []
        var skipped = 0
        for url in segmentURLs {
            let dur = probePlayableDuration(at: url)
            if dur > 0.02 {
                playable.append((url, dur))
            } else {
                skipped += 1
            }
        }

        guard !playable.isEmpty else {
            throw NSError(
                domain: "CoreAudioSegmentStitcher",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: uiText("找不到任何可讀取的有效音訊分段。")]
            )
        }

        let fm = FileManager.default
        try AudioFileProtectionHelper.createProtectedDirectory(at: outputURL.deletingLastPathComponent())
        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }

        // Fast path for single valid .m4a segment: atomic copy with zero quality loss
        if playable.count == 1 && playable[0].url.pathExtension.lowercased() == "m4a" {
            try fm.copyItem(at: playable[0].url, to: outputURL)
            AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: outputURL)
            let size = (try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            if size > 0 {
                return StitchedAudioResult(
                    outputURL: outputURL,
                    mergedSegmentCount: 1,
                    skippedCorruptCount: skipped,
                    durationSeconds: playable[0].duration,
                    byteSize: size,
                    method: "single-segment-copy"
                )
            }
            try? fm.removeItem(at: outputURL)
        }

        #if !os(watchOS)
        // Fast lossless path on iOS & macOS: AVMutableComposition + AVAssetExportPresetAppleM4A
        if let fastResult = await tryCompositionStitch(
            urls: playable.map(\.url),
            skippedCount: skipped,
            outputURL: outputURL
        ) {
            return fastResult
        }
        #endif

        // Universal fallback (works on iOS, watchOS, and macOS, including mixed sample rates across Bluetooth changes):
        // Decode each valid segment via AVAudioFile + AVAudioConverter and encode continuously into a clean AAC .m4a.
        return try reencodeStitchViaAVAudioFile(
            urls: playable.map(\.url),
            skippedCount: skipped,
            outputURL: outputURL,
            config: config
        )
    }

    #if !os(watchOS)
    private static func tryCompositionStitch(
        urls: [URL],
        skippedCount: Int,
        outputURL: URL
    ) async -> StitchedAudioResult? {
        let fm = FileManager.default
        let composition = AVMutableComposition()
        guard let compTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            return nil
        }

        var cursor = CMTime.zero
        var inserted = 0
        var extraSkipped = 0

        for url in urls {
            do {
                let asset = AVURLAsset(url: url)
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                guard let track = tracks.first else {
                    extraSkipped += 1
                    continue
                }
                let assetDur = try await asset.load(.duration)
                let trackRange = try await track.load(.timeRange)
                let effectiveDuration: CMTime
                if assetDur.isValid && !assetDur.isIndefinite && CMTimeGetSeconds(assetDur) > 0.02 {
                    effectiveDuration = assetDur
                } else if trackRange.duration.isValid && !trackRange.duration.isIndefinite && CMTimeGetSeconds(trackRange.duration) > 0.02 {
                    effectiveDuration = trackRange.duration
                } else {
                    extraSkipped += 1
                    continue
                }
                try compTrack.insertTimeRange(
                    CMTimeRange(start: .zero, duration: effectiveDuration),
                    of: track,
                    at: cursor
                )
                cursor = CMTimeAdd(cursor, effectiveDuration)
                inserted += 1
            } catch {
                extraSkipped += 1
                continue
            }
        }

        guard inserted > 0 else { return nil }
        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }

        await CoreMediaExportGate.shared.acquire()
        let exportedOK: Bool
        if let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A),
           exporter.supportedFileTypes.contains(.m4a) {
            exporter.shouldOptimizeForNetworkUse = true
            if #available(macOS 15.0, iOS 18.0, *) {
                do {
                    try await exporter.export(to: outputURL, as: .m4a)
                    exportedOK = fm.fileExists(atPath: outputURL.path)
                } catch {
                    exportedOK = false
                }
            } else {
                exporter.outputURL = outputURL
                exporter.outputFileType = .m4a
                await exporter.export()
                exportedOK = exporter.status == .completed && fm.fileExists(atPath: outputURL.path)
            }
        } else {
            exportedOK = false
        }
        await CoreMediaExportGate.shared.release()

        guard exportedOK else {
            try? fm.removeItem(at: outputURL)
            return nil
        }

        AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: outputURL)
        let size = (try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            try? fm.removeItem(at: outputURL)
            return nil
        }

        let totalDur = max(0, CMTimeGetSeconds(cursor))
        return StitchedAudioResult(
            outputURL: outputURL,
            mergedSegmentCount: inserted,
            skippedCorruptCount: skippedCount + extraSkipped,
            durationSeconds: totalDur,
            byteSize: size,
            method: "av-composition-m4a"
        )
    }
    #endif

    private static func reencodeStitchViaAVAudioFile(
        urls: [URL],
        skippedCount: Int,
        outputURL: URL,
        config: AudioCaptureConfig
    ) throws -> StitchedAudioResult {
        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }

        let targetSampleRate = Double(config.sampleRateHz)
        let targetChannels = AVAudioChannelCount(max(1, config.channelCount))
        guard let targetPCMFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: targetChannels,
            interleaved: false
        ) else {
            throw NSError(
                domain: "CoreAudioSegmentStitcher",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: uiText("無法建立目標音訊格式。")]
            )
        }

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: Int(targetChannels),
            AVEncoderBitRateKey: config.bitrateBps
        ]

        var totalFramesWritten: Int64 = 0
        var mergedCount = 0
        var extraSkipped = 0

        do {
            let outputFile = try AVAudioFile(
                forWriting: outputURL,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: outputURL)

            let readCapacity: AVAudioFrameCount = 8192
            for url in urls {
                guard let reader = try? AVAudioFile(forReading: url) else {
                    extraSkipped += 1
                    continue
                }
                let srcFormat = reader.processingFormat
                let needsConvert = abs(srcFormat.sampleRate - targetSampleRate) > 1.0
                    || srcFormat.channelCount != targetChannels
                    || srcFormat.commonFormat != .pcmFormatFloat32
                    || srcFormat.isInterleaved

                let converter = needsConvert ? AVAudioConverter(from: srcFormat, to: targetPCMFormat) : nil
                var wroteFromSegment = false

                while reader.framePosition < reader.length {
                    let remaining = reader.length - reader.framePosition
                    let framesToRead = AVAudioFrameCount(min(AVAudioFramePosition(readCapacity), remaining))
                    guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: framesToRead) else {
                        break
                    }
                    do {
                        try reader.read(into: srcBuffer, frameCount: framesToRead)
                    } catch {
                        break
                    }
                    if srcBuffer.frameLength == 0 { break }

                    if let converter {
                        let ratio = targetSampleRate / max(1.0, srcFormat.sampleRate)
                        let outCap = max(AVAudioFrameCount(64), AVAudioFrameCount(ceil(Double(srcBuffer.frameLength) * ratio)) + 64)
                        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetPCMFormat, frameCapacity: outCap) else {
                            break
                        }
                        var supplied = false
                        var convertError: NSError?
                        let status = converter.convert(to: outBuffer, error: &convertError) { _, outStatus in
                            if supplied {
                                outStatus.pointee = .noDataNow
                                return nil
                            }
                            supplied = true
                            outStatus.pointee = .haveData
                            return srcBuffer
                        }
                        if status != .error && outBuffer.frameLength > 0 {
                            try outputFile.write(from: outBuffer)
                            totalFramesWritten += Int64(outBuffer.frameLength)
                            wroteFromSegment = true
                        }
                    } else {
                        try outputFile.write(from: srcBuffer)
                        totalFramesWritten += Int64(srcBuffer.frameLength)
                        wroteFromSegment = true
                    }
                }
                if wroteFromSegment {
                    mergedCount += 1
                } else {
                    extraSkipped += 1
                }
            }
        }

        guard mergedCount > 0, totalFramesWritten > 0 else {
            try? fm.removeItem(at: outputURL)
            throw NSError(
                domain: "CoreAudioSegmentStitcher",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: uiText("所有音訊分段均無法解碼，無法合併。")]
            )
        }

        let size = (try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            try? fm.removeItem(at: outputURL)
            throw NSError(
                domain: "CoreAudioSegmentStitcher",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: uiText("合併後音訊檔為空。")]
            )
        }

        return StitchedAudioResult(
            outputURL: outputURL,
            mergedSegmentCount: mergedCount,
            skippedCorruptCount: skippedCount + extraSkipped,
            durationSeconds: Double(totalFramesWritten) / targetSampleRate,
            byteSize: size,
            method: "av-audio-file-reencode"
        )
    }
}

#if !os(watchOS)
/// Writes mono/stereo Float32 PCM frames into a single AAC `.m4a` file using `AVAssetWriter`
/// with `movieFragmentInterval = 10s` so even an instantaneous app crash, Jetsam kill, or battery
/// drop leaves a playable, uncorrupted `.m4a` on disk up to the last 10-second fragment.
public final class FragmentedM4ASegmentWriter: @unchecked Sendable {
    public let outputURL: URL
    public let inputSampleRate: Double
    public let inputChannels: Int
    public let config: AudioCaptureConfig
    public let fragmentIntervalSeconds: TimeInterval

    private let lock = NSLock()
    private var assetWriter: AVAssetWriter?
    private var audioInput: AVAssetWriterInput?
    private var formatDescription: CMAudioFormatDescription?
    private var sessionStarted = false
    private var writtenFrames: Int64 = 0
    private var isClosed = false
    private var rmsPeak: Float = 0

    public init(
        outputURL: URL,
        inputSampleRate: Double,
        inputChannels: Int = 1,
        config: AudioCaptureConfig = .standard48kbpsAAC,
        fragmentIntervalSeconds: TimeInterval = 10.0
    ) throws {
        self.outputURL = outputURL
        self.inputSampleRate = max(8_000, inputSampleRate)
        self.inputChannels = max(1, min(2, inputChannels))
        self.config = config
        self.fragmentIntervalSeconds = max(1.0, fragmentIntervalSeconds)

        let fm = FileManager.default
        try AudioFileProtectionHelper.createProtectedDirectory(at: outputURL.deletingLastPathComponent())
        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        writer.movieFragmentInterval = CMTime(seconds: self.fragmentIntervalSeconds, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false

        var asbd = AudioStreamBasicDescription(
            mSampleRate: self.inputSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size * self.inputChannels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size * self.inputChannels),
            mChannelsPerFrame: UInt32(self.inputChannels),
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var desc: CMAudioFormatDescription?
        let descStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        guard descStatus == noErr, let formatDesc = desc else {
            throw NSError(
                domain: "FragmentedM4ASegmentWriter",
                code: Int(descStatus),
                userInfo: [NSLocalizedDescriptionKey: uiText("無法建立音訊格式描述（OSStatus {0}）。", descStatus)]
            )
        }

        // macOS/iOS AAC encoder supports 48kbps mono; ensure >= 64kbps if stereo > 24kHz.
        let outChannels = max(1, min(2, config.channelCount))
        let outRate = Double(config.sampleRateHz)
        let effectiveBitrate = (outChannels == 2 && outRate > 24_000 && config.bitrateBps < 64_000)
            ? 64_000
            : config.bitrateBps

        let aacSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: outRate,
            AVNumberOfChannelsKey: outChannels,
            AVEncoderBitRateKey: effectiveBitrate
        ]

        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings, sourceFormatHint: formatDesc)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw NSError(
                domain: "FragmentedM4ASegmentWriter",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: uiText("AVAssetWriter 無法加入 AAC 音訊軌道。")]
            )
        }
        writer.add(input)

        guard writer.startWriting() else {
            throw writer.error ?? NSError(
                domain: "FragmentedM4ASegmentWriter",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: uiText("AVAssetWriter 啟動寫入失敗。")]
            )
        }
        AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: outputURL)

        self.assetWriter = writer
        self.audioInput = input
        self.formatDescription = formatDesc
    }

    public var writtenDurationSeconds: TimeInterval {
        lock.withLock {
            Double(writtenFrames) / inputSampleRate
        }
    }

    public var framesWrittenCount: Int64 {
        lock.withLock { writtenFrames }
    }

    public var peakRMS: Float {
        lock.withLock { rmsPeak }
    }

    public var isHealthy: Bool {
        lock.withLock {
            !isClosed && (assetWriter?.status == .writing)
        }
    }

    /// Appends interleaved Float32 PCM samples matching `inputChannels` and `inputSampleRate`.
    @discardableResult
    public func append(interleavedFloatSamples samples: [Float]) -> Float {
        let frameCount = samples.count / inputChannels
        guard frameCount > 0 else { return 0 }

        var sumSq: Double = 0
        for s in samples {
            let d = Double(s)
            sumSq += d * d
        }
        let rms = Float(sqrt(sumSq / Double(samples.count)))

        lock.lock()
        defer { lock.unlock() }
        guard !isClosed,
              let writer = assetWriter,
              let input = audioInput,
              let formatDesc = formatDescription,
              writer.status == .writing else {
            return rms
        }

        if rms > rmsPeak { rmsPeak = rms }

        let pts = CMTime(value: writtenFrames, timescale: CMTimeScale(inputSampleRate.rounded()))
        if !sessionStarted {
            writer.startSession(atSourceTime: .zero)
            sessionStarted = true
        }

        guard input.isReadyForMoreMediaData else { return rms }

        let byteCount = frameCount * inputChannels * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let block = blockBuffer else { return rms }

        let copyStatus = samples.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return rms }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(inputSampleRate.rounded())),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let readySample = sampleBuffer else { return rms }

        if input.append(readySample) {
            writtenFrames += Int64(frameCount)
        }
        return rms
    }

    /// Convenience helper extracting mono/stereo interleaved Float32 samples from an `AVAudioPCMBuffer`.
    @discardableResult
    public func append(pcmBuffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(pcmBuffer.frameLength)
        let srcChannels = Int(pcmBuffer.format.channelCount)
        guard frames > 0, srcChannels > 0 else { return 0 }

        var out = [Float](repeating: 0, count: frames * inputChannels)
        if let floatData = pcmBuffer.floatChannelData {
            if pcmBuffer.format.isInterleaved {
                let ptr = floatData[0]
                if srcChannels == inputChannels {
                    out.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress?.update(from: ptr, count: frames * inputChannels)
                    }
                } else {
                    for f in 0..<frames {
                        if inputChannels == 1 {
                            var sum: Float = 0
                            for ch in 0..<srcChannels { sum += ptr[f * srcChannels + ch] }
                            out[f] = sum / Float(srcChannels)
                        } else {
                            for ch in 0..<inputChannels {
                                out[f * inputChannels + ch] = ptr[f * srcChannels + min(ch, srcChannels - 1)]
                            }
                        }
                    }
                }
            } else {
                for f in 0..<frames {
                    if inputChannels == 1 {
                        var sum: Float = 0
                        for ch in 0..<srcChannels { sum += floatData[ch][f] }
                        out[f] = sum / Float(srcChannels)
                    } else {
                        for ch in 0..<inputChannels {
                            out[f * inputChannels + ch] = floatData[min(ch, srcChannels - 1)][f]
                        }
                    }
                }
            }
        } else if let int16Data = pcmBuffer.int16ChannelData {
            let scale: Float = 1.0 / Float(Int16.max)
            if pcmBuffer.format.isInterleaved {
                let ptr = int16Data[0]
                for f in 0..<frames {
                    if inputChannels == 1 {
                        var sum: Float = 0
                        for ch in 0..<srcChannels { sum += Float(ptr[f * srcChannels + ch]) * scale }
                        out[f] = sum / Float(srcChannels)
                    } else {
                        for ch in 0..<inputChannels {
                            out[f * inputChannels + ch] = Float(ptr[f * srcChannels + min(ch, srcChannels - 1)]) * scale
                        }
                    }
                }
            } else {
                for f in 0..<frames {
                    if inputChannels == 1 {
                        var sum: Float = 0
                        for ch in 0..<srcChannels { sum += Float(int16Data[ch][f]) * scale }
                        out[f] = sum / Float(srcChannels)
                    } else {
                        for ch in 0..<inputChannels {
                            out[f * inputChannels + ch] = Float(int16Data[min(ch, srcChannels - 1)][f]) * scale
                        }
                    }
                }
            }
        } else {
            return 0
        }

        return append(interleavedFloatSamples: out)
    }

    public func finish() async -> (durationSeconds: TimeInterval, byteSize: Int64, rmsPeak: Float) {
        let state: (writer: AVAssetWriter?, input: AVAssetWriterInput?, started: Bool, frames: Int64, peak: Float) = lock.withLock {
            if isClosed {
                return (nil, nil, false, writtenFrames, rmsPeak)
            }
            isClosed = true
            let w = assetWriter
            let i = audioInput
            let s = sessionStarted
            assetWriter = nil
            audioInput = nil
            formatDescription = nil
            return (w, i, s, writtenFrames, rmsPeak)
        }

        let duration = Double(state.frames) / inputSampleRate
        guard let writer = state.writer else {
            let size = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            return (duration, size, state.peak)
        }

        if state.started && writer.status == .writing {
            state.input?.markAsFinished()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                writer.finishWriting {
                    continuation.resume()
                }
            }
        } else if writer.status == .writing {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
        }

        AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: outputURL)
        let size = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        return (duration, size, state.peak)
    }
}

/// Coordinates rolling 3-to-5-minute fragmented `.m4a` segments inside a persistent crash-safe session
/// folder. Automatically rotates segments seamlessly without dropping audio and updates `session.json`
/// after every sealed segment.
public final class RollingSegmentedAudioWriter: @unchecked Sendable {
    public let sessionStore: SegmentedAudioSessionStore
    public let sessionDirectoryURL: URL
    public let config: AudioCaptureConfig
    public let segmentDurationSeconds: TimeInterval
    public let fragmentIntervalSeconds: TimeInterval

    private let lock = NSLock()
    private let finalizeQueue = DispatchQueue(label: "dev.olk.sonleaf.segment.finalize", qos: .utility)
    private var manifest: RecordingSessionManifest
    private var currentWriter: FragmentedM4ASegmentWriter?
    private var currentSegmentIndex: Int = 0
    private var activeInputSampleRate: Double
    private var activeInputChannels: Int
    private var sealedDurationSeconds: TimeInterval = 0
    private var peakRMSOverall: Float = 0
    private var totalFramesWritten: Int64 = 0
    private var isStopped: Bool = false
    private var pendingFinalizations: [Task<Void, Never>] = []

    public var onSegmentSealed: (@Sendable (URL, Int, TimeInterval) -> Void)?

    public init(
        stagingRootURL: URL,
        sessionID: String = UUID().uuidString,
        title: String,
        meetingApp: String,
        sourceTag: String,
        startedAt: Date = Date(),
        inputSampleRate: Double,
        inputChannels: Int = 1,
        config: AudioCaptureConfig = .standard48kbpsAAC,
        segmentDurationSeconds: TimeInterval = 180,
        fragmentIntervalSeconds: TimeInterval = 10.0
    ) throws {
        self.sessionStore = SegmentedAudioSessionStore(rootDirectoryURL: stagingRootURL)
        let created = try sessionStore.createSession(
            sessionID: sessionID,
            title: title,
            meetingApp: meetingApp,
            sourceTag: sourceTag,
            startedAt: startedAt,
            segmentIntervalSeconds: segmentDurationSeconds
        )
        self.sessionDirectoryURL = created.directoryURL
        self.manifest = created.manifest
        self.config = config
        self.segmentDurationSeconds = max(1.0, segmentDurationSeconds)
        self.fragmentIntervalSeconds = max(1.0, fragmentIntervalSeconds)
        self.activeInputSampleRate = max(8_000, inputSampleRate)
        self.activeInputChannels = max(1, min(2, inputChannels))

        try openNextSegmentLocked(sampleRate: self.activeInputSampleRate, channels: self.activeInputChannels)
    }

    public var totalElapsedSeconds: TimeInterval {
        lock.withLock {
            sealedDurationSeconds + (currentWriter?.writtenDurationSeconds ?? 0)
        }
    }

    public var totalFramesCaptured: Int64 {
        lock.withLock { totalFramesWritten }
    }

    public var sealedSegmentCount: Int {
        lock.withLock { manifest.segments.filter(\.finalized).count }
    }

    public var overallPeakRMS: Float {
        lock.withLock { peakRMSOverall }
    }

    public func updateMetadata(title: String? = nil, meetingApp: String? = nil) {
        let updated: RecordingSessionManifest = lock.withLock {
            if let title { manifest.title = title }
            if let meetingApp { manifest.meetingApp = meetingApp }
            manifest.updatedAtEpoch = Date().timeIntervalSince1970
            return manifest
        }
        try? sessionStore.saveManifest(updated, in: sessionDirectoryURL)
    }

    /// Appends an `AVAudioPCMBuffer`, automatically rotating segments when reaching `segmentDurationSeconds`
    /// or when hardware sample rate / channel count changes (e.g., Bluetooth headset switch).
    @discardableResult
    public func append(pcmBuffer: AVAudioPCMBuffer) -> Float {
        let sr = pcmBuffer.format.sampleRate
        let ch = max(1, min(2, Int(pcmBuffer.format.channelCount)))
        guard sr > 0, pcmBuffer.frameLength > 0 else { return 0 }

        var writerToUse: FragmentedM4ASegmentWriter?
        lock.lock()
        if !isStopped {
            let needsFormatSwitch = abs(sr - activeInputSampleRate) > 1.0 || ch != activeInputChannels
            let needsRotation = (currentWriter == nil)
                || (currentWriter?.isHealthy == false)
                || ((currentWriter?.writtenDurationSeconds ?? 0) >= segmentDurationSeconds)
            if needsFormatSwitch || needsRotation {
                rotateLocked(newSampleRate: sr, newChannels: ch)
            }
            writerToUse = currentWriter
        }
        lock.unlock()

        guard let writer = writerToUse else { return 0 }
        let rms = writer.append(pcmBuffer: pcmBuffer)
        lock.lock()
        totalFramesWritten += Int64(pcmBuffer.frameLength)
        if rms > peakRMSOverall { peakRMSOverall = rms }
        lock.unlock()
        return rms
    }

    /// Appends interleaved Float32 samples at the specified sample rate and channel count.
    @discardableResult
    public func append(interleavedFloatSamples samples: [Float], sampleRate: Double, channels: Int = 1) -> Float {
        let sr = max(8_000, sampleRate)
        let ch = max(1, min(2, channels))
        let frameCount = samples.count / ch
        guard frameCount > 0 else { return 0 }

        var writerToUse: FragmentedM4ASegmentWriter?
        lock.lock()
        if !isStopped {
            let needsFormatSwitch = abs(sr - activeInputSampleRate) > 1.0 || ch != activeInputChannels
            let needsRotation = (currentWriter == nil)
                || (currentWriter?.isHealthy == false)
                || ((currentWriter?.writtenDurationSeconds ?? 0) >= segmentDurationSeconds)
            if needsFormatSwitch || needsRotation {
                rotateLocked(newSampleRate: sr, newChannels: ch)
            }
            writerToUse = currentWriter
        }
        lock.unlock()

        guard let writer = writerToUse else { return 0 }
        let rms = writer.append(interleavedFloatSamples: samples)
        lock.lock()
        totalFramesWritten += Int64(frameCount)
        if rms > peakRMSOverall { peakRMSOverall = rms }
        lock.unlock()
        return rms
    }

    /// Forces the currently open segment to seal immediately (e.g., when an audio interruption begins)
    /// without marking the session closed, so prior audio is 100% finalized on disk.
    public func sealCurrentSegmentNow() async {
        let sealedTask: Task<Void, Never>? = lock.withLock {
            guard !isStopped, let active = currentWriter else { return nil }
            let idx = currentSegmentIndex
            currentWriter = nil
            currentSegmentIndex += 1
            return scheduleFinalizeLocked(writer: active, segmentIndex: idx)
        }
        if let sealedTask {
            await sealedTask.value
        }
    }

    /// Closes the recording session, waits for all segments to finalize, and stitches them into `outputURL`.
    public func finishAndStitch(to outputURL: URL) async throws -> StitchedAudioResult {
        let (finalWriter, finalIndex, pendingTasks): (FragmentedM4ASegmentWriter?, Int, [Task<Void, Never>]) = lock.withLock {
            isStopped = true
            let w = currentWriter
            let idx = currentSegmentIndex
            currentWriter = nil
            let tasks = pendingFinalizations
            pendingFinalizations.removeAll()
            return (w, idx, tasks)
        }

        if let finalWriter {
            let summary = await finalWriter.finish()
            recordFinalizedSegment(index: finalIndex, url: finalWriter.outputURL, duration: summary.durationSeconds, byteSize: summary.byteSize)
        }

        for task in pendingTasks {
            await task.value
        }

        let closedManifest: RecordingSessionManifest = lock.withLock {
            manifest.isActive = false
            manifest.updatedAtEpoch = Date().timeIntervalSince1970
            return manifest
        }
        try? sessionStore.saveManifest(closedManifest, in: sessionDirectoryURL)

        let segments = sessionStore.listSegmentURLs(in: sessionDirectoryURL)
        return try await CoreAudioSegmentStitcher.stitchSegments(
            segments,
            outputURL: outputURL,
            config: config
        )
    }

    private func openNextSegmentLocked(sampleRate: Double, channels: Int) throws {
        let url = sessionStore.segmentURL(in: sessionDirectoryURL, index: currentSegmentIndex, fileExtension: "m4a")
        let writer = try FragmentedM4ASegmentWriter(
            outputURL: url,
            inputSampleRate: sampleRate,
            inputChannels: channels,
            config: config,
            fragmentIntervalSeconds: fragmentIntervalSeconds
        )
        activeInputSampleRate = sampleRate
        activeInputChannels = channels
        currentWriter = writer
        let entry = RecordedSegmentEntry(
            index: currentSegmentIndex,
            fileName: url.lastPathComponent,
            durationSeconds: 0,
            byteSize: 0,
            createdAtEpoch: Date().timeIntervalSince1970,
            finalized: false
        )
        manifest.segments.removeAll { $0.index == currentSegmentIndex }
        manifest.segments.append(entry)
        manifest.updatedAtEpoch = Date().timeIntervalSince1970
        let snap = manifest
        finalizeQueue.async { [sessionStore, sessionDirectoryURL] in
            try? sessionStore.saveManifest(snap, in: sessionDirectoryURL)
        }
    }

    private func rotateLocked(newSampleRate: Double, newChannels: Int) {
        if let oldWriter = currentWriter {
            let oldIdx = currentSegmentIndex
            currentWriter = nil
            currentSegmentIndex += 1
            let task = scheduleFinalizeLocked(writer: oldWriter, segmentIndex: oldIdx)
            pendingFinalizations.append(task)
        }
        try? openNextSegmentLocked(sampleRate: newSampleRate, channels: newChannels)
    }

    private func scheduleFinalizeLocked(writer: FragmentedM4ASegmentWriter, segmentIndex: Int) -> Task<Void, Never> {
        let durEstimate = writer.writtenDurationSeconds
        sealedDurationSeconds += durEstimate
        return Task.detached(priority: .utility) { [weak self] in
            let summary = await writer.finish()
            guard let self else { return }
            self.recordFinalizedSegment(
                index: segmentIndex,
                url: writer.outputURL,
                duration: summary.durationSeconds,
                byteSize: summary.byteSize
            )
            if summary.byteSize > 0 {
                self.onSegmentSealed?(writer.outputURL, segmentIndex, summary.durationSeconds)
            }
        }
    }

    private func recordFinalizedSegment(index: Int, url: URL, duration: TimeInterval, byteSize: Int64) {
        let updated: RecordingSessionManifest = lock.withLock {
            if let i = manifest.segments.firstIndex(where: { $0.index == index }) {
                manifest.segments[i].durationSeconds = duration
                manifest.segments[i].byteSize = byteSize
                manifest.segments[i].finalized = byteSize > 0
            } else if byteSize > 0 {
                manifest.segments.append(RecordedSegmentEntry(
                    index: index,
                    fileName: url.lastPathComponent,
                    durationSeconds: duration,
                    byteSize: byteSize,
                    createdAtEpoch: Date().timeIntervalSince1970,
                    finalized: true
                ))
            }
            manifest.updatedAtEpoch = Date().timeIntervalSince1970
            return manifest
        }
        try? sessionStore.saveManifest(updated, in: sessionDirectoryURL)
    }
}
#endif


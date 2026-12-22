import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio
import CoreGraphics
import CoreMedia
import CryptoKit
import ScreenCaptureKit
import ServiceManagement
import AppKit
import MeetingRecorderCore
import MeetingRecorderKit

public enum AppSandboxEnvironment {
    public static var isSandboxed: Bool {
        true
    }
}

public enum ExternalAudioImporter {
    /// Copies a user-selected external audio file into a temporary staging file before
    /// invoking `AudioStorageManager.saveAudioFile`, ensuring the original file is never deleted.
    public static func importSafely(
        from externalURL: URL,
        storageManager: AudioStorageManager,
        title: String,
        source: AudioSourceMode = .externalMic,
        date: Date = Date()
    ) throws -> SavedAudioArchiveResult {
        let didStart = externalURL.startAccessingSecurityScopedResource()
        defer {
            if didStart {
                externalURL.stopAccessingSecurityScopedResource()
            }
        }
        let ext = externalURL.pathExtension.isEmpty ? "m4a" : externalURL.pathExtension.lowercased()
        let stagingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-import-\(UUID().uuidString).\(ext)", isDirectory: false)
        do {
            try FileManager.default.copyItem(at: externalURL, to: stagingURL)
        } catch {
            throw AppStoreError.storagePermissionDenied(uiText("無法讀取匯入的音訊檔案：{0}", error.localizedDescription))
        }
        do {
            return try storageManager.saveAudioFile(
                from: stagingURL,
                title: title,
                sourceTag: source.sourceTag,
                date: date
            )
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            throw error
        }
    }
}

public enum AudioCaptureError: Error, LocalizedError, Sendable {
    case invalidInput(String)
    case fileNotFound(String)
    case deviceNotFound(String)
    case permissionDenied(String)
    case backendFailure(String)
    case encodingFailure(String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let msg): return msg
        case .fileNotFound(let msg): return msg
        case .deviceNotFound(let msg): return msg
        case .permissionDenied(let msg): return msg
        case .backendFailure(let msg): return msg
        case .encodingFailure(let msg): return msg
        }
    }
}

public struct AudioCaptureRequest: Sendable {
    public let source: AudioSourceMode
    public let outputURL: URL
    public let encoding: AudioEncodingConfig
    public let durationSeconds: Double?
    public let inputFileURL: URL?
    public let syntheticTone: Bool
    public let deviceQuery: String?

    public init(
        source: AudioSourceMode,
        outputURL: URL,
        encoding: AudioEncodingConfig = AudioEncodingConfig(),
        durationSeconds: Double? = nil,
        inputFileURL: URL? = nil,
        syntheticTone: Bool = false,
        deviceQuery: String? = nil
    ) {
        self.source = source
        self.outputURL = outputURL
        self.encoding = encoding
        self.durationSeconds = durationSeconds
        self.inputFileURL = inputFileURL
        self.syntheticTone = syntheticTone
        self.deviceQuery = deviceQuery
    }
}

public struct AudioCaptureResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let source: String
    public let sourceLabel: String
    public let sourceTag: String
    public let outputPath: String
    public let format: String
    public let bitrateBps: Int
    public let sampleRateHz: Double
    public let channelCount: Int
    public let durationSeconds: Double
    public let fileSizeBytes: Int64
    public let rmsPeak: Float
    public let deviceUsed: String?
    public let backend: String

    public init(
        ok: Bool = true,
        source: AudioSourceMode,
        outputPath: String,
        encoding: AudioEncodingConfig,
        durationSeconds: Double,
        fileSizeBytes: Int64,
        rmsPeak: Float,
        deviceUsed: String?,
        backend: String
    ) {
        self.ok = ok
        self.source = source.rawValue
        self.sourceLabel = source.displayName
        self.sourceTag = source.sourceTag
        self.outputPath = outputPath
        self.format = encoding.format.rawValue
        self.bitrateBps = encoding.bitrateBps
        self.sampleRateHz = encoding.sampleRateHz
        self.channelCount = encoding.channelCount
        self.durationSeconds = durationSeconds
        self.fileSizeBytes = fileSizeBytes
        self.rmsPeak = rmsPeak
        self.deviceUsed = deviceUsed
        self.backend = backend
    }
}

public enum AudioPCMUtils {
    public static func computeRMS(samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Double = 0
        for sample in samples {
            let d = Double(sample)
            sumSq += d * d
        }
        return Float(sqrt(sumSq / Double(samples.count)))
    }

    public static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frameLength > 0, channels > 0, let channelData = buffer.floatChannelData else {
            return 0
        }
        var sumSq: Double = 0
        var total = 0
        for ch in 0..<channels {
            let ptr = channelData[ch]
            for i in 0..<frameLength {
                let d = Double(ptr[i])
                sumSq += d * d
            }
            total += frameLength
        }
        guard total > 0 else { return 0 }
        return Float(sqrt(sumSq / Double(total)))
    }

    public static func extractInterleavedFloats(from buffer: AVAudioPCMBuffer, targetChannels: Int) -> [Float] {
        let frames = Int(buffer.frameLength)
        let srcChannels = Int(buffer.format.channelCount)
        guard frames > 0, srcChannels > 0 else { return [] }

        if let floatData = buffer.floatChannelData {
            if buffer.format.isInterleaved && srcChannels == targetChannels {
                let count = frames * targetChannels
                return Array(UnsafeBufferPointer(start: floatData[0], count: count))
            }
            var out = [Float](repeating: 0, count: frames * targetChannels)
            if buffer.format.isInterleaved {
                let ptr = floatData[0]
                for f in 0..<frames {
                    if targetChannels == 1 && srcChannels > 1 {
                        var sum: Float = 0
                        for ch in 0..<srcChannels { sum += ptr[f * srcChannels + ch] }
                        out[f] = sum / Float(srcChannels)
                    } else {
                        for ch in 0..<targetChannels {
                            let srcCh = min(ch, srcChannels - 1)
                            out[f * targetChannels + ch] = ptr[f * srcChannels + srcCh]
                        }
                    }
                }
            } else {
                for f in 0..<frames {
                    if targetChannels == 1 && srcChannels > 1 {
                        var sum: Float = 0
                        for ch in 0..<srcChannels { sum += floatData[ch][f] }
                        out[f] = sum / Float(srcChannels)
                    } else {
                        for ch in 0..<targetChannels {
                            let srcCh = min(ch, srcChannels - 1)
                            out[f * targetChannels + ch] = floatData[srcCh][f]
                        }
                    }
                }
            }
            return out
        }

        if let int16Data = buffer.int16ChannelData {
            var out = [Float](repeating: 0, count: frames * targetChannels)
            let scale: Float = 1.0 / Float(Int16.max)
            if buffer.format.isInterleaved {
                let ptr = int16Data[0]
                for f in 0..<frames {
                    for ch in 0..<targetChannels {
                        let srcCh = min(ch, srcChannels - 1)
                        out[f * targetChannels + ch] = Float(ptr[f * srcChannels + srcCh]) * scale
                    }
                }
            } else {
                for f in 0..<frames {
                    for ch in 0..<targetChannels {
                        let srcCh = min(ch, srcChannels - 1)
                        out[f * targetChannels + ch] = Float(int16Data[srcCh][f]) * scale
                    }
                }
            }
            return out
        }

        return []
    }

    public static func extractInterleavedFloats(from sampleBuffer: CMSampleBuffer, targetChannels: Int) -> (samples: [Float], sampleRate: Double)? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
        else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return ([], asbd.mSampleRate) }

        var blockBuffer: CMBlockBuffer?
        var audioBufferListSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &audioBufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard audioBufferListSize > 0 else { return nil }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: audioBufferListSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }
        let ablPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: audioBufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let srcChannels = max(Int(asbd.mChannelsPerFrame), 1)

        var out = [Float](repeating: 0, count: numFrames * targetChannels)

        if isFloat && asbd.mBitsPerChannel == 32 {
            if isNonInterleaved {
                for f in 0..<numFrames {
                    if targetChannels == 1 && srcChannels > 1 {
                        var sum: Float = 0
                        var active = 0
                        for ch in 0..<min(srcChannels, buffers.count) {
                            if let data = buffers[ch].mData {
                                let ptr = data.assumingMemoryBound(to: Float.self)
                                let available = Int(buffers[ch].mDataByteSize) / MemoryLayout<Float>.size
                                if f < available {
                                    sum += ptr[f]
                                    active += 1
                                }
                            }
                        }
                        out[f] = active > 0 ? (sum / Float(active)) : 0
                    } else {
                        for ch in 0..<targetChannels {
                            let bufIndex = min(ch, buffers.count - 1)
                            guard let data = buffers[bufIndex].mData else { continue }
                            let ptr = data.assumingMemoryBound(to: Float.self)
                            let available = Int(buffers[bufIndex].mDataByteSize) / MemoryLayout<Float>.size
                            if f < available {
                                out[f * targetChannels + ch] = ptr[f]
                            }
                        }
                    }
                }
            } else if let data = buffers[0].mData {
                let ptr = data.assumingMemoryBound(to: Float.self)
                let totalFloats = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                let availableFrames = min(numFrames, totalFloats / srcChannels)
                for f in 0..<availableFrames {
                    if targetChannels == 1 && srcChannels > 1 {
                        var sum: Float = 0
                        for ch in 0..<srcChannels { sum += ptr[f * srcChannels + ch] }
                        out[f] = sum / Float(srcChannels)
                    } else {
                        for ch in 0..<targetChannels {
                            let srcCh = min(ch, srcChannels - 1)
                            out[f * targetChannels + ch] = ptr[f * srcChannels + srcCh]
                        }
                    }
                }
            }
            return (out, asbd.mSampleRate)
        }

        // Signed 16-bit integer fallback
        if !isFloat && asbd.mBitsPerChannel == 16 {
            let scale: Float = 1.0 / Float(Int16.max)
            if isNonInterleaved {
                for ch in 0..<targetChannels {
                    let bufIndex = min(ch, buffers.count - 1)
                    guard let data = buffers[bufIndex].mData else { continue }
                    let ptr = data.assumingMemoryBound(to: Int16.self)
                    let available = min(numFrames, Int(buffers[bufIndex].mDataByteSize) / MemoryLayout<Int16>.size)
                    for f in 0..<available {
                        out[f * targetChannels + ch] = Float(ptr[f]) * scale
                    }
                }
            } else if let data = buffers[0].mData {
                let ptr = data.assumingMemoryBound(to: Int16.self)
                let totalShorts = Int(buffers[0].mDataByteSize) / MemoryLayout<Int16>.size
                let availableFrames = min(numFrames, totalShorts / srcChannels)
                for f in 0..<availableFrames {
                    for ch in 0..<targetChannels {
                        let srcCh = min(ch, srcChannels - 1)
                        out[f * targetChannels + ch] = Float(ptr[f * srcChannels + srcCh]) * scale
                    }
                }
            }
            return (out, asbd.mSampleRate)
        }

        return nil
    }

    public static func resampleInterleavedFloat(
        samples: [Float],
        fromRate: Double,
        toRate: Double,
        channels: Int
    ) -> [Float] {
        guard !samples.isEmpty, fromRate > 0, toRate > 0, abs(fromRate - toRate) > 1.0 else {
            return samples
        }
        let srcFrames = samples.count / channels
        guard srcFrames > 1 else { return samples }
        let ratio = toRate / fromRate
        let dstFrames = max(Int(Double(srcFrames) * ratio), 1)
        var out = [Float](repeating: 0, count: dstFrames * channels)
        for df in 0..<dstFrames {
            let srcPos = Double(df) / ratio
            let idx0 = min(Int(srcPos), srcFrames - 1)
            let idx1 = min(idx0 + 1, srcFrames - 1)
            let frac = Float(srcPos - Double(idx0))
            for ch in 0..<channels {
                let a = samples[idx0 * channels + ch]
                let b = samples[idx1 * channels + ch]
                out[df * channels + ch] = a + (b - a) * frac
            }
        }
        return out
    }
}

/// Thread-safe audio writer supporting crash-safe fragmented rolling `.m4a` (10s `movieFragmentInterval`
/// + 5-min sealed segments when `sessionStagingRootURL` is supplied) as well as direct `.m4a`/`.wav`.
public final class AudioSampleFileWriter: @unchecked Sendable {
    public let outputURL: URL
    public let encoding: AudioEncodingConfig

    private let lock = NSLock()
    private var audioFile: AVAudioFile?
    private var rollingWriter: RollingSegmentedAudioWriter?
    private let preview: LiveAudioFeed?
    private let pcmFormat: AVAudioFormat
    private var framesWritten: Int64 = 0
    private var rmsPeak: Float = 0
    private var isFinished = false

    public init(
        outputURL: URL,
        encoding: AudioEncodingConfig,
        sessionStagingRootURL: URL? = nil,
        sessionTitle: String? = nil,
        sessionMeetingApp: String? = nil,
        sessionSourceTag: String = "audio",
        sessionStartedAt: Date = Date(),
        segmentDurationSeconds: TimeInterval = 300.0,
        preview: LiveAudioFeed? = nil
    ) throws {
        self.preview = preview
        self.outputURL = outputURL
        self.encoding = encoding

        let parent = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: encoding.sampleRateHz,
            channels: AVAudioChannelCount(encoding.channelCount),
            interleaved: false
        ) else {
            throw AudioCaptureError.encodingFailure("Unable to construct AVAudioFormat for \(encoding.sampleRateHz) Hz / \(encoding.channelCount) ch.")
        }
        self.pcmFormat = format

        switch encoding.format {
        case .wav:
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: encoding.sampleRateHz,
                AVNumberOfChannelsKey: encoding.channelCount,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            self.audioFile = try AVAudioFile(
                forWriting: outputURL,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )

        case .m4a:
            // macOS AAC encoder requires >= 64 kbps for 48 kHz stereo; 48 kbps works natively for mono or <= 24 kHz stereo.
            let effectiveBitrate: Int
            if encoding.channelCount == 2 && encoding.sampleRateHz > 24_000 && encoding.bitrateBps < 64_000 {
                effectiveBitrate = 64_000
            } else {
                effectiveBitrate = encoding.bitrateBps
            }

            if let stagingRoot = sessionStagingRootURL {
                let captureCfg = AudioCaptureConfig(
                    bitrateBps: effectiveBitrate,
                    sampleRateHz: Int(encoding.sampleRateHz.rounded()),
                    channelCount: encoding.channelCount
                )
                self.rollingWriter = try RollingSegmentedAudioWriter(
                    stagingRootURL: stagingRoot,
                    title: sessionTitle ?? outputURL.deletingPathExtension().lastPathComponent,
                    meetingApp: sessionMeetingApp ?? "",
                    sourceTag: sessionSourceTag,
                    startedAt: sessionStartedAt,
                    inputSampleRate: encoding.sampleRateHz,
                    inputChannels: encoding.channelCount,
                    config: captureCfg,
                    segmentDurationSeconds: segmentDurationSeconds,
                    fragmentIntervalSeconds: 10.0
                )
            } else {
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: encoding.sampleRateHz,
                    AVNumberOfChannelsKey: encoding.channelCount,
                    AVEncoderBitRateKey: effectiveBitrate
                ]
                self.audioFile = try AVAudioFile(
                    forWriting: outputURL,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
            }
        }
    }

    public var stagingSessionDirectoryURL: URL? {
        rollingWriter?.sessionDirectoryURL
    }

    public func updateSessionMetadata(title: String? = nil, meetingApp: String? = nil) {
        rollingWriter?.updateMetadata(title: title, meetingApp: meetingApp)
    }

    @discardableResult
    public func append(interleavedFloatSamples samples: [Float], sourceSampleRate: Double? = nil) throws -> Float {
        guard !samples.isEmpty else { return 0 }

        if let rolling = lock.withLock({ isFinished ? nil : rollingWriter }) {
            let sr = sourceSampleRate ?? encoding.sampleRateHz
            let frameCount = samples.count / max(1, encoding.channelCount)
            guard frameCount > 0 else { return 0 }
            let rms = rolling.append(
                interleavedFloatSamples: samples,
                sampleRate: sr,
                channels: encoding.channelCount
            )
            lock.withLock {
                if rms > rmsPeak { rmsPeak = rms }
                framesWritten += Int64(frameCount)
            }
            // Only mirror the already mixed, recorded signal. Never run speech on the writer thread.
            if encoding.channelCount == 1 { preview?.offer(samples, rate: sr) }
            return rms
        }

        let normalizedSamples: [Float]
        if let srcRate = sourceSampleRate, abs(srcRate - encoding.sampleRateHz) > 1.0 {
            normalizedSamples = AudioPCMUtils.resampleInterleavedFloat(
                samples: samples,
                fromRate: srcRate,
                toRate: encoding.sampleRateHz,
                channels: encoding.channelCount
            )
        } else {
            normalizedSamples = samples
        }
        let rms = AudioPCMUtils.computeRMS(samples: normalizedSamples)

        let frameCount = normalizedSamples.count / encoding.channelCount
        guard frameCount > 0 else { return rms }

        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(frameCount)) else {
            throw AudioCaptureError.encodingFailure("Unable to allocate PCM buffer.")
        }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
        if let channelData = pcmBuffer.floatChannelData {
            if encoding.channelCount == 1 {
                let dst = channelData[0]
                normalizedSamples.withUnsafeBufferPointer { src in
                    dst.update(from: src.baseAddress!, count: frameCount)
                }
            } else {
                for ch in 0..<encoding.channelCount {
                    let dst = channelData[ch]
                    for f in 0..<frameCount {
                        dst[f] = normalizedSamples[f * encoding.channelCount + ch]
                    }
                }
            }
        }

        return try lock.withLock {
            guard !isFinished, let audioFile else { return rms }
            if rms > rmsPeak { rmsPeak = rms }
            try audioFile.write(from: pcmBuffer)
            framesWritten += Int64(frameCount)
            return rms
        }
    }

    public var framesCapturedCount: Int64 {
        lock.withLock { framesWritten }
    }

    private func takeFinishSnapshot() -> (framesWritten: Int64, durationSeconds: Double, rmsPeak: Float, rolling: RollingSegmentedAudioWriter?) {
        lock.withLock {
            isFinished = true
            let rw = self.rollingWriter
            self.rollingWriter = nil
            self.audioFile = nil
            let dur = rw?.totalElapsedSeconds ?? (Double(framesWritten) / encoding.sampleRateHz)
            return (framesWritten, dur, rmsPeak, rw)
        }
    }

    public func finish() async throws -> (durationSeconds: Double, fileSizeBytes: Int64, rmsPeak: Float) {
        let snap = takeFinishSnapshot()
        preview?.finish()
        if let rolling = snap.rolling {
            guard snap.framesWritten > 0 else {
                rolling.sessionStore.removeSessionDirectory(rolling.sessionDirectoryURL)
                throw AudioCaptureError.backendFailure("No audio samples were captured before stopping.")
            }
            let stitched = try await rolling.finishAndStitch(to: outputURL)
            // Zero-loss invariant: delete session staging directory ONLY after stitched output is verified
            if stitched.byteSize > 0 && FileManager.default.fileExists(atPath: outputURL.path) {
                rolling.sessionStore.removeSessionDirectory(rolling.sessionDirectoryURL)
            }
            return (stitched.durationSeconds, stitched.byteSize, max(snap.rmsPeak, rolling.overallPeakRMS))
        }
        if snap.framesWritten == 0 {
            throw AudioCaptureError.backendFailure("No audio samples were captured before stopping.")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        return (snap.durationSeconds, size, snap.rmsPeak)
    }
}

// MARK: - Deterministic TCC-Free Test & Mock File Backends

public struct TestToneAudioBackend: Sendable {
    public let backendIdentifier = "synthetic-tone"

    public init() {}

    public func capture(
        request: AudioCaptureRequest,
        levelHandler: (@Sendable (Float) -> Void)? = nil
    ) async throws -> AudioCaptureResult {
        let duration = max(request.durationSeconds ?? 1.5, 0.25)
        let sampleRate = request.encoding.sampleRateHz
        let channels = request.encoding.channelCount
        let totalFrames = Int(duration * sampleRate)
        let chunkFrames = 4096

        let writer = try AudioSampleFileWriter(outputURL: request.outputURL, encoding: request.encoding)
        var frameOffset = 0
        while frameOffset < totalFrames {
            let count = min(chunkFrames, totalFrames - frameOffset)
            var samples = [Float](repeating: 0, count: count * channels)
            for i in 0..<count {
                let t = Double(frameOffset + i) / sampleRate
                let sample: Float
                switch request.source {
                case .internalSystem:
                    sample = 0.25 * Float(sin(2.0 * .pi * 440.0 * t))
                case .externalMic:
                    sample = 0.25 * Float(sin(2.0 * .pi * 660.0 * t))
                case .combined:
                    let internalWave = 0.20 * Float(sin(2.0 * .pi * 440.0 * t))
                    let externalWave = 0.20 * Float(sin(2.0 * .pi * 660.0 * t))
                    sample = internalWave + externalWave
                }
                for ch in 0..<channels {
                    samples[i * channels + ch] = sample
                }
            }
            let rms = try writer.append(interleavedFloatSamples: samples)
            levelHandler?(rms)
            frameOffset += count
        }

        let summary = try await writer.finish()
        return AudioCaptureResult(
            source: request.source,
            outputPath: request.outputURL.path,
            encoding: request.encoding,
            durationSeconds: summary.durationSeconds,
            fileSizeBytes: summary.fileSizeBytes,
            rmsPeak: summary.rmsPeak,
            deviceUsed: "SyntheticToneGenerator(\(request.source.sourceTag))",
            backend: backendIdentifier
        )
    }
}

public struct MockFileAudioBackend: Sendable {
    public let backendIdentifier = "mock-file"

    public init() {}

    public func capture(
        request: AudioCaptureRequest,
        levelHandler: (@Sendable (Float) -> Void)? = nil
    ) async throws -> AudioCaptureResult {
        guard let inputURL = request.inputFileURL else {
            throw AudioCaptureError.invalidInput("MockFileAudioBackend requires --input-wav / inputFileURL.")
        }
        guard FileManager.default.fileExists(atPath: inputURL.path) else {
            throw AudioCaptureError.fileNotFound("Input audio file not found: \(inputURL.path)")
        }

        let inputFile = try AVAudioFile(forReading: inputURL)
        let processingFormat = inputFile.processingFormat
        let sourceSampleRate = processingFormat.sampleRate
        let channels = request.encoding.channelCount
        let maxFramesToRead: AVAudioFramePosition
        if let dur = request.durationSeconds, dur > 0 {
            maxFramesToRead = min(inputFile.length, AVAudioFramePosition(dur * sourceSampleRate))
        } else {
            maxFramesToRead = inputFile.length
        }
        guard maxFramesToRead > 0 else {
            throw AudioCaptureError.invalidInput("Input audio file is empty: \(inputURL.path)")
        }

        let writer = try AudioSampleFileWriter(outputURL: request.outputURL, encoding: request.encoding)
        let chunkCapacity: AVAudioFrameCount = 8192
        var remaining = maxFramesToRead

        while remaining > 0 {
            let toRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkCapacity), remaining))
            guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: toRead) else {
                throw AudioCaptureError.backendFailure("Unable to allocate read buffer.")
            }
            try inputFile.read(into: pcmBuffer, frameCount: toRead)
            let actualFrames = Int(pcmBuffer.frameLength)
            if actualFrames == 0 { break }

            let floats = AudioPCMUtils.extractInterleavedFloats(from: pcmBuffer, targetChannels: channels)
            let rms = try writer.append(interleavedFloatSamples: floats, sourceSampleRate: sourceSampleRate)
            levelHandler?(rms)
            remaining -= AVAudioFramePosition(actualFrames)
        }

        let summary = try await writer.finish()
        return AudioCaptureResult(
            source: request.source,
            outputPath: request.outputURL.path,
            encoding: request.encoding,
            durationSeconds: summary.durationSeconds,
            fileSizeBytes: summary.fileSizeBytes,
            rmsPeak: summary.rmsPeak,
            deviceUsed: "MockFile(\(inputURL.lastPathComponent))",
            backend: backendIdentifier
        )
    }
}

// MARK: - Live Recording Session (External Mic / ScreenCaptureKit Internal / Combined Mix)

public protocol LiveRecordingSession: AnyObject, Sendable {
    var backendIdentifier: String { get }
    var deviceUsed: String? { get }
    func start(levelHandler: @escaping @Sendable (Float) -> Void) async throws
    func stop() async throws -> AudioCaptureResult
}

private func setAudioUnitInputDevice(audioUnit: AudioUnit?, deviceID: AudioDeviceID) throws {
    guard let audioUnit else {
        throw AudioCaptureError.backendFailure("AVAudioEngine inputNode audioUnit is unavailable.")
    }
    var mutableID = deviceID
    let status = AudioUnitSetProperty(
        audioUnit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &mutableID,
        UInt32(MemoryLayout<AudioDeviceID>.size)
    )
    if status != noErr {
        throw AudioCaptureError.deviceNotFound("Failed to select CoreAudio device ID \(deviceID) (OSStatus \(status)).")
    }
}

public final class ExternalMicLiveSession: LiveRecordingSession, @unchecked Sendable {
    public let backendIdentifier: String
    public private(set) var deviceUsed: String?

    private let source: AudioSourceMode
    private let outputURL: URL
    private let encoding: AudioEncodingConfig
    private let deviceQuery: String?
    private let sessionStagingRootURL: URL?
    private let sessionTitle: String?
    private let sessionMeetingApp: String?
    private let sessionStartedAt: Date
    private let preview: LiveAudioFeed?

    private var engine: AVAudioEngine?
    private var writer: AudioSampleFileWriter?
    private var levelCallback: (@Sendable (Float) -> Void)?
    nonisolated(unsafe) private var configChangeObserver: NSObjectProtocol?
    private let lock = NSLock()
    private var isRunning = false
    private var isRecoveringEngine = false

    public init(
        source: AudioSourceMode = .externalMic,
        outputURL: URL,
        encoding: AudioEncodingConfig,
        deviceQuery: String? = nil,
        backendIdentifier: String = "av-audio-engine-mic",
        sessionStagingRootURL: URL? = nil,
        sessionTitle: String? = nil,
        sessionMeetingApp: String? = nil,
        sessionStartedAt: Date = Date(),
        preview: LiveAudioFeed? = nil
    ) {
        self.source = source
        self.outputURL = outputURL
        self.encoding = encoding
        self.deviceQuery = deviceQuery
        self.backendIdentifier = backendIdentifier
        self.sessionStagingRootURL = sessionStagingRootURL
        self.sessionTitle = sessionTitle
        self.sessionMeetingApp = sessionMeetingApp
        self.sessionStartedAt = sessionStartedAt
        self.preview = preview
    }

    deinit {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func start(levelHandler: @escaping @Sendable (Float) -> Void) async throws {
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if authStatus == .denied || authStatus == .restricted {
            throw AudioCaptureError.permissionDenied(uiText("尚未開啟「麥克風」權限，請於系統設定中允許「Sonleaf 聲箋」取用麥克風。"))
        }
        if authStatus == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                throw AudioCaptureError.permissionDenied(uiText("尚未取得「麥克風」錄音授權，請於系統設定中開啟「Sonleaf 聲箋」開關。"))
            }
        }

        let writer = try AudioSampleFileWriter(
            outputURL: outputURL,
            encoding: encoding,
            sessionStagingRootURL: sessionStagingRootURL,
            sessionTitle: sessionTitle,
            sessionMeetingApp: sessionMeetingApp,
            sessionSourceTag: source.sourceTag,
            sessionStartedAt: sessionStartedAt,
            preview: preview
        )
        self.levelCallback = levelHandler

        let engine = try buildAndStartMicEngine(preferredQuery: deviceQuery, writer: writer, levelHandler: levelHandler)
        setStartedState(engine: engine, writer: writer)
        installEngineConfigChangeObserver()
    }

    private func buildAndStartMicEngine(
        preferredQuery: String?,
        writer: AudioSampleFileWriter,
        levelHandler: @escaping @Sendable (Float) -> Void
    ) throws -> AVAudioEngine {
        var engine = AVAudioEngine()
        var inputNode = engine.inputNode

        let resolved = AudioDeviceInventory.resolveInputDeviceOrFallback(query: preferredQuery)
        if !resolved.usedFallback, let dev = resolved.device, preferredQuery?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            do {
                try setAudioUnitInputDevice(audioUnit: inputNode.audioUnit, deviceID: dev.deviceID)
                let candidateFormat = inputNode.outputFormat(forBus: 0)
                if candidateFormat.sampleRate > 0 && candidateFormat.channelCount > 0 {
                    self.deviceUsed = dev.name
                } else {
                    engine = AVAudioEngine()
                    inputNode = engine.inputNode
                    let defaultDev = AudioDeviceInventory.resolveInputDeviceOrFallback(query: nil).device
                    self.deviceUsed = uiText("{0} (已自動切換預設麥克風)", defaultDev?.name ?? "Default Microphone")
                }
            } catch {
                engine = AVAudioEngine()
                inputNode = engine.inputNode
                let defaultDev = AudioDeviceInventory.resolveInputDeviceOrFallback(query: nil).device
                self.deviceUsed = uiText("{0} (已自動切換預設麥克風)", defaultDev?.name ?? "Default Microphone")
            }
        } else {
            let fallbackName = resolved.device?.name ?? "Default Microphone"
            if resolved.usedFallback {
                self.deviceUsed = uiText("{0} (已自動切換，原裝置未連線)", fallbackName)
            } else {
                self.deviceUsed = fallbackName
            }
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw AudioCaptureError.backendFailure(uiText("目前偵測不到可用的麥克風輸入裝置，請確認系統設定中的麥克風已連線。"))
        }

        let targetChannels = encoding.channelCount
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { buffer, _ in
            let floats = AudioPCMUtils.extractInterleavedFloats(from: buffer, targetChannels: targetChannels)
            if !floats.isEmpty {
                if let rms = try? writer.append(interleavedFloatSamples: floats, sourceSampleRate: hwFormat.sampleRate) {
                    levelHandler(rms)
                }
            }
        }

        engine.prepare()
        try engine.start()
        return engine
    }

    private func installEngineConfigChangeObserver() {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleEngineConfigChange()
        }
    }

    private func handleEngineConfigChange() {
        let shouldRebuild: Bool = lock.withLock {
            guard isRunning, !isRecoveringEngine else { return false }
            isRecoveringEngine = true
            return true
        }
        guard shouldRebuild else { return }

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            defer { self.lock.withLock { self.isRecoveringEngine = false } }
            let state: (running: Bool, oldEngine: AVAudioEngine?, writer: AudioSampleFileWriter?, cb: (@Sendable (Float) -> Void)?) = self.lock.withLock {
                guard self.isRunning else { return (false, nil, nil, nil) }
                let old = self.engine
                self.engine = nil
                return (true, old, self.writer, self.levelCallback)
            }
            guard state.running, let writer = state.writer, let cb = state.cb else { return }
            if let old = state.oldEngine {
                old.inputNode.removeTap(onBus: 0)
                old.stop()
            }
            for attempt in 0..<3 {
                if let rebuilt = try? self.buildAndStartMicEngine(preferredQuery: nil, writer: writer, levelHandler: cb) {
                    self.lock.withLock {
                        if self.isRunning {
                            self.engine = rebuilt
                        } else {
                            rebuilt.inputNode.removeTap(onBus: 0)
                            rebuilt.stop()
                        }
                    }
                    return
                }
                Thread.sleep(forTimeInterval: Double(attempt + 1) * 0.5)
            }
        }
    }

    private func setStartedState(engine: AVAudioEngine, writer: AudioSampleFileWriter) {
        lock.withLock {
            self.engine = engine
            self.writer = writer
            self.isRunning = true
        }
    }

    private func clearRunningState() -> (engine: AVAudioEngine?, writer: AudioSampleFileWriter?, running: Bool) {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        return lock.withLock {
            let e = self.engine
            let w = self.writer
            let r = self.isRunning
            self.engine = nil
            self.writer = nil
            self.isRunning = false
            return (e, w, r)
        }
    }

    public func stop() async throws -> AudioCaptureResult {
        let state = clearRunningState()
        let engine = state.engine
        let writer = state.writer
        let running = state.running

        if running, let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        guard let writer else {
            throw AudioCaptureError.backendFailure("Recording session was not started.")
        }
        let summary = try await writer.finish()
        return AudioCaptureResult(
            source: source,
            outputPath: outputURL.path,
            encoding: encoding,
            durationSeconds: summary.durationSeconds,
            fileSizeBytes: summary.fileSizeBytes,
            rmsPeak: summary.rmsPeak,
            deviceUsed: deviceUsed,
            backend: backendIdentifier
        )
    }
}

private final class ScreenAudioStreamOutputDelegate: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let onSamples: @Sendable ([Float], Double) -> Void
    private let targetChannels: Int
    private let onStreamError: @Sendable (Error) -> Void

    init(
        targetChannels: Int,
        onSamples: @escaping @Sendable ([Float], Double) -> Void,
        onStreamError: @escaping @Sendable (Error) -> Void
    ) {
        self.targetChannels = targetChannels
        self.onSamples = onSamples
        self.onStreamError = onStreamError
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        if let extracted = AudioPCMUtils.extractInterleavedFloats(from: sampleBuffer, targetChannels: targetChannels),
           !extracted.samples.isEmpty {
            onSamples(extracted.samples, extracted.sampleRate)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError(error)
    }
}

public final class InternalSystemLiveSession: LiveRecordingSession, @unchecked Sendable {
    public private(set) var backendIdentifier = "screencapturekit-system-audio"
    public private(set) var deviceUsed: String?

    private let source: AudioSourceMode
    private let outputURL: URL
    private let encoding: AudioEncodingConfig
    private let loopbackQuery: String?
    private let sessionStagingRootURL: URL?
    private let sessionTitle: String?
    private let sessionMeetingApp: String?
    private let sessionStartedAt: Date
    private let preview: LiveAudioFeed?

    private var loopbackFallback: ExternalMicLiveSession?
    private var stream: SCStream?
    private var streamDelegate: ScreenAudioStreamOutputDelegate?
    private var writer: AudioSampleFileWriter?
    private var levelCallback: (@Sendable (Float) -> Void)?
    private let audioQueue = DispatchQueue(label: "dev.olk.sonleaf.sck.audio", qos: .userInitiated)
    private let lock = NSLock()
    private var streamError: Error?
    private var isStopping = false
    private var recoveryAttempts = 0
    private var isRecoveringStream = false

    public init(
        source: AudioSourceMode = .internalSystem,
        outputURL: URL,
        encoding: AudioEncodingConfig,
        loopbackQuery: String? = nil,
        sessionStagingRootURL: URL? = nil,
        sessionTitle: String? = nil,
        sessionMeetingApp: String? = nil,
        sessionStartedAt: Date = Date(),
        preview: LiveAudioFeed? = nil
    ) {
        self.source = source
        self.outputURL = outputURL
        self.encoding = encoding
        self.loopbackQuery = loopbackQuery
        self.sessionStagingRootURL = sessionStagingRootURL
        self.sessionTitle = sessionTitle
        self.sessionMeetingApp = sessionMeetingApp
        self.sessionStartedAt = sessionStartedAt
        self.preview = preview
    }

    public func start(levelHandler: @escaping @Sendable (Float) -> Void) async throws {
        // Optional virtual loopback device path (e.g., BlackHole / MSTeamsAudioDevice).
        // If a previously saved loopback device is no longer connected, automatically fall back to native ScreenCaptureKit.
        if let query = loopbackQuery,
           !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           AudioDeviceInventory.resolveDevice(query: query, devices: AudioDeviceInventory.virtualLoopbackDevices()) != nil {
            let loopback = ExternalMicLiveSession(
                source: source,
                outputURL: outputURL,
                encoding: encoding,
                deviceQuery: query,
                backendIdentifier: "coreaudio-virtual-loopback",
                sessionStagingRootURL: sessionStagingRootURL,
                sessionTitle: sessionTitle,
                sessionMeetingApp: sessionMeetingApp,
                sessionStartedAt: sessionStartedAt,
                preview: preview
            )
            try await loopback.start(levelHandler: levelHandler)
            self.backendIdentifier = loopback.backendIdentifier
            self.deviceUsed = loopback.deviceUsed
            self.loopbackFallback = loopback
            return
        }

        if !CGPreflightScreenCaptureAccess() {
            _ = await TCCPermissionSnapshot.requestScreenCaptureWithAutoRegistration()
            if !CGPreflightScreenCaptureAccess() {
                throw AudioCaptureError.permissionDenied(uiText("尚未開啟「螢幕與系統音訊錄製」權限，請於彈出的系統設定視窗中開啟「Sonleaf 聲箋」開關。"))
            }
        }

        let writer = try AudioSampleFileWriter(
            outputURL: outputURL,
            encoding: encoding,
            sessionStagingRootURL: sessionStagingRootURL,
            sessionTitle: sessionTitle,
            sessionMeetingApp: sessionMeetingApp,
            sessionSourceTag: source.sourceTag,
            sessionStartedAt: sessionStartedAt,
            preview: preview
        )
        self.levelCallback = levelHandler
        lock.withLock {
            self.writer = writer
            self.isStopping = false
            self.recoveryAttempts = 0
        }
        try await startOrRestartSCStream(writer: writer, levelHandler: levelHandler)
    }

    private func startOrRestartSCStream(
        writer: AudioSampleFileWriter,
        levelHandler: @escaping @Sendable (Float) -> Void
    ) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw AudioCaptureError.backendFailure("No active display found for ScreenCaptureKit system audio capture.")
        }

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Int(encoding.sampleRateHz)
        config.channelCount = encoding.channelCount
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let delegate = ScreenAudioStreamOutputDelegate(
            targetChannels: encoding.channelCount,
            onSamples: { samples, sampleRate in
                if let rms = try? writer.append(interleavedFloatSamples: samples, sourceSampleRate: sampleRate) {
                    levelHandler(rms)
                }
            },
            onStreamError: { [weak self] err in
                self?.handleSCStreamError(err)
            }
        )

        let stream = SCStream(filter: filter, configuration: config, delegate: delegate)
        try stream.addStreamOutput(delegate, type: .audio, sampleHandlerQueue: audioQueue)
        try await stream.startCapture()

        setStartedStreamState(stream: stream, delegate: delegate, writer: writer, displayID: display.displayID)
    }

    private func handleSCStreamError(_ err: Error) {
        let shouldRecover: Bool = lock.withLock {
            self.streamError = err
            guard !isStopping, !isRecoveringStream, recoveryAttempts < 4 else { return false }
            isRecoveringStream = true
            recoveryAttempts += 1
            return true
        }
        guard shouldRecover else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.lock.withLock { self.isRecoveringStream = false } }
            let attempt = self.lock.withLock { self.recoveryAttempts }
            try? await Task.sleep(nanoseconds: UInt64(min(5_000, 600 * attempt)) * 1_000_000)
            let state: (stopping: Bool, writer: AudioSampleFileWriter?, cb: (@Sendable (Float) -> Void)?) = self.lock.withLock {
                (self.isStopping, self.writer, self.levelCallback)
            }
            guard !state.stopping, let writer = state.writer, let cb = state.cb else { return }
            if (try? await self.startOrRestartSCStream(writer: writer, levelHandler: cb)) != nil {
                self.lock.withLock {
                    self.streamError = nil
                    self.recoveryAttempts = 0
                }
            }
        }
    }

    private func setStartedStreamState(stream: SCStream, delegate: ScreenAudioStreamOutputDelegate, writer: AudioSampleFileWriter, displayID: CGDirectDisplayID) {
        lock.withLock {
            self.stream = stream
            self.streamDelegate = delegate
            self.writer = writer
            self.deviceUsed = "ScreenCaptureKit System Audio (Display \(displayID))"
        }
    }

    private func clearStreamState() -> (stream: SCStream?, writer: AudioSampleFileWriter?, error: Error?) {
        lock.withLock {
            self.isStopping = true
            let s = self.stream
            let w = self.writer
            let e = self.streamError
            self.stream = nil
            self.streamDelegate = nil
            self.writer = nil
            return (s, w, e)
        }
    }

    public func stop() async throws -> AudioCaptureResult {
        if let loopback = loopbackFallback {
            return try await loopback.stop()
        }

        let state = clearStreamState()
        let stream = state.stream
        let writer = state.writer
        let err = state.error

        if let stream {
            try? await stream.stopCapture()
        }
        guard let writer else {
            if let err {
                throw AudioCaptureError.backendFailure("ScreenCaptureKit stream error: \(err.localizedDescription)")
            }
            throw AudioCaptureError.backendFailure("System audio stream was not started.")
        }
        if writer.framesCapturedCount == 0, let err {
            throw AudioCaptureError.backendFailure("ScreenCaptureKit stream error: \(err.localizedDescription)")
        }
        let summary = try await writer.finish()
        return AudioCaptureResult(
            source: source,
            outputPath: outputURL.path,
            encoding: encoding,
            durationSeconds: summary.durationSeconds,
            fileSizeBytes: summary.fileSizeBytes,
            rmsPeak: summary.rmsPeak,
            deviceUsed: deviceUsed,
            backend: backendIdentifier
        )
    }
}

/// Synchronized dual-source mixer combining internal computer audio + external microphone.
public final class CombinedAudioLiveSession: LiveRecordingSession, @unchecked Sendable {
    public let backendIdentifier = "combined-system-plus-mic"
    public private(set) var deviceUsed: String?

    private let outputURL: URL
    private let encoding: AudioEncodingConfig
    private let micDeviceQuery: String?
    private let loopbackQuery: String?
    private let sessionStagingRootURL: URL?
    private let sessionTitle: String?
    private let sessionMeetingApp: String?
    private let sessionStartedAt: Date
    private let preview: LiveAudioFeed?

    private var engine: AVAudioEngine?
    private var stream: SCStream?
    private var streamDelegate: ScreenAudioStreamOutputDelegate?
    private var writer: AudioSampleFileWriter?
    private var mixTimer: DispatchSourceTimer?
    nonisolated(unsafe) private var configChangeObserver: NSObjectProtocol?

    private let mixQueue = DispatchQueue(label: "dev.olk.sonleaf.combined.mix", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "dev.olk.sonleaf.combined.sck", qos: .userInitiated)
    private let lock = NSLock()
    private var internalBuffer: [Float] = []
    private var externalBuffer: [Float] = []
    private var isStopping = false
    private var isRecoveringMic = false
    private var isRecoveringStream = false
    private var streamRecoveryAttempts = 0
    private var streamError: Error?
    private var levelCallback: (@Sendable (Float) -> Void)?

    public init(
        outputURL: URL,
        encoding: AudioEncodingConfig,
        micDeviceQuery: String? = nil,
        loopbackQuery: String? = nil,
        sessionStagingRootURL: URL? = nil,
        sessionTitle: String? = nil,
        sessionMeetingApp: String? = nil,
        sessionStartedAt: Date = Date(),
        preview: LiveAudioFeed? = nil
    ) {
        self.outputURL = outputURL
        self.encoding = encoding
        self.micDeviceQuery = micDeviceQuery
        self.loopbackQuery = loopbackQuery
        self.sessionStagingRootURL = sessionStagingRootURL
        self.sessionTitle = sessionTitle
        self.sessionMeetingApp = sessionMeetingApp
        self.sessionStartedAt = sessionStartedAt
        self.preview = preview
    }

    deinit {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func start(levelHandler: @escaping @Sendable (Float) -> Void) async throws {
        // Verify mic + screen capture permissions upfront
        let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
        if micAuth == .denied || micAuth == .restricted {
            throw AudioCaptureError.permissionDenied(uiText("尚未開啟「麥克風」權限，請於系統設定中允許「Sonleaf 聲箋」取用麥克風。"))
        }
        if micAuth == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                throw AudioCaptureError.permissionDenied(uiText("尚未取得「麥克風」錄音授權。"))
            }
        }
        if loopbackQuery == nil && !CGPreflightScreenCaptureAccess() {
            _ = await TCCPermissionSnapshot.requestScreenCaptureWithAutoRegistration()
            if !CGPreflightScreenCaptureAccess() {
                throw AudioCaptureError.permissionDenied(uiText("尚未開啟「螢幕與系統音訊錄製」權限，請於彈出的系統設定視窗中開啟「Sonleaf 聲箋」開關。"))
            }
        }

        let writer = try AudioSampleFileWriter(
            outputURL: outputURL,
            encoding: encoding,
            sessionStagingRootURL: sessionStagingRootURL,
            sessionTitle: sessionTitle,
            sessionMeetingApp: sessionMeetingApp,
            sessionSourceTag: AudioSourceMode.combined.sourceTag,
            sessionStartedAt: sessionStartedAt,
            preview: preview
        )
        self.writer = writer
        self.levelCallback = levelHandler

        // 1. Setup External Mic via AVAudioEngine (automatically falling back to default mic if Bluetooth/USB mic disconnected)
        let (engine, micLabel) = try buildAndStartCombinedMicEngine(preferredQuery: micDeviceQuery)
        self.engine = engine

        // 2. Setup Internal System Audio via ScreenCaptureKit
        do {
            try await startOrRestartCombinedSCStream()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
            throw error
        }

        self.deviceUsed = "System Audio + \(micLabel)"
        installMicConfigChangeObserver()

        // 3. Periodic synchronized mixer flush every 20ms
        let timer = DispatchSource.makeTimerSource(queue: mixQueue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            self?.drainMixedFrames(flushAll: false)
        }
        timer.resume()
        self.mixTimer = timer
    }

    private func buildAndStartCombinedMicEngine(preferredQuery: String?) throws -> (AVAudioEngine, String) {
        var engine = AVAudioEngine()
        var inputNode = engine.inputNode
        var micLabel = "Default Mic"
        let resolvedMic = AudioDeviceInventory.resolveInputDeviceOrFallback(query: preferredQuery)
        if !resolvedMic.usedFallback, let dev = resolvedMic.device, preferredQuery?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            do {
                try setAudioUnitInputDevice(audioUnit: inputNode.audioUnit, deviceID: dev.deviceID)
                let candidateFormat = inputNode.outputFormat(forBus: 0)
                if candidateFormat.sampleRate > 0 && candidateFormat.channelCount > 0 {
                    micLabel = dev.name
                } else {
                    engine = AVAudioEngine()
                    inputNode = engine.inputNode
                    micLabel = AudioDeviceInventory.resolveInputDeviceOrFallback(query: nil).device?.name ?? "Default Mic"
                }
            } catch {
                engine = AVAudioEngine()
                inputNode = engine.inputNode
                micLabel = AudioDeviceInventory.resolveInputDeviceOrFallback(query: nil).device?.name ?? "Default Mic"
            }
        } else {
            micLabel = resolvedMic.device?.name ?? "Default Mic"
        }
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw AudioCaptureError.backendFailure(uiText("目前偵測不到可用的麥克風輸入裝置，請確認系統設定中的麥克風已連線。"))
        }
        let targetRate = encoding.sampleRateHz
        let targetChannels = encoding.channelCount

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let raw = AudioPCMUtils.extractInterleavedFloats(from: buffer, targetChannels: targetChannels)
            let resampled = AudioPCMUtils.resampleInterleavedFloat(
                samples: raw,
                fromRate: hwFormat.sampleRate,
                toRate: targetRate,
                channels: targetChannels
            )
            self.appendExternal(resampled)
        }
        engine.prepare()
        try engine.start()
        return (engine, micLabel)
    }

    private func startOrRestartCombinedSCStream() async throws {
        let targetRate = encoding.sampleRateHz
        let targetChannels = encoding.channelCount
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw AudioCaptureError.backendFailure("No active display found for ScreenCaptureKit.")
        }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Int(targetRate)
        config.channelCount = targetChannels
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let delegate = ScreenAudioStreamOutputDelegate(
            targetChannels: targetChannels,
            onSamples: { [weak self] samples, srcRate in
                guard let self else { return }
                let resampled = AudioPCMUtils.resampleInterleavedFloat(
                    samples: samples,
                    fromRate: srcRate,
                    toRate: targetRate,
                    channels: targetChannels
                )
                self.appendInternal(resampled)
            },
            onStreamError: { [weak self] err in
                self?.handleCombinedSCStreamError(err)
            }
        )

        let stream = SCStream(filter: filter, configuration: config, delegate: delegate)
        try stream.addStreamOutput(delegate, type: .audio, sampleHandlerQueue: audioQueue)
        try await stream.startCapture()

        lock.withLock {
            self.stream = stream
            self.streamDelegate = delegate
            self.streamRecoveryAttempts = 0
        }
    }

    private func installMicConfigChangeObserver() {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleCombinedMicConfigChange()
        }
    }

    private func handleCombinedMicConfigChange() {
        let shouldRebuild: Bool = lock.withLock {
            guard !isStopping, !isRecoveringMic else { return false }
            isRecoveringMic = true
            return true
        }
        guard shouldRebuild else { return }

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            defer { self.lock.withLock { self.isRecoveringMic = false } }
            let oldEngine = self.lock.withLock { () -> AVAudioEngine? in
                guard !self.isStopping else { return nil }
                let e = self.engine
                self.engine = nil
                return e
            }
            if let oldEngine {
                oldEngine.inputNode.removeTap(onBus: 0)
                oldEngine.stop()
            }
            for attempt in 0..<3 {
                if let (rebuilt, _) = try? self.buildAndStartCombinedMicEngine(preferredQuery: nil) {
                    self.lock.withLock {
                        if !self.isStopping {
                            self.engine = rebuilt
                        } else {
                            rebuilt.inputNode.removeTap(onBus: 0)
                            rebuilt.stop()
                        }
                    }
                    return
                }
                Thread.sleep(forTimeInterval: Double(attempt + 1) * 0.5)
            }
        }
    }

    private func handleCombinedSCStreamError(_ err: Error) {
        let shouldRecover: Bool = lock.withLock {
            self.streamError = err
            guard !isStopping, !isRecoveringStream, streamRecoveryAttempts < 4 else { return false }
            isRecoveringStream = true
            streamRecoveryAttempts += 1
            return true
        }
        guard shouldRecover else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.lock.withLock { self.isRecoveringStream = false } }
            let attempt = self.lock.withLock { self.streamRecoveryAttempts }
            try? await Task.sleep(nanoseconds: UInt64(min(5_000, 600 * attempt)) * 1_000_000)
            let stoppingNow = self.lock.withLock { self.isStopping }
            guard !stoppingNow else { return }
            _ = try? await self.startOrRestartCombinedSCStream()
        }
    }

    private func appendInternal(_ samples: [Float]) {
        lock.lock()
        if !isStopping {
            internalBuffer.append(contentsOf: samples)
            // Bound buffer growth to 2 seconds max
            let maxSamples = Int(encoding.sampleRateHz) * encoding.channelCount * 2
            if internalBuffer.count > maxSamples {
                internalBuffer.removeFirst(internalBuffer.count - maxSamples)
            }
        }
        lock.unlock()
    }

    private func appendExternal(_ samples: [Float]) {
        lock.lock()
        if !isStopping {
            externalBuffer.append(contentsOf: samples)
            let maxSamples = Int(encoding.sampleRateHz) * encoding.channelCount * 2
            if externalBuffer.count > maxSamples {
                externalBuffer.removeFirst(externalBuffer.count - maxSamples)
            }
        }
        lock.unlock()
    }

    private func drainMixedFrames(flushAll: Bool) {
        let blockSamples = Int(encoding.sampleRateHz * 0.02) * encoding.channelCount
        lock.lock()
        let count: Int
        if flushAll {
            count = max(internalBuffer.count, externalBuffer.count)
        } else {
            let minReady = min(internalBuffer.count, externalBuffer.count)
            let maxReady = max(internalBuffer.count, externalBuffer.count)
            if minReady >= blockSamples {
                count = minReady
            } else if maxReady >= blockSamples * 4 {
                // Prevent stall when one side is silent/paused
                count = blockSamples * 2
            } else {
                lock.unlock()
                return
            }
        }

        guard count > 0 else {
            lock.unlock()
            return
        }

        var mixed = [Float](repeating: 0, count: count)
        let intTake = min(count, internalBuffer.count)
        let extTake = min(count, externalBuffer.count)

        for i in 0..<count {
            let a = i < intTake ? internalBuffer[i] : 0
            let b = i < extTake ? externalBuffer[i] : 0
            // Soft-clipping mix preserving speech clarity
            mixed[i] = Float(tanh(Double(a + b) * 0.85))
        }
        if intTake > 0 { internalBuffer.removeFirst(intTake) }
        if extTake > 0 { externalBuffer.removeFirst(extTake) }
        let writer = self.writer
        let callback = self.levelCallback
        lock.unlock()

        if let writer, let rms = try? writer.append(interleavedFloatSamples: mixed) {
            callback?(rms)
        }
    }

    private func markStopping() {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        lock.withLock {
            isStopping = true
        }
    }

    public func stop() async throws -> AudioCaptureResult {
        markStopping()

        mixTimer?.cancel()
        mixTimer = nil

        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
        }
        if let stream {
            try? await stream.stopCapture()
            self.stream = nil
            self.streamDelegate = nil
        }

        drainMixedFrames(flushAll: true)

        guard let writer else {
            throw AudioCaptureError.backendFailure("Combined recording session was not started.")
        }
        self.writer = nil
        let summary = try await writer.finish()
        return AudioCaptureResult(
            source: .combined,
            outputPath: outputURL.path,
            encoding: encoding,
            durationSeconds: summary.durationSeconds,
            fileSizeBytes: summary.fileSizeBytes,
            rmsPeak: summary.rmsPeak,
            deviceUsed: deviceUsed,
            backend: backendIdentifier
        )
    }
}

// MARK: - Native AVFoundation Audio Concatenation & Slicing (Long Recording Support)

public struct AudioProbeResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let inputPath: String
    public let durationSeconds: Double
    public let fileSizeBytes: Int64

    public init(ok: Bool = true, inputPath: String, durationSeconds: Double, fileSizeBytes: Int64) {
        self.ok = ok
        self.inputPath = inputPath
        self.durationSeconds = durationSeconds
        self.fileSizeBytes = fileSizeBytes
    }
}

public struct AudioConcatResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let outputPath: String
    public let inputCount: Int
    public let durationSeconds: Double
    public let fileSizeBytes: Int64
    public let method: String

    public init(
        ok: Bool = true,
        outputPath: String,
        inputCount: Int,
        durationSeconds: Double,
        fileSizeBytes: Int64,
        method: String
    ) {
        self.ok = ok
        self.outputPath = outputPath
        self.inputCount = inputCount
        self.durationSeconds = durationSeconds
        self.fileSizeBytes = fileSizeBytes
        self.method = method
    }
}

public struct AudioSliceEntry: Codable, Equatable, Sendable {
    public let index: Int
    public let path: String
    public let startSeconds: Double
    public let durationSeconds: Double
    public let fileSizeBytes: Int64

    public init(index: Int, path: String, startSeconds: Double, durationSeconds: Double, fileSizeBytes: Int64) {
        self.index = index
        self.path = path
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
        self.fileSizeBytes = fileSizeBytes
    }
}

public struct AudioSliceResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let inputPath: String
    public let totalDurationSeconds: Double
    public let sliceSeconds: Double
    public let slices: [AudioSliceEntry]

    public init(
        ok: Bool = true,
        inputPath: String,
        totalDurationSeconds: Double,
        sliceSeconds: Double,
        slices: [AudioSliceEntry]
    ) {
        self.ok = ok
        self.inputPath = inputPath
        self.totalDurationSeconds = totalDurationSeconds
        self.sliceSeconds = sliceSeconds
        self.slices = slices
    }
}

public enum AudioSegmentProcessor {
    public static func probe(inputURL: URL) async throws -> AudioProbeResult {
        guard FileManager.default.fileExists(atPath: inputURL.path) else {
            throw AudioCaptureError.fileNotFound("Audio file not found: \(inputURL.path)")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: inputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let asset = AVURLAsset(url: inputURL)
        let cmDuration = try await asset.load(.duration)
        var dur = CMTimeGetSeconds(cmDuration)
        if !dur.isFinite || dur <= 0 {
            if let audioFile = try? AVAudioFile(forReading: inputURL), audioFile.fileFormat.sampleRate > 0 {
                dur = Double(audioFile.length) / audioFile.fileFormat.sampleRate
            } else {
                dur = 0
            }
        }
        return AudioProbeResult(inputPath: inputURL.path, durationSeconds: max(0, dur), fileSizeBytes: size)
    }

    /// Concatenates one or more audio segments into a single valid single-header `.m4a` file.
    /// Uses native `AVMutableComposition` + `AVAssetExportSession` first, with `AVAudioFile` PCM re-encode fallback
    /// so fragmented Safari `.m4a` or heterogeneous segment codecs always merge cleanly.
    public static func concatenate(
        inputURLs: [URL],
        outputURL: URL,
        encoding: AudioEncodingConfig = AudioEncodingConfig()
    ) async throws -> AudioConcatResult {
        guard !inputURLs.isEmpty else {
            throw AudioCaptureError.invalidInput("concatenate requires at least one input audio file.")
        }
        for url in inputURLs {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw AudioCaptureError.fileNotFound("Segment file not found: \(url.path)")
            }
        }

        let parent = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        // Fast path: AVMutableComposition + AVAssetExportPresetAppleM4A
        do {
            let composition = AVMutableComposition()
            guard let compTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                throw AudioCaptureError.encodingFailure("Unable to create audio composition track.")
            }

            var cursor = CMTime.zero
            var insertedCount = 0
            for url in inputURLs {
                do {
                    let asset = AVURLAsset(url: url)
                    let tracks = try await asset.loadTracks(withMediaType: .audio)
                    guard let track = tracks.first else { continue }
                    let dur = try await asset.load(.duration)
                    let trackTimeRange = try await track.load(.timeRange)
                    let effectiveDuration = (dur.isValid && !dur.isIndefinite && CMTimeGetSeconds(dur) > 0)
                        ? dur
                        : trackTimeRange.duration
                    guard effectiveDuration.isValid && !effectiveDuration.isIndefinite && CMTimeGetSeconds(effectiveDuration) > 0 else {
                        continue
                    }
                    try compTrack.insertTimeRange(
                        CMTimeRange(start: .zero, duration: effectiveDuration),
                        of: track,
                        at: cursor
                    )
                    cursor = CMTimeAdd(cursor, effectiveDuration)
                    insertedCount += 1
                } catch {
                    // Skip unreadable/corrupt segment instead of aborting the entire lossless merge
                    continue
                }
            }

            if insertedCount > 0 {
                await CoreMediaExportGate.shared.acquire()
                let exportedOK: Bool
                if let exportSession = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A),
                   exportSession.supportedFileTypes.contains(.m4a) {
                    if #available(macOS 15.0, *) {
                        do {
                            try await exportSession.export(to: outputURL, as: .m4a)
                            exportedOK = FileManager.default.fileExists(atPath: outputURL.path)
                        } catch {
                            exportedOK = false
                        }
                    } else {
                        exportSession.outputURL = outputURL
                        exportSession.outputFileType = .m4a
                        await exportSession.export()
                        exportedOK = exportSession.status == .completed && FileManager.default.fileExists(atPath: outputURL.path)
                    }
                } else {
                    exportedOK = false
                }
                await CoreMediaExportGate.shared.release()

                if exportedOK {
                    let size = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                    if size > 0 {
                        let totalDur = max(0, CMTimeGetSeconds(cursor))
                        return AudioConcatResult(
                            outputPath: outputURL.path,
                            inputCount: insertedCount,
                            durationSeconds: totalDur,
                            fileSizeBytes: size,
                            method: "av-composition-m4a"
                        )
                    }
                }
            }
        } catch {
            // Fall through to AVAudioFile PCM stitch fallback
            try? FileManager.default.removeItem(at: outputURL)
        }

        // Universal fallback: decode every segment via AVAudioFile and write continuously into AAC .m4a
        let writer = try AudioSampleFileWriter(outputURL: outputURL, encoding: encoding)
        let targetChannels = encoding.channelCount
        let chunkCapacity: AVAudioFrameCount = 8192
        var mergedFiles = 0

        for url in inputURLs {
            guard let reader = try? AVAudioFile(forReading: url) else { continue }
            let format = reader.processingFormat
            let srcRate = format.sampleRate
            var remaining = reader.length
            var wroteAny = false
            while remaining > 0 {
                let toRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkCapacity), remaining))
                guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: toRead) else {
                    throw AudioCaptureError.encodingFailure("Unable to allocate PCM buffer during concat.")
                }
                try reader.read(into: pcmBuffer, frameCount: toRead)
                if pcmBuffer.frameLength == 0 { break }
                let floats = AudioPCMUtils.extractInterleavedFloats(from: pcmBuffer, targetChannels: targetChannels)
                if !floats.isEmpty {
                    _ = try writer.append(interleavedFloatSamples: floats, sourceSampleRate: srcRate)
                    wroteAny = true
                }
                remaining -= AVAudioFramePosition(pcmBuffer.frameLength)
            }
            if wroteAny { mergedFiles += 1 }
        }

        let summary = try await writer.finish()
        return AudioConcatResult(
            outputPath: outputURL.path,
            inputCount: mergedFiles,
            durationSeconds: summary.durationSeconds,
            fileSizeBytes: summary.fileSizeBytes,
            method: "av-audio-file-reencode"
        )
    }

    /// Splits a long audio file into fixed-window `.m4a` slices for cloud transcription without hitting size/token caps.
    public static func slice(
        inputURL: URL,
        outputDirectory: URL,
        sliceSeconds: Double = 900.0
    ) async throws -> AudioSliceResult {
        guard FileManager.default.fileExists(atPath: inputURL.path) else {
            throw AudioCaptureError.fileNotFound("Audio file not found: \(inputURL.path)")
        }
        let windowSec = max(30.0, sliceSeconds)
        let probed = try await probe(inputURL: inputURL)
        let totalDuration = probed.durationSeconds
        guard totalDuration > 0 else {
            throw AudioCaptureError.invalidInput("Input audio has zero or unreadable duration: \(inputURL.path)")
        }

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let asset = AVURLAsset(url: inputURL)

        var slices: [AudioSliceEntry] = []
        var offset: Double = 0
        var idx = 0

        while offset < totalDuration {
            let len = min(windowSec, totalDuration - offset)
            if len < 0.25 { break }
            let startTime = CMTime(seconds: offset, preferredTimescale: 600)
            let durTime = CMTime(seconds: len, preferredTimescale: 600)
            let timeRange = CMTimeRange(start: startTime, duration: durTime)

            let outName = String(format: "slice_%03d.m4a", idx)
            let outURL = outputDirectory.appendingPathComponent(outName, isDirectory: false)
            if FileManager.default.fileExists(atPath: outURL.path) {
                try? FileManager.default.removeItem(at: outURL)
            }

            var exported = false
            await CoreMediaExportGate.shared.acquire()
            let sliceExportedOK: Bool
            if let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A),
               exportSession.supportedFileTypes.contains(.m4a) {
                exportSession.timeRange = timeRange
                if #available(macOS 15.0, *) {
                    do {
                        try await exportSession.export(to: outURL, as: .m4a)
                        sliceExportedOK = FileManager.default.fileExists(atPath: outURL.path)
                    } catch {
                        sliceExportedOK = false
                    }
                } else {
                    exportSession.outputURL = outURL
                    exportSession.outputFileType = .m4a
                    await exportSession.export()
                    sliceExportedOK = exportSession.status == .completed && FileManager.default.fileExists(atPath: outURL.path)
                }
            } else {
                sliceExportedOK = false
            }
            await CoreMediaExportGate.shared.release()

            if sliceExportedOK {
                let sz = (try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                if sz > 0 {
                    slices.append(AudioSliceEntry(
                        index: idx,
                        path: outURL.path,
                        startSeconds: offset,
                        durationSeconds: len,
                        fileSizeBytes: sz
                    ))
                    exported = true
                }
            }

            if !exported {
                // Fallback via AVAudioFile + AAC writer
                let reader = try AVAudioFile(forReading: inputURL)
                let fmt = reader.processingFormat
                let srcRate = fmt.sampleRate
                let startFrame = AVAudioFramePosition(offset * srcRate)
                let targetFrames = AVAudioFramePosition(len * srcRate)
                if startFrame < reader.length {
                    reader.framePosition = startFrame
                    let available = min(targetFrames, reader.length - startFrame)
                    if available > 0 {
                        let enc = AudioEncodingConfig(format: .m4a, bitrateBps: 48_000, sampleRateHz: 48_000, channelCount: 1)
                        let writer = try AudioSampleFileWriter(outputURL: outURL, encoding: enc)
                        let cap: AVAudioFrameCount = 8192
                        var left = available
                        while left > 0 {
                            let toRead = AVAudioFrameCount(min(AVAudioFramePosition(cap), left))
                            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: toRead) else { break }
                            try reader.read(into: buf, frameCount: toRead)
                            if buf.frameLength == 0 { break }
                            let floats = AudioPCMUtils.extractInterleavedFloats(from: buf, targetChannels: 1)
                            if !floats.isEmpty {
                                _ = try writer.append(interleavedFloatSamples: floats, sourceSampleRate: srcRate)
                            }
                            left -= AVAudioFramePosition(buf.frameLength)
                        }
                        let sum = try await writer.finish()
                        slices.append(AudioSliceEntry(
                            index: idx,
                            path: outURL.path,
                            startSeconds: offset,
                            durationSeconds: sum.durationSeconds,
                            fileSizeBytes: sum.fileSizeBytes
                        ))
                    }
                }
            }

            offset += len
            idx += 1
        }

        return AudioSliceResult(
            inputPath: inputURL.path,
            totalDurationSeconds: totalDuration,
            sliceSeconds: windowSec,
            slices: slices
        )
    }
}

// MARK: - Factory & TCC Helpers & Pipeline Invoker

public enum AudioCaptureCoordinator {
    public static func makeLiveSession(
        source: AudioSourceMode,
        outputURL: URL,
        encoding: AudioEncodingConfig = AudioEncodingConfig(),
        deviceQuery: String? = nil,
        sessionStagingRootURL: URL? = nil,
        sessionTitle: String? = nil,
        sessionMeetingApp: String? = nil,
        sessionStartedAt: Date = Date(),
        preview: LiveAudioFeed? = nil
    ) -> LiveRecordingSession {
        switch source {
        case .internalSystem:
            return InternalSystemLiveSession(
                source: .internalSystem,
                outputURL: outputURL,
                encoding: encoding,
                loopbackQuery: deviceQuery,
                sessionStagingRootURL: sessionStagingRootURL,
                sessionTitle: sessionTitle,
                sessionMeetingApp: sessionMeetingApp,
                sessionStartedAt: sessionStartedAt,
                preview: preview
            )
        case .externalMic:
            return ExternalMicLiveSession(
                source: .externalMic,
                outputURL: outputURL,
                encoding: encoding,
                deviceQuery: deviceQuery,
                sessionStagingRootURL: sessionStagingRootURL,
                sessionTitle: sessionTitle,
                sessionMeetingApp: sessionMeetingApp,
                sessionStartedAt: sessionStartedAt,
                preview: preview
            )
        case .combined:
            return CombinedAudioLiveSession(
                outputURL: outputURL,
                encoding: encoding,
                micDeviceQuery: deviceQuery,
                loopbackQuery: nil,
                sessionStagingRootURL: sessionStagingRootURL,
                sessionTitle: sessionTitle,
                sessionMeetingApp: sessionMeetingApp,
                sessionStartedAt: sessionStartedAt,
                preview: preview
            )
        }
    }

    public static func runTimedCapture(
        request: AudioCaptureRequest,
        levelHandler: (@Sendable (Float) -> Void)? = nil
    ) async throws -> AudioCaptureResult {
        if request.syntheticTone {
            return try await TestToneAudioBackend().capture(request: request, levelHandler: levelHandler)
        }
        if request.inputFileURL != nil {
            return try await MockFileAudioBackend().capture(request: request, levelHandler: levelHandler)
        }

        let duration = max(request.durationSeconds ?? 5.0, 0.5)
        let session = makeLiveSession(
            source: request.source,
            outputURL: request.outputURL,
            encoding: request.encoding,
            deviceQuery: request.deviceQuery
        )
        try await session.start { rms in
            levelHandler?(rms)
        }
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        return try await session.stop()
    }
}

public enum PermissionSetupFocus: String, Codable, CaseIterable, Sendable {
    case all
    case screenCapture
    case microphone
}

public enum FirstInstallEnvironment {
    public static let launchAgentLabel = "dev.olk.sonleaf.mac"
    public static let systemApplicationsBundleURL = URL(fileURLWithPath: "/Applications/Sonleaf.app")

    public static func isInstalledInApplications(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        let stdPath = bundleURL.standardizedFileURL.path
        return bundleURL.pathExtension.lowercased() == "app" && stdPath.hasPrefix("/Applications/")
    }

    public static func isRunningFromDiskImageOrTranslocated(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        let stdPath = bundleURL.standardizedFileURL.path
        return stdPath.hasPrefix("/Volumes/")
            || stdPath.contains("/AppTranslocation/")
            || stdPath.contains("/Downloads/")
    }

    public static func loginLaunchAgentPlistURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(launchAgentLabel).plist", isDirectory: false)
    }

    public static func isAppStoreLoginItemEnabled() -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    public static func setAppStoreLoginItemEnabled(_ enabled: Bool) throws {
        if enabled {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
        } else if SMAppService.mainApp.status == .enabled {
            try SMAppService.mainApp.unregister()
        }
    }

    public static func isLoginLaunchAgentInstalled(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        if AppSandboxEnvironment.isSandboxed {
            return isAppStoreLoginItemEnabled()
        }
        return FileManager.default.fileExists(atPath: loginLaunchAgentPlistURL(homeDirectory: homeDirectory).path)
    }

    /// Manages login-item registration via `SMAppService.mainApp` inside App Sandbox.
    public static func setLoginLaunchAgentEnabled(
        _ enabled: Bool,
        appBundleURL: URL = systemApplicationsBundleURL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        try setAppStoreLoginItemEnabled(enabled)
    }
}

public enum SystemSettingsWindowTracker {
    public enum CompanionDockSide: String, Equatable, Sendable {
        case right
        case left
        case floatingTopRight
    }

    public struct CompanionPlacement: Equatable, Sendable {
        public let origin: NSPoint
        public let side: CompanionDockSide

        public init(origin: NSPoint, side: CompanionDockSide) {
            self.origin = origin
            self.side = side
        }
    }

    /// Computes a deterministic docking position for the floating drag-helper panel right beside System Settings.
    /// Prefers the RIGHT edge of System Settings (closest to the right-hand permission list/drop table), falling back
    /// to the LEFT edge, while strictly clamping inside the active display's `visibleFrame`.
    public static func computeCompanionPlacement(
        panelSize: NSSize,
        settingsFrame: NSRect?,
        visibleFrame: NSRect,
        gap: CGFloat = 14
    ) -> CompanionPlacement {
        let minX = visibleFrame.minX + 12
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - 12)
        let minY = visibleFrame.minY + 12
        let maxY = max(minY, visibleFrame.maxY - panelSize.height - 12)

        guard let settingsFrame else {
            let x = max(minX, visibleFrame.maxX - panelSize.width - 24)
            let y = max(minY, visibleFrame.maxY - panelSize.height - 36)
            return CompanionPlacement(
                origin: NSPoint(x: min(max(x, minX), maxX), y: min(max(y, minY), maxY)),
                side: .floatingTopRight
            )
        }

        let alignedY = min(max(settingsFrame.maxY - panelSize.height, minY), maxY)
        let rightCandidateX = settingsFrame.maxX + gap
        if rightCandidateX + panelSize.width <= visibleFrame.maxX - 8 {
            return CompanionPlacement(
                origin: NSPoint(x: min(max(rightCandidateX, minX), maxX), y: alignedY),
                side: .right
            )
        }

        let leftCandidateX = settingsFrame.minX - gap - panelSize.width
        if leftCandidateX >= visibleFrame.minX + 8 {
            return CompanionPlacement(
                origin: NSPoint(x: min(max(leftCandidateX, minX), maxX), y: alignedY),
                side: .left
            )
        }

        let spaceRight = visibleFrame.maxX - settingsFrame.maxX
        let spaceLeft = settingsFrame.minX - visibleFrame.minX
        if spaceRight >= spaceLeft {
            return CompanionPlacement(
                origin: NSPoint(x: maxX, y: alignedY),
                side: .right
            )
        } else {
            return CompanionPlacement(
                origin: NSPoint(x: minX, y: alignedY),
                side: .left
            )
        }
    }

    /// Reads the on-screen window frame of macOS System Settings (`com.apple.systempreferences`) in AppKit screen
    /// coordinates. Note: `kCGWindowOwnerPID`, `kCGWindowLayer`, and `kCGWindowBounds` work without Screen Recording TCC.
    public static func frontmostSystemSettingsAppKitFrame(screens: [NSScreen] = NSScreen.screens) -> NSRect? {
        let settingsApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
        let pids = Set(settingsApps.map { $0.processIdentifier })
        guard !pids.isEmpty else { return nil }

        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        let primaryScreen = screens.first(where: { $0.frame.origin == .zero }) ?? screens.first
        let primaryHeight = primaryScreen?.frame.height ?? 1080

        var bestRect: NSRect?
        var bestArea: CGFloat = 0

        for info in windowList {
            guard let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber,
                  pids.contains(pid_t(pidNum.int32Value))
            else {
                continue
            }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                  cgRect.width >= 420,
                  cgRect.height >= 320
            else {
                continue
            }
            let area = cgRect.width * cgRect.height
            if area > bestArea {
                bestArea = area
                let appKitY = primaryHeight - cgRect.origin.y - cgRect.height
                bestRect = NSRect(x: cgRect.origin.x, y: appKitY, width: cgRect.width, height: cgRect.height)
            }
        }
        return bestRect
    }
}

public struct TCCPermissionSnapshot: Equatable, Sendable {
    public let microphoneAuthorized: Bool
    public let microphoneNotDetermined: Bool
    public let microphoneStatusLabel: String
    public let screenCaptureAuthorized: Bool
    public let screenCaptureStatusLabel: String

    private static let lastRegisteredExeHashKey = "lastRegisteredScreenCaptureExeHash"
    private static let lastRegisteredMicExeHashKey = "lastRegisteredMicrophoneExeHash"

    public init(
        microphoneAuthorized: Bool,
        microphoneNotDetermined: Bool = false,
        microphoneStatusLabel: String,
        screenCaptureAuthorized: Bool,
        screenCaptureStatusLabel: String
    ) {
        self.microphoneAuthorized = microphoneAuthorized
        self.microphoneNotDetermined = microphoneNotDetermined
        self.microphoneStatusLabel = microphoneStatusLabel
        self.screenCaptureAuthorized = screenCaptureAuthorized
        self.screenCaptureStatusLabel = screenCaptureStatusLabel
    }

    public func isAuthorized(for source: AudioSourceMode, usingVirtualLoopback: Bool = false) -> Bool {
        switch source {
        case .internalSystem:
            return usingVirtualLoopback ? microphoneAuthorized : screenCaptureAuthorized
        case .externalMic:
            return microphoneAuthorized
        case .combined:
            return microphoneAuthorized && (usingVirtualLoopback ? true : screenCaptureAuthorized)
        }
    }

    /// Resolves the canonical `.app` bundle URL that should be dragged into System Settings or revealed in Finder.
    public static func canonicalDraggableAppBundleURL(
        currentBundleURL: URL = Bundle.main.bundleURL,
        systemAppPath: String = FirstInstallEnvironment.systemApplicationsBundleURL.path,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL {
        let stdPath = currentBundleURL.standardizedFileURL.path
        if currentBundleURL.pathExtension.lowercased() == "app" && stdPath.hasPrefix("/Applications/") {
            return currentBundleURL
        }
        if fileExists(systemAppPath) {
            return URL(fileURLWithPath: systemAppPath)
        }
        return currentBundleURL
    }

    /// Reads TCC status passively without triggering prompts.
    public static func current() -> TCCPermissionSnapshot {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let micAuthorized = micStatus == .authorized
        let micNotDetermined = micStatus == .notDetermined
        let micLabel: String
        switch micStatus {
        case .authorized: micLabel = uiText("已授權")
        case .notDetermined: micLabel = uiText("尚未詢問")
        case .denied: micLabel = uiText("已拒絕")
        case .restricted: micLabel = uiText("受系統限制")
        @unknown default: micLabel = uiText("未知")
        }

        let screenAuthorized = CGPreflightScreenCaptureAccess()
        let screenLabel = screenAuthorized ? uiText("已授權") : uiText("尚未授權")
        return TCCPermissionSnapshot(
            microphoneAuthorized: micAuthorized,
            microphoneNotDetermined: micNotDetermined,
            microphoneStatusLabel: micLabel,
            screenCaptureAuthorized: screenAuthorized,
            screenCaptureStatusLabel: screenLabel
        )
    }

    public static func currentExecutableSHA256(executableURL: URL? = Bundle.main.executableURL) -> String {
        if let url = executableURL, let data = try? Data(contentsOf: url) {
            let digest = SHA256.hash(data: data)
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        let fallback = Bundle.main.bundlePath
        let digest = SHA256.hash(data: Data(fallback.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Triggers native macOS Screen & System Audio permission prompt and opens System Settings if needed.
    @discardableResult
    public static func requestScreenCaptureWithAutoRegistration(
        bundleIdentifier: String = "dev.olk.sonleaf.mac",
        defaults: UserDefaults = .standard,
        forceReset: Bool = false
    ) async -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        await MainActor.run {
            _ = CGRequestScreenCaptureAccess()
        }
        try? await Task.sleep(nanoseconds: 350_000_000)
        if !CGPreflightScreenCaptureAccess() {
            await MainActor.run {
                openScreenCaptureSettings()
            }
        }
        return CGPreflightScreenCaptureAccess()
    }

    /// Reads the current macOS Screen & System Audio Recording permission state cleanly inside App Sandbox.
    public static func probeFreshProcessScreenCaptureAuthorized(
        executableURL: URL? = Bundle.main.executableURL,
        arguments: [String] = ["--check-screen-permission"],
        bypassInProcessCache: Bool = false
    ) async -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Requests Microphone access using native macOS APIs and opens System Settings if denied.
    @discardableResult
    public static func requestMicrophoneWithSmartFallback(
        bundleIdentifier: String = "dev.olk.sonleaf.mac",
        defaults: UserDefaults = .standard,
        forceResetPrompt: Bool = false,
        openSettingsOnFallback: Bool = true
    ) async -> Bool {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            return true
        }

        let exeHash = currentExecutableSHA256()
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            await MainActor.run {
                NSApp.activate(ignoringOtherApps: true)
            }
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            defaults.set(exeHash, forKey: lastRegisteredMicExeHashKey)
            if granted {
                return true
            }
            if openSettingsOnFallback {
                await MainActor.run {
                    openMicrophoneSettings()
                }
            }
            return false
        case .denied, .restricted:
            defaults.set(exeHash, forKey: lastRegisteredMicExeHashKey)
            if openSettingsOnFallback {
                await MainActor.run {
                    openMicrophoneSettings()
                }
            }
            return false
        @unknown default:
            return false
        }
    }

    @discardableResult
    public static func requestMicrophonePermission(openSettingsIfDenied: Bool = true) async -> Bool {
        await requestMicrophoneWithSmartFallback(
            forceResetPrompt: false,
            openSettingsOnFallback: openSettingsIfDenied
        )
    }

    private static func openPrivacyPaneForeground(_ urlString: String, relaunchIdleSettings: Bool = true) {
        guard let url = URL(string: urlString) else { return }
        DispatchQueue.main.async {
            let launchBlock: () -> Void = {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.open(url, configuration: config) { _, _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
                            .first?
                            .activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                    }
                }
            }

            let existing = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first
            let mouseLoc = NSEvent.mouseLocation
            let activeScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main

            let isVisibleOnActiveScreen: Bool
            if let existing, !existing.isHidden,
               let settingsFrame = SystemSettingsWindowTracker.frontmostSystemSettingsAppKitFrame(),
               let activeScreen {
                let center = NSPoint(x: settingsFrame.midX, y: settingsFrame.midY)
                isVisibleOnActiveScreen = activeScreen.frame.contains(center)
            } else {
                isVisibleOnActiveScreen = false
            }

            // If an idle System Settings window is buried on another monitor or hidden, relaunch it cleanly
            // onto the user's currently active display. If it is already visible on this display, navigate smoothly in-place.
            if !AppSandboxEnvironment.isSandboxed, relaunchIdleSettings, let existing, !existing.isActive, !isVisibleOnActiveScreen {
                existing.terminate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.40) {
                    launchBlock()
                }
            } else {
                launchBlock()
            }
        }
    }

    public static func openMicrophoneSettings() {
        openPrivacyPaneForeground("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    public static func openScreenCaptureSettings() {
        openPrivacyPaneForeground("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }
}

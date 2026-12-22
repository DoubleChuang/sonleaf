import MeetingRecorderCore
import Foundation
import MeetingRecorderKit

#if canImport(AVFoundation)
import AVFoundation
#endif

#if canImport(Speech)
import Speech
#endif

/// iOS/iPadOS adapter implementing `AppleSpeechRecognizing` using Apple's `Speech` framework.
/// Prefers on-device recognition when `recognizer.supportsOnDeviceRecognition == true` and
/// gracefully allows server-assisted recognition for locales such as `zh-TW` when `false`.
public final class IOSAppleSpeechTranscriber: AppleSpeechRecognizing, @unchecked Sendable {
    private let audioStorageManager: AudioStorageManager?
    private let chunkSeconds: Int

    public init(audioStorageManager: AudioStorageManager? = nil, chunkSeconds: Int = 45) {
        self.audioStorageManager = audioStorageManager
        self.chunkSeconds = max(10, min(120, chunkSeconds))
    }

    public func transcribe(audioFileURL: URL, language: String) async throws -> TranscriptResult {
        #if canImport(Speech) && canImport(AVFoundation)
        let runRecognition: @Sendable () async throws -> TranscriptResult = { [self] in
            let scoped = audioFileURL.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    audioFileURL.stopAccessingSecurityScopedResource()
                }
            }
            return try await self.performTranscription(audioFileURL: audioFileURL, language: language)
        }

        if let audioStorageManager {
            let config = audioStorageManager.loadConfig()
            if config.activePreset != .appDocuments, config.bookmarkData != nil {
                // Only acquire folder scope if the file is outside the app's sandbox documents/temp directories
                let docsPath = audioStorageManager.defaultDocumentsDirectoryURL.standardizedFileURL.path
                let tempPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
                let filePath = audioFileURL.standardizedFileURL.path
                if !filePath.hasPrefix(docsPath) && !filePath.hasPrefix(tempPath) && !FileManager.default.isReadableFile(atPath: filePath) {
                    return try await audioStorageManager.withScopedDirectoryAccess { _ in
                        try await runRecognition()
                    }
                }
            }
        }

        return try await runRecognition()
        #else
        throw AppStoreError.providerUnavailable(
            provider: uiText("Apple 語音辨識"),
            message: uiText("目前執行環境不支援 Apple Speech 語音辨識架構。")
        )
        #endif
    }

    #if canImport(Speech) && canImport(AVFoundation)
    private func performTranscription(audioFileURL: URL, language: String) async throws -> TranscriptResult {
        let (resolvedLocale, recognizer) = try resolveRecognizer(for: language)
        try await ensureSpeechAuthorization()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ios-speech-chunks-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let (totalDuration, chunks) = try await sliceAudioIntoChunks(
            inputURL: audioFileURL,
            chunkSeconds: chunkSeconds,
            tempDir: tempDir
        )

        var allTurns: [TranscriptTurn] = []
        let preferOnDevice = recognizer.supportsOnDeviceRecognition

        for chunk in chunks {
            let turns = try await recognizeChunk(
                recognizer: recognizer,
                chunk: chunk,
                requiresOnDevice: preferOnDevice
            )
            allTurns.append(contentsOf: turns)
        }

        let formatted = AudioTranscriptionLimits.formatTurnsToTranscriptText(allTurns)
        return TranscriptResult(
            providerUsed: "apple-speech",
            modelUsed: "SFSpeechRecognizer:\(resolvedLocale)",
            language: resolvedLocale,
            onDevice: preferOnDevice,
            durationSeconds: totalDuration,
            turns: allTurns,
            text: formatted
        )
    }

    private func normalizeLocaleIdentifier(_ lang: String) -> String {
        let trimmed = lang.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "zh-hk", "yue", "yue-hant-hk", "cantonese": return "zh-HK"
        case "zh-tw", "zh-hant", "zh-hant-tw": return "zh-TW"
        case "zh-cn", "zh-hans", "zh-hans-cn": return "zh-CN"
        case "en", "en-us": return "en-US"
        case "auto", "": return "auto"
        default: return trimmed
        }
    }

    private func resolveRecognizer(for language: String) throws -> (locale: String, recognizer: SFSpeechRecognizer) {
        let normalized = normalizeLocaleIdentifier(language)
        if normalized == "auto" {
            let candidates = ["zh-HK", "zh-TW", "en-US", "zh-CN"]
            // Prefer an available on-device recognizer first
            for candidate in candidates {
                if let rec = SFSpeechRecognizer(locale: Locale(identifier: candidate)),
                   rec.isAvailable,
                   rec.supportsOnDeviceRecognition {
                    return (candidate, rec)
                }
            }
            // Fall back to any available recognizer (including server-assisted for zh-TW)
            for candidate in candidates {
                if let rec = SFSpeechRecognizer(locale: Locale(identifier: candidate)), rec.isAvailable {
                    return (candidate, rec)
                }
            }
            throw AppStoreError.providerUnavailable(
                provider: uiText("Apple 語音辨識"),
                message: uiText("此裝置目前沒有可用的 Apple 語音辨識語言模型。")
            )
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: normalized)),
              recognizer.isAvailable else {
            throw AppStoreError.providerUnavailable(
                provider: uiText("Apple 語音辨識"),
                message: uiText("Apple 語音辨識目前無法使用語言「{0}」，請檢查網路連線或改用雲端 AI 語音轉錄。", normalized)
            )
        }
        return (normalized, recognizer)
    }

    private func ensureSpeechAuthorization() async throws {
        let status = SFSpeechRecognizer.authorizationStatus()
        switch status {
        case .authorized:
            return
        case .denied, .restricted:
            throw AppStoreError.providerUnavailable(
                provider: uiText("Apple 語音辨識"),
                message: uiText("未取得語音辨識權限，請至「設定 → 隱私權與安全性 → 語音辨識」開啟權限。")
            )
        case .notDetermined:
            let granted = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { newStatus in
                    continuation.resume(returning: newStatus == .authorized)
                }
            }
            guard granted else {
                throw AppStoreError.providerUnavailable(
                    provider: uiText("Apple 語音辨識"),
                    message: uiText("使用者未授權語音辨識功能，無法執行本機轉錄。")
                )
            }
        @unknown default:
            throw AppStoreError.providerUnavailable(
                provider: uiText("Apple 語音辨識"),
                message: uiText("無法確認語音辨識權限狀態。")
            )
        }
    }

    private struct AudioChunk: Sendable {
        let url: URL
        let startSeconds: Double
        let durationSeconds: Double
    }

    private func sliceAudioIntoChunks(
        inputURL: URL,
        chunkSeconds: Int,
        tempDir: URL
    ) async throws -> (totalDuration: Double, chunks: [AudioChunk]) {
        let asset = AVURLAsset(url: inputURL)
        let cmDuration = try await asset.load(.duration)
        let totalDuration = CMTimeGetSeconds(cmDuration)
        guard totalDuration.isFinite, totalDuration > 0 else {
            throw AppStoreError.invalidInput(uiText("音訊檔案長度無效或為空，無法進行語音辨識。"))
        }

        if totalDuration <= Double(chunkSeconds) {
            return (totalDuration, [AudioChunk(url: inputURL, startSeconds: 0, durationSeconds: totalDuration)])
        }

        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        var chunks: [AudioChunk] = []
        var offset: Double = 0
        var index = 0

        while offset < totalDuration {
            let length = min(Double(chunkSeconds), totalDuration - offset)
            if length < 0.1 { break }
            let startTime = CMTime(seconds: offset, preferredTimescale: 600)
            let durationTime = CMTime(seconds: length, preferredTimescale: 600)
            let timeRange = CMTimeRange(start: startTime, duration: durationTime)

            let chunkM4A = tempDir.appendingPathComponent("chunk_\(index).m4a")
            if let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A),
               exportSession.supportedFileTypes.contains(.m4a) {
                exportSession.outputURL = chunkM4A
                exportSession.outputFileType = .m4a
                exportSession.timeRange = timeRange
                await exportSession.export()
                if exportSession.status == .completed && FileManager.default.fileExists(atPath: chunkM4A.path) {
                    chunks.append(AudioChunk(url: chunkM4A, startSeconds: offset, durationSeconds: length))
                    offset += length
                    index += 1
                    continue
                }
            }

            let chunkWAV = tempDir.appendingPathComponent("chunk_\(index).wav")
            try sliceViaAVAudioFile(inputURL: inputURL, outputURL: chunkWAV, startSeconds: offset, durationSeconds: length)
            chunks.append(AudioChunk(url: chunkWAV, startSeconds: offset, durationSeconds: length))
            offset += length
            index += 1
        }

        return (totalDuration, chunks)
    }

    private func sliceViaAVAudioFile(
        inputURL: URL,
        outputURL: URL,
        startSeconds: Double,
        durationSeconds: Double
    ) throws {
        let reader = try AVAudioFile(forReading: inputURL)
        let format = reader.processingFormat
        let sampleRate = format.sampleRate
        let startFrame = AVAudioFramePosition(startSeconds * sampleRate)
        let targetFrames = AVAudioFramePosition(durationSeconds * sampleRate)
        guard startFrame < reader.length else { return }

        reader.framePosition = startFrame
        let remaining = min(targetFrames, reader.length - startFrame)
        guard remaining > 0 else { return }

        let wavSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let writer = try AVAudioFile(forWriting: outputURL, settings: wavSettings)
        let capacity: AVAudioFrameCount = 8192
        var left = remaining

        while left > 0 {
            let toRead = AVAudioFrameCount(min(AVAudioFramePosition(capacity), left))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: toRead) else {
                throw AppStoreError.providerUnavailable(
                    provider: uiText("Apple 語音辨識"),
                    message: uiText("無法配置音訊分段緩衝區。")
                )
            }
            try reader.read(into: buffer, frameCount: toRead)
            if buffer.frameLength == 0 { break }
            try writer.write(from: buffer)
            left -= AVAudioFramePosition(buffer.frameLength)
        }
    }

    private func recognizeChunk(
        recognizer: SFSpeechRecognizer,
        chunk: AudioChunk,
        requiresOnDevice: Bool
    ) async throws -> [TranscriptTurn] {
        let request = SFSpeechURLRecognitionRequest(url: chunk.url)
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        request.requiresOnDeviceRecognition = requiresOnDevice

        return try await withCheckedThrowingContinuation { continuation in
            final class CompletionState: @unchecked Sendable {
                private let lock = NSLock()
                private var finished = false
                var task: SFSpeechRecognitionTask?

                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    if finished { return false }
                    finished = true
                    return true
                }
            }

            let state = CompletionState()
            let completeOnce: @Sendable (Result<[TranscriptTurn], Error>) -> Void = { result in
                guard state.claim() else { return }
                continuation.resume(with: result)
            }

            let timeoutWork = DispatchWorkItem {
                state.task?.cancel()
                completeOnce(.failure(AppStoreError.providerUnavailable(
                    provider: uiText("Apple 語音辨識"),
                    message: uiText("語音辨識分段處理逾時（{0}）。", AudioTranscriptionLimits.formatSecondsToHMS(chunk.startSeconds))
                )))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 120.0, execute: timeoutWork)

            state.task = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    let nsErr = error as NSError
                    if nsErr.domain == "kAFAssistantErrorDomain" && nsErr.code == 1110 {
                        timeoutWork.cancel()
                        completeOnce(.success([]))
                        return
                    }
                    timeoutWork.cancel()
                    completeOnce(.failure(AppStoreError.providerUnavailable(
                        provider: uiText("Apple 語音辨識"),
                        message: error.localizedDescription
                    )))
                    return
                }

                if let result, result.isFinal {
                    timeoutWork.cancel()
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else {
                        completeOnce(.success([]))
                        return
                    }
                    let turn = TranscriptTurn(
                        start: AudioTranscriptionLimits.formatSecondsToHMS(chunk.startSeconds),
                        end: AudioTranscriptionLimits.formatSecondsToHMS(chunk.startSeconds + chunk.durationSeconds),
                        speaker: "發言者",
                        text: text
                    )
                    completeOnce(.success([turn]))
                }
            }
        }
    }
    #endif
}

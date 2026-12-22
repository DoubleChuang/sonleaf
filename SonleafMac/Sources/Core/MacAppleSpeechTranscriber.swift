import MeetingRecorderCore
import Foundation
import AVFoundation
import Speech
import MeetingRecorderKit

public final class MacAppleSpeechTranscriber: AppleSpeechRecognizing, @unchecked Sendable {
    private let chunkSeconds: Int
    private let storageManager: AudioStorageManager?

    public init(chunkSeconds: Int = 45, storageManager: AudioStorageManager? = nil) {
        self.chunkSeconds = max(10, min(chunkSeconds, 300))
        self.storageManager = storageManager
    }

    public func transcribe(audioFileURL: URL, language: String) async throws -> TranscriptResult {
        let didStartFileScope = audioFileURL.startAccessingSecurityScopedResource()
        defer {
            if didStartFileScope {
                audioFileURL.stopAccessingSecurityScopedResource()
            }
        }

        let runTranscription: (URL) async throws -> TranscriptResult = { [chunkSeconds] targetURL in
            _ = try AudioTranscriptionLimits.validateAudioFile(at: targetURL)

            let (resolvedLocale, recognizer) = try self.resolveRecognizer(language: language)
            try await self.ensureSpeechAuthorization()

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("mmp-mac-speech-\(UUID().uuidString)", isDirectory: true)
            defer {
                try? FileManager.default.removeItem(at: tempDir)
            }

            let (totalDuration, chunks) = try await Self.sliceAudioIntoChunks(
                inputURL: targetURL,
                chunkSeconds: chunkSeconds,
                tempDir: tempDir
            )

            let useOnDevice = recognizer.supportsOnDeviceRecognition
            var allTurns: [TranscriptTurn] = []
            for chunk in chunks {
                let turns = try await Self.recognizeChunk(
                    recognizer: recognizer,
                    chunk: chunk,
                    requiresOnDevice: useOnDevice
                )
                allTurns.append(contentsOf: turns)
            }

            let formattedText = AudioTranscriptionLimits.formatTurnsToTranscriptText(allTurns)
            guard !formattedText.isEmpty else {
                throw AppStoreError.providerBadResponse(
                    provider: uiText("Apple 語音辨識"),
                    message: uiText("未偵測到清晰的語音內容，請確認音訊音量或改用雲端 AI 語音轉錄。")
                )
            }

            return TranscriptResult(
                providerUsed: "apple-speech",
                modelUsed: "SFSpeechRecognizer:\(resolvedLocale)",
                language: resolvedLocale,
                onDevice: useOnDevice,
                durationSeconds: totalDuration,
                turns: allTurns,
                text: formattedText
            )
        }

        if let storageManager,
           storageManager.loadConfig().activePreset != .appDocuments,
           !FileManager.default.isReadableFile(atPath: audioFileURL.path) {
            return try await storageManager.withScopedDirectoryAccess { _ in
                try await runTranscription(audioFileURL)
            }
        }

        return try await runTranscription(audioFileURL)
    }

    // MARK: - Locale & Authorization

    private func normalizeLocaleIdentifier(_ lang: String) -> String {
        let trimmed = lang.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "zh-hk", "yue", "yue-hant-hk", "cantonese":
            return "zh-HK"
        case "zh-tw", "zh-hant", "zh-hant-tw":
            return "zh-TW"
        case "zh-cn", "zh-hans", "zh-hans-cn":
            return "zh-CN"
        case "en", "en-us":
            return "en-US"
        case "auto", "":
            return "auto"
        default:
            return trimmed
        }
    }

    private func resolveRecognizer(language: String) throws -> (locale: String, recognizer: SFSpeechRecognizer) {
        let normalized = normalizeLocaleIdentifier(language)
        if normalized == "auto" {
            let candidates = ["zh-TW", "zh-HK", "en-US", "zh-CN"]
            // Prefer a locale that supports on-device recognition when available, otherwise any available locale.
            for candidate in candidates {
                if let rec = SFSpeechRecognizer(locale: Locale(identifier: candidate)),
                   rec.isAvailable,
                   rec.supportsOnDeviceRecognition {
                    return (candidate, rec)
                }
            }
            for candidate in candidates {
                if let rec = SFSpeechRecognizer(locale: Locale(identifier: candidate)),
                   rec.isAvailable {
                    return (candidate, rec)
                }
            }
            throw AppStoreError.providerUnavailable(
                provider: uiText("Apple 語音辨識"),
                message: uiText("目前無法使用系統內建語音辨識服務，請檢查網路連線或改用雲端 AI 轉錄。")
            )
        }

        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: normalized)) else {
            throw AppStoreError.invalidInput(uiText("Apple 語音辨識不支援語言設定「{0}」。", normalized))
        }
        guard rec.isAvailable else {
            throw AppStoreError.providerUnavailable(
                provider: uiText("Apple 語音辨識"),
                message: uiText("語音辨識服務暫時無法使用（語言：{0}）。", normalized)
            )
        }
        return (normalized, rec)
    }

    private func ensureSpeechAuthorization() async throws {
        let status = SFSpeechRecognizer.authorizationStatus()
        switch status {
        case .authorized:
            return
        case .denied:
            throw AppStoreError.storagePermissionDenied(uiText("尚未開啟「語音辨識」權限，請至「系統設定 → 隱私權與安全性 → 語音辨識」允許「Sonleaf 聲箋」。"))
        case .restricted:
            throw AppStoreError.storagePermissionDenied(uiText("此裝置的「語音辨識」功能受系統限制。"))
        case .notDetermined:
            let granted = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { newStatus in
                    continuation.resume(returning: newStatus == .authorized)
                }
            }
            if !granted {
                throw AppStoreError.storagePermissionDenied(uiText("未取得「語音辨識」授權，無法使用 Apple 內建語音轉錄。"))
            }
        @unknown default:
            throw AppStoreError.storagePermissionDenied(uiText("無法確認「語音辨識」權限狀態。"))
        }
    }

    // MARK: - Audio Chunking & Recognition

    private struct AudioChunk {
        let url: URL
        let startSeconds: Double
        let durationSeconds: Double
    }

    private static func sliceAudioIntoChunks(
        inputURL: URL,
        chunkSeconds: Int,
        tempDir: URL
    ) async throws -> (totalDuration: Double, chunks: [AudioChunk]) {
        let asset = AVURLAsset(url: inputURL)
        let cmDuration = try await asset.load(.duration)
        let totalDuration = CMTimeGetSeconds(cmDuration)
        guard totalDuration.isFinite, totalDuration > 0 else {
            throw AppStoreError.invalidInput(uiText("音訊檔案長度無效或為空：{0}", inputURL.lastPathComponent))
        }

        if totalDuration <= Double(chunkSeconds) {
            return (totalDuration, [AudioChunk(url: inputURL, startSeconds: 0, durationSeconds: totalDuration)])
        }

        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        var chunks: [AudioChunk] = []
        var offset: Double = 0
        var index = 0

        while offset < totalDuration {
            let len = min(Double(chunkSeconds), totalDuration - offset)
            if len < 0.1 { break }
            let startTime = CMTime(seconds: offset, preferredTimescale: 600)
            let durTime = CMTime(seconds: len, preferredTimescale: 600)
            let timeRange = CMTimeRange(start: startTime, duration: durTime)

            let chunkM4A = tempDir.appendingPathComponent("chunk_\(index).m4a")
            if let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A),
               exportSession.supportedFileTypes.contains(.m4a) {
                exportSession.outputURL = chunkM4A
                exportSession.outputFileType = .m4a
                exportSession.timeRange = timeRange
                await exportSession.export()
                if exportSession.status == .completed && FileManager.default.fileExists(atPath: chunkM4A.path) {
                    chunks.append(AudioChunk(url: chunkM4A, startSeconds: offset, durationSeconds: len))
                    offset += len
                    index += 1
                    continue
                }
            }

            let chunkWAV = tempDir.appendingPathComponent("chunk_\(index).wav")
            try sliceViaAVAudioFile(inputURL: inputURL, outputURL: chunkWAV, startSeconds: offset, durationSeconds: len)
            chunks.append(AudioChunk(url: chunkWAV, startSeconds: offset, durationSeconds: len))
            offset += len
            index += 1
        }

        return (totalDuration, chunks)
    }

    private static func sliceViaAVAudioFile(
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
        let remainingAvailable = min(targetFrames, reader.length - startFrame)
        guard remainingAvailable > 0 else { return }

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
        var left = remainingAvailable
        while left > 0 {
            let toRead = AVAudioFrameCount(min(AVAudioFramePosition(capacity), left))
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: toRead) else {
                throw AppStoreError.providerUnavailable(provider: uiText("Apple 語音辨識"), message: uiText("無法配置音訊切割緩衝區。"))
            }
            try reader.read(into: buf, frameCount: toRead)
            if buf.frameLength == 0 { break }
            try writer.write(from: buf)
            left -= AVAudioFramePosition(buf.frameLength)
        }
    }

    private static func recognizeChunk(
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
                    lock.withLock {
                        if finished { return false }
                        finished = true
                        return true
                    }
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
                    message: uiText("音訊片段辨識逾時（{0}）。", AudioTranscriptionLimits.formatSecondsToHMS(chunk.startSeconds))
                )))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 120.0, execute: timeoutWork)

            state.task = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    let nsErr = error as NSError
                    // Code 1110 ("No speech detected") -> empty turns cleanly
                    if nsErr.domain == "kAFAssistantErrorDomain" && nsErr.code == 1110 {
                        timeoutWork.cancel()
                        completeOnce(.success([]))
                        return
                    }
                    timeoutWork.cancel()
                    completeOnce(.failure(AppStoreError.providerBadResponse(
                        provider: uiText("Apple 語音辨識"),
                        message: error.localizedDescription
                    )))
                    return
                }

                if let result, result.isFinal {
                    timeoutWork.cancel()
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if text.isEmpty {
                        completeOnce(.success([]))
                        return
                    }
                    let startStr = AudioTranscriptionLimits.formatSecondsToHMS(chunk.startSeconds)
                    let endStr = AudioTranscriptionLimits.formatSecondsToHMS(chunk.startSeconds + chunk.durationSeconds)
                    let turn = TranscriptTurn(
                        start: startStr,
                        end: endStr,
                        speaker: "發言人 1",
                        text: text
                    )
                    completeOnce(.success([turn]))
                }
            }
        }
    }
}

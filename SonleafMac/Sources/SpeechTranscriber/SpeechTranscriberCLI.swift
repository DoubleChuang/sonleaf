import Foundation
import AVFoundation
import Speech
import MacRecorderCore

private struct TranscriberOptions {
    var inputPath: String?
    var lang: String = "auto"
    var chunkSeconds: Int = 45
    var onDeviceOnly: Bool = false
    var jsonOutput: Bool = false
    var listLocales: Bool = false
    var showHelp: Bool = false
}

private struct TranscriptTurn: Codable {
    let start: String
    let end: String
    let speaker: String
    let text: String
}

private struct TranscriptSuccessPayload: Codable {
    let ok: Bool
    let providerUsed: String
    let modelUsed: String
    let language: String
    let onDevice: Bool
    let durationSeconds: Double
    let chunksProcessed: Int
    let turns: [TranscriptTurn]
    let text: String
}

private struct TranscriptErrorPayload: Codable {
    let ok: Bool
    let errorCode: String
    let message: String
    let locale: String?
    let supportsOnDevice: Bool?
}

private enum SpeechCLIError: Error, LocalizedError {
    case invalidInput(String)
    case inputNotFound(String)
    case speechAuthDenied(String)
    case speechOnDeviceUnavailable(locale: String, message: String)
    case speechUnavailable(locale: String, message: String)
    case chunkingFailed(String)
    case recognitionFailed(String)

    var errorCode: String {
        switch self {
        case .invalidInput: return "INVALID_INPUT"
        case .inputNotFound: return "INPUT_NOT_FOUND"
        case .speechAuthDenied: return "SPEECH_AUTH_DENIED"
        case .speechOnDeviceUnavailable: return "SPEECH_ON_DEVICE_UNAVAILABLE"
        case .speechUnavailable: return "SPEECH_UNAVAILABLE"
        case .chunkingFailed: return "AUDIO_CHUNKING_FAILED"
        case .recognitionFailed: return "SPEECH_RECOGNITION_FAILED"
        }
    }

    var exitCode: Int32 {
        switch self {
        case .invalidInput, .inputNotFound: return 1
        case .speechAuthDenied: return 2
        case .speechUnavailable: return 3
        case .speechOnDeviceUnavailable: return 4
        case .chunkingFailed, .recognitionFailed: return 5
        }
    }

    var localeValue: String? {
        switch self {
        case .speechOnDeviceUnavailable(let loc, _), .speechUnavailable(let loc, _):
            return loc
        default:
            return nil
        }
    }

    var supportsOnDeviceValue: Bool? {
        switch self {
        case .speechOnDeviceUnavailable:
            return false
        default:
            return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidInput(let msg),
             .inputNotFound(let msg),
             .speechAuthDenied(let msg),
             .speechOnDeviceUnavailable(_, let msg),
             .speechUnavailable(_, let msg),
             .chunkingFailed(let msg),
             .recognitionFailed(let msg):
            return msg
        }
    }
}

private func printHelp() {
    print("""
    meeting-speech-transcribe — Apple Speech Framework Transcriber CLI

    Usage:
      meeting-speech-transcribe --input <audio_path> [--lang zh-HK|zh-TW|en-US|zh-CN|auto] [--chunk-seconds 45] [--on-device-only true|false] [--json]
      meeting-speech-transcribe --list-locales [--json]

    Options:
      --input <path>               Input audio file (.m4a, .wav, .mp3, .caf, .aac)
      --lang <locale|auto>         zh-HK | zh-TW | en-US | zh-CN | auto (default: auto)
      --chunk-seconds <int>        Chunk window in seconds (default: 45)
      --on-device-only [true|false] Require on-device SFSpeechRecognizer support
      --list-locales               Report locale availability & on-device support
      --json                       Emit JSON output
      -h, --help                   Show help
    """)
}

private func parseBoolToken(_ value: String) -> Bool? {
    switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "true", "1", "yes", "on": return true
    case "false", "0", "no", "off": return false
    default: return nil
    }
}

private func parseOptions(_ args: [String]) throws -> TranscriberOptions {
    var opts = TranscriberOptions()
    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            opts.showHelp = true
        case "--json":
            opts.jsonOutput = true
        case "--list-locales":
            opts.listLocales = true
        case "--input":
            i += 1
            guard i < args.count else { throw SpeechCLIError.invalidInput("Missing value for --input") }
            opts.inputPath = args[i]
        case "--lang":
            i += 1
            guard i < args.count else { throw SpeechCLIError.invalidInput("Missing value for --lang") }
            opts.lang = args[i]
        case "--chunk-seconds":
            i += 1
            guard i < args.count, let val = Int(args[i]), val >= 5, val <= 600 else {
                throw SpeechCLIError.invalidInput("Invalid --chunk-seconds value (expected 5...600).")
            }
            opts.chunkSeconds = val
        case "--on-device-only":
            if i + 1 < args.count, let parsed = parseBoolToken(args[i + 1]) {
                opts.onDeviceOnly = parsed
                i += 1
            } else {
                opts.onDeviceOnly = true
            }
        default:
            throw SpeechCLIError.invalidInput("Unknown argument: \(arg)")
        }
        i += 1
    }
    return opts
}

private func formatTimestamp(_ seconds: Double) -> String {
    let clamped = max(0, Int(seconds.rounded(.down)))
    let h = clamped / 3600
    let m = (clamped % 3600) / 60
    let s = clamped % 60
    return String(format: "%02d:%02d:%02d", h, m, s)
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

private func resolveRecognizer(lang: String, onDeviceOnly: Bool) throws -> (locale: String, recognizer: SFSpeechRecognizer) {
    let normalized = normalizeLocaleIdentifier(lang)
    if normalized == "auto" {
        let candidateOrder = ["zh-HK", "en-US", "zh-TW", "zh-CN"]
        for candidate in candidateOrder {
            if let rec = SFSpeechRecognizer(locale: Locale(identifier: candidate)), rec.isAvailable {
                if !onDeviceOnly || rec.supportsOnDeviceRecognition {
                    return (candidate, rec)
                }
            }
        }
        if onDeviceOnly {
            throw SpeechCLIError.speechOnDeviceUnavailable(
                locale: "auto",
                message: "No on-device SFSpeechRecognizer locale is available on this Mac."
            )
        }
        throw SpeechCLIError.speechUnavailable(
            locale: "auto",
            message: "No SFSpeechRecognizer locale is available on this Mac."
        )
    }

    guard let rec = SFSpeechRecognizer(locale: Locale(identifier: normalized)) else {
        throw SpeechCLIError.speechUnavailable(
            locale: normalized,
            message: "SFSpeechRecognizer does not support locale '\(normalized)'."
        )
    }
    if !rec.isAvailable {
        throw SpeechCLIError.speechUnavailable(
            locale: normalized,
            message: "SFSpeechRecognizer is currently unavailable for locale '\(normalized)'."
        )
    }
    if onDeviceOnly && !rec.supportsOnDeviceRecognition {
        throw SpeechCLIError.speechOnDeviceUnavailable(
            locale: normalized,
            message: "On-device speech recognition is not supported for locale '\(normalized)' on this Mac (requires server recognition or cloud provider failover)."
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
        throw SpeechCLIError.speechAuthDenied("Speech Recognition permission denied in System Settings → Privacy & Security → Speech Recognition.")
    case .restricted:
        throw SpeechCLIError.speechAuthDenied("Speech Recognition is restricted on this Mac.")
    case .notDetermined:
        let granted = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { newStatus in
                continuation.resume(returning: newStatus == .authorized)
            }
        }
        if !granted {
            throw SpeechCLIError.speechAuthDenied("Speech Recognition permission was not granted.")
        }
    @unknown default:
        throw SpeechCLIError.speechAuthDenied("Unknown Speech Recognition authorization status.")
    }
}

private struct AudioChunk {
    let url: URL
    let startSeconds: Double
    let durationSeconds: Double
    let isTemporary: Bool
}

private func sliceAudioIntoChunks(inputURL: URL, chunkSeconds: Int, tempDir: URL) async throws -> (totalDuration: Double, chunks: [AudioChunk]) {
    let asset = AVURLAsset(url: inputURL)
    let cmDuration = try await asset.load(.duration)
    let totalDuration = CMTimeGetSeconds(cmDuration)
    guard totalDuration.isFinite, totalDuration > 0 else {
        throw SpeechCLIError.invalidInput("Input audio has zero or invalid duration: \(inputURL.path)")
    }

    if totalDuration <= Double(chunkSeconds) {
        return (totalDuration, [AudioChunk(url: inputURL, startSeconds: 0, durationSeconds: totalDuration, isTemporary: false)])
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
                chunks.append(AudioChunk(url: chunkM4A, startSeconds: offset, durationSeconds: len, isTemporary: true))
                offset += len
                index += 1
                continue
            }
        }

        // Fallback to AVAudioFile frame slicing to WAV
        let chunkWAV = tempDir.appendingPathComponent("chunk_\(index).wav")
        try sliceViaAVAudioFile(inputURL: inputURL, outputURL: chunkWAV, startSeconds: offset, durationSeconds: len)
        chunks.append(AudioChunk(url: chunkWAV, startSeconds: offset, durationSeconds: len, isTemporary: true))
        offset += len
        index += 1
    }

    return (totalDuration, chunks)
}

private func sliceViaAVAudioFile(inputURL: URL, outputURL: URL, startSeconds: Double, durationSeconds: Double) throws {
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
            throw SpeechCLIError.chunkingFailed("Failed to allocate AVAudioPCMBuffer for slicing.")
        }
        try reader.read(into: buf, frameCount: toRead)
        if buf.frameLength == 0 { break }
        try writer.write(from: buf)
        left -= AVAudioFramePosition(buf.frameLength)
    }
}

private func recognizeChunk(
    recognizer: SFSpeechRecognizer,
    chunk: AudioChunk,
    onDeviceOnly: Bool
) async throws -> [TranscriptTurn] {
    let request = SFSpeechURLRecognitionRequest(url: chunk.url)
    request.shouldReportPartialResults = false
    request.taskHint = .dictation
    if onDeviceOnly {
        request.requiresOnDeviceRecognition = true
    }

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
            completeOnce(.failure(SpeechCLIError.recognitionFailed("Speech recognition timed out for chunk at \(formatTimestamp(chunk.startSeconds)).")))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120.0, execute: timeoutWork)

        state.task = recognizer.recognitionTask(with: request) { result, error in
            if let error {
                let nsErr = error as NSError
                // Code 1110 ("No speech detected") -> return empty turns cleanly
                if nsErr.domain == "kAFAssistantErrorDomain" && nsErr.code == 1110 {
                    timeoutWork.cancel()
                    completeOnce(.success([]))
                    return
                }
                timeoutWork.cancel()
                completeOnce(.failure(SpeechCLIError.recognitionFailed(error.localizedDescription)))
                return
            }

            if let result, result.isFinal {
                timeoutWork.cancel()
                let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    completeOnce(.success([]))
                    return
                }
                let startSec = chunk.startSeconds
                let endSec = chunk.startSeconds + chunk.durationSeconds
                let turn = TranscriptTurn(
                    start: formatTimestamp(startSec),
                    end: formatTimestamp(endSec),
                    speaker: "Speaker 1",
                    text: text
                )
                completeOnce(.success([turn]))
            }
        }
    }
}

private func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

private struct LocaleStatusEntry: Codable {
    let locale: String
    let available: Bool
    let onDevice: Bool
}

@main
struct SpeechTranscriberCLIEntry {
    static func main() async {
        do {
            let opts = try parseOptions(CommandLine.arguments)
            if opts.showHelp {
                printHelp()
                return
            }

            if opts.listLocales {
                let locales = ["zh-HK", "zh-TW", "en-US", "zh-CN"]
                let entries = locales.map { loc -> LocaleStatusEntry in
                    let rec = SFSpeechRecognizer(locale: Locale(identifier: loc))
                    return LocaleStatusEntry(
                        locale: loc,
                        available: rec?.isAvailable ?? false,
                        onDevice: rec?.supportsOnDeviceRecognition ?? false
                    )
                }
                if opts.jsonOutput {
                    printJSON(entries)
                } else {
                    for e in entries {
                        print("\(e.locale): available=\(e.available), onDevice=\(e.onDevice)")
                    }
                }
                return
            }

            guard let inputPath = opts.inputPath, !inputPath.isEmpty else {
                throw SpeechCLIError.invalidInput("Missing --input <audio_path>.")
            }
            let inputURL = URL(fileURLWithPath: inputPath)
            guard FileManager.default.fileExists(atPath: inputURL.path) else {
                throw SpeechCLIError.inputNotFound("Input audio file not found: \(inputURL.path)")
            }

            // Check recognizer & on-device capability BEFORE interactive authorization so
            // --on-device-only true with zh-TW/zh-CN returns SPEECH_ON_DEVICE_UNAVAILABLE deterministically.
            let (resolvedLocale, recognizer) = try resolveRecognizer(lang: opts.lang, onDeviceOnly: opts.onDeviceOnly)

            try await ensureSpeechAuthorization()

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("mmp-speech-chunks-\(UUID().uuidString)", isDirectory: true)
            defer {
                try? FileManager.default.removeItem(at: tempDir)
            }

            let (totalDuration, chunks) = try await sliceAudioIntoChunks(
                inputURL: inputURL,
                chunkSeconds: opts.chunkSeconds,
                tempDir: tempDir
            )

            var allTurns: [TranscriptTurn] = []
            for chunk in chunks {
                let turns = try await recognizeChunk(
                    recognizer: recognizer,
                    chunk: chunk,
                    onDeviceOnly: opts.onDeviceOnly
                )
                allTurns.append(contentsOf: turns)
            }

            let formattedText = allTurns
                .map { "[\($0.start) - \($0.end)] \($0.speaker): \($0.text)" }
                .joined(separator: "\n")

            let payload = TranscriptSuccessPayload(
                ok: true,
                providerUsed: "apple-speech",
                modelUsed: "SFSpeechRecognizer:\(resolvedLocale)",
                language: resolvedLocale,
                onDevice: opts.onDeviceOnly || recognizer.supportsOnDeviceRecognition,
                durationSeconds: totalDuration,
                chunksProcessed: chunks.count,
                turns: allTurns,
                text: formattedText
            )

            if opts.jsonOutput {
                printJSON(payload)
            } else {
                print("語音轉文字完成 (\(payload.modelUsed), chunks: \(payload.chunksProcessed))")
                print(payload.text)
            }
        } catch let speechErr as SpeechCLIError {
            if CommandLine.arguments.contains("--json") {
                printJSON(TranscriptErrorPayload(
                    ok: false,
                    errorCode: speechErr.errorCode,
                    message: speechErr.localizedDescription,
                    locale: speechErr.localeValue,
                    supportsOnDevice: speechErr.supportsOnDeviceValue
                ))
            } else {
                fputs("Error [\(speechErr.errorCode)]: \(speechErr.localizedDescription)\n", stderr)
            }
            Foundation.exit(speechErr.exitCode)
        } catch {
            if CommandLine.arguments.contains("--json") {
                printJSON(TranscriptErrorPayload(
                    ok: false,
                    errorCode: "SPEECH_ERROR",
                    message: error.localizedDescription,
                    locale: nil,
                    supportsOnDevice: nil
                ))
            } else {
                fputs("Error [SPEECH_ERROR]: \(error.localizedDescription)\n", stderr)
            }
            Foundation.exit(5)
        }
    }
}

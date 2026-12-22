import MeetingRecorderCore
import Foundation

public protocol AudioTranscribing: Sendable {
    func transcribe(
        audioFileURL: URL,
        endpoint: ResolvedAIEndpoint,
        language: String
    ) async throws -> TranscriptResult
}

public protocol AppleSpeechRecognizing: Sendable {
    func transcribe(audioFileURL: URL, language: String) async throws -> TranscriptResult
}

public struct AudioFileMetadata: Equatable, Sendable {
    public let url: URL
    public let fileExtension: String
    public let mimeType: String
    public let sizeBytes: Int64

    public init(url: URL, fileExtension: String, mimeType: String, sizeBytes: Int64) {
        self.url = url
        self.fileExtension = fileExtension
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
    }
}

public enum AudioTranscriptionLimits {
    public static let maxAudioBytes: Int64 = 500 * 1024 * 1024
    public static let geminiInlineMaxBytes: Int64 = 14 * 1024 * 1024
    public static let openAIWhisperMaxBytes: Int64 = 25 * 1024 * 1024

    public static let mimeTypesByExtension: [String: String] = [
        "m4a": "audio/mp4",
        "mp4": "audio/mp4",
        "wav": "audio/wav",
        "mp3": "audio/mpeg",
        "aac": "audio/aac",
        "caf": "audio/x-caf",
        "ogg": "audio/ogg",
        "flac": "audio/flac",
        "webm": "audio/webm"
    ]

    public static var supportedExtensions: Set<String> {
        Set(mimeTypesByExtension.keys)
    }

    public static func validateAudioFile(at fileURL: URL) throws -> AudioFileMetadata {
        let ext = fileURL.pathExtension.lowercased()
        guard !ext.isEmpty, let mimeType = mimeTypesByExtension[ext] else {
            throw AppStoreError.invalidInput(
                uiText("不支援的音訊格式「.{0}」，請使用 m4a、mp4、wav、mp3、aac、caf、ogg、flac 或 webm。", ext.isEmpty ? uiText("未知") : ext)
            )
        }

        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw AppStoreError.invalidInput(uiText("找不到音訊檔案：{0}", fileURL.lastPathComponent))
        }

        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fm.attributesOfItem(atPath: fileURL.path)
        } catch {
            throw AppStoreError.invalidInput(uiText("無法讀取音訊檔案資訊：{0}", error.localizedDescription))
        }

        let sizeNumber = attributes[.size] as? NSNumber
        let sizeBytes = sizeNumber?.int64Value ?? 0
        guard sizeBytes > 0 else {
            throw AppStoreError.invalidInput(uiText("音訊檔案為空（0 位元組）：{0}", fileURL.lastPathComponent))
        }
        guard sizeBytes <= maxAudioBytes else {
            throw AppStoreError.inputTooLarge(
                limitBytes: Int(maxAudioBytes),
                actualBytes: Int(min(sizeBytes, Int64(Int.max))),
                message: uiText("音訊檔案超過 500 MB 上限")
            )
        }

        return AudioFileMetadata(url: fileURL, fileExtension: ext, mimeType: mimeType, sizeBytes: sizeBytes)
    }

    public static func formatSecondsToHMS(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    public static func formatTurnsToTranscriptText(_ turns: [TranscriptTurn]) -> String {
        turns.compactMap { turn in
            let cleaned = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            var prefixParts: [String] = []
            if !turn.start.isEmpty {
                prefixParts.append("[\(turn.start)]")
            }
            if let speaker = turn.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
                prefixParts.append("\(speaker):")
            }
            if prefixParts.isEmpty {
                return cleaned
            }
            return "\(prefixParts.joined(separator: " ")) \(cleaned)"
        }.joined(separator: "\n")
    }
}

// MARK: - Gemini Audio Transcriber

public final class GeminiAudioTranscriber: AudioTranscribing, @unchecked Sendable {
    private let transport: any HTTPTransport
    private let inlineThresholdBytes: Int64
    private let maxPollAttempts: Int
    private let pollIntervalNanoseconds: UInt64
    private let maxPollDurationSeconds: TimeInterval

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        inlineThresholdBytes: Int64 = AudioTranscriptionLimits.geminiInlineMaxBytes,
        maxPollAttempts: Int = 120,
        pollIntervalNanoseconds: UInt64 = 1_000_000_000,
        maxPollDurationSeconds: TimeInterval = 180
    ) {
        self.transport = transport
        self.inlineThresholdBytes = inlineThresholdBytes
        self.maxPollAttempts = max(1, maxPollAttempts)
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.maxPollDurationSeconds = maxPollDurationSeconds
    }

    public func transcribe(
        audioFileURL: URL,
        endpoint: ResolvedAIEndpoint,
        language: String
    ) async throws -> TranscriptResult {
        guard let apiKey = endpoint.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            throw AppStoreError.missingCredentials(uiText("尚未設定 Google Gemini API 金鑰。"))
        }
        guard let baseURL = endpoint.baseURL else {
            throw AppStoreError.invalidInput(uiText("缺少 Google Gemini 伺服器網址。"))
        }

        let fileMeta = try AudioTranscriptionLimits.validateAudioFile(at: audioFileURL)
        let model = endpoint.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AIConfiguration.defaultGeminiModel
            : endpoint.model

        if fileMeta.sizeBytes <= inlineThresholdBytes {
            let audioData = try Data(contentsOf: audioFileURL)
            let audioPart: [String: Any] = [
                "inline_data": [
                    "mime_type": fileMeta.mimeType,
                    "data": audioData.base64EncodedString()
                ]
            ]
            return try await callGenerateContent(
                baseURL: baseURL,
                model: model,
                apiKey: apiKey,
                audioPart: audioPart,
                language: language,
                includeJsonSchema: true
            )
        } else {
            let uploaded = try await uploadViaResumableFilesAPI(
                baseURL: baseURL,
                apiKey: apiKey,
                fileURL: audioFileURL,
                fileMeta: fileMeta
            )
            defer {
                if let resourceName = uploaded.name {
                    let deleteBase = baseURL
                    let transportRef = self.transport
                    Task {
                        let normalizedName = resourceName.hasPrefix("files/") ? resourceName : "files/\(resourceName)"
                        guard let deleteURL = URL(string: "\(deleteBase.absoluteString)/v1beta/\(normalizedName)") else {
                            return
                        }
                        var req = URLRequest(url: deleteURL)
                        req.httpMethod = "DELETE"
                        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
                        _ = try? await transportRef.send(req)
                    }
                }
            }
            let audioPart: [String: Any] = [
                "file_data": [
                    "mime_type": uploaded.mimeType,
                    "file_uri": uploaded.uri
                ]
            ]
            return try await callGenerateContent(
                baseURL: baseURL,
                model: model,
                apiKey: apiKey,
                audioPart: audioPart,
                language: language,
                includeJsonSchema: true
            )
        }
    }

    private struct UploadedGeminiFile {
        let uri: String
        let name: String?
        let mimeType: String
    }

    private func uploadViaResumableFilesAPI(
        baseURL: URL,
        apiKey: String,
        fileURL: URL,
        fileMeta: AudioFileMetadata
    ) async throws -> UploadedGeminiFile {
        guard let startURL = URL(string: "\(baseURL.absoluteString)/upload/v1beta/files") else {
            throw AppStoreError.invalidInput(uiText("無效的 Gemini Files API 網址。"))
        }

        var startReq = URLRequest(url: startURL)
        startReq.httpMethod = "POST"
        startReq.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        startReq.setValue("resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        startReq.setValue("start", forHTTPHeaderField: "X-Goog-Upload-Command")
        startReq.setValue(String(fileMeta.sizeBytes), forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
        startReq.setValue(fileMeta.mimeType, forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")
        startReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        startReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "file": ["display_name": fileURL.lastPathComponent]
        ])

        let (startData, startResp) = try await transport.send(startReq)
        try throwIfErrorResponse(startResp, data: startData, provider: "Google Gemini Files API", knownSecret: apiKey)

        var fileDict = parseFileObject(from: startData)
        if fileDict?["uri"] == nil,
           let uploadURLString = HTTPUtilities.headerValue("x-goog-upload-url", in: startResp),
           let uploadURL = URL(string: uploadURLString),
           uploadURL.scheme == baseURL.scheme, uploadURL.host == baseURL.host, uploadURL.port == baseURL.port,
           uploadURL.user == nil, uploadURL.password == nil {
            var uploadReq = URLRequest(url: uploadURL)
            uploadReq.httpMethod = "POST"
            uploadReq.setValue(String(fileMeta.sizeBytes), forHTTPHeaderField: "Content-Length")
            uploadReq.setValue("0", forHTTPHeaderField: "X-Goog-Upload-Offset")
            uploadReq.setValue("upload, finalize", forHTTPHeaderField: "X-Goog-Upload-Command")
            uploadReq.setValue(fileMeta.mimeType, forHTTPHeaderField: "Content-Type")

            let (uploadData, uploadResp) = try await transport.uploadFile(uploadReq, fileURL: fileURL)
            try throwIfErrorResponse(uploadResp, data: uploadData, provider: "Google Gemini Files API", knownSecret: apiKey)
            fileDict = parseFileObject(from: uploadData)
        }

        guard var currentFile = fileDict,
              let initialURI = currentFile["uri"] as? String,
              !initialURI.isEmpty
        else {
            throw AppStoreError.providerBadResponse(
                provider: "Google Gemini Files API",
                message: uiText("檔案上傳完成，但未取得有效的 file URI。")
            )
        }

        var state = (currentFile["state"] as? String)?.uppercased()
        let resourceName = currentFile["name"] as? String
        let startedAt = Date()

        if state == "PROCESSING", let resourceName, !resourceName.isEmpty {
            let normalizedName = resourceName.hasPrefix("files/") ? resourceName : "files/\(resourceName)"
            guard let pollURL = URL(string: "\(baseURL.absoluteString)/v1beta/\(normalizedName)") else {
                throw AppStoreError.invalidInput(uiText("無效的 Gemini 檔案狀態查詢網址。"))
            }
            var attempt = 0
            while state == "PROCESSING" && attempt < maxPollAttempts {
                if Date().timeIntervalSince(startedAt) >= maxPollDurationSeconds {
                    throw AppStoreError.providerUnavailable(
                        provider: "Google Gemini Files API",
                        message: uiText("音訊檔案處理逾時（超過 {0} 秒）。", Int(maxPollDurationSeconds))
                    )
                }
                attempt += 1
                try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
                var pollReq = URLRequest(url: pollURL)
                pollReq.httpMethod = "GET"
                pollReq.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

                let (pollData, pollResp) = try await transport.send(pollReq)
                try throwIfErrorResponse(pollResp, data: pollData, provider: "Google Gemini Files API", knownSecret: apiKey)
                if let polled = parseFileObject(from: pollData) {
                    currentFile = polled
                    state = (polled["state"] as? String)?.uppercased()
                }
                if state == "FAILED" {
                    throw AppStoreError.providerBadResponse(
                        provider: "Google Gemini Files API",
                        message: uiText("Gemini 伺服器處理音訊檔案失敗。")
                    )
                }
            }
            if state == "PROCESSING" {
                throw AppStoreError.providerUnavailable(
                    provider: "Google Gemini Files API",
                    message: uiText("音訊檔案仍在處理中，請稍後再試。")
                )
            }
        }

        let finalURI = (currentFile["uri"] as? String) ?? initialURI
        let finalName = (currentFile["name"] as? String) ?? resourceName
        let finalMime = (currentFile["mimeType"] as? String) ?? fileMeta.mimeType
        return UploadedGeminiFile(uri: finalURI, name: finalName, mimeType: finalMime)
    }

    private func parseFileObject(from data: Data) -> [String: Any]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let file = json["file"] as? [String: Any] {
            return file
        }
        if json["uri"] != nil {
            return json
        }
        return nil
    }

    private func callGenerateContent(
        baseURL: URL,
        model: String,
        apiKey: String,
        audioPart: [String: Any],
        language: String,
        includeJsonSchema: Bool
    ) async throws -> TranscriptResult {
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        guard let url = URL(string: "\(baseURL.absoluteString)/v1beta/models/\(encodedModel):generateContent") else {
            throw AppStoreError.invalidInput(uiText("無效的 Gemini 端點網址。"))
        }

        let langHint: String
        let trimmedLang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLang.isEmpty && trimmedLang.lowercased() != "auto" {
            langHint = "Primary audio language hint: \(trimmedLang). If Chinese is spoken, transcribe in Traditional Chinese (繁體中文)."
        } else {
            langHint = "Detect the spoken language automatically. If Chinese is spoken, transcribe in Traditional Chinese (繁體中文)."
        }

        let schema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["language", "segments"],
            "properties": [
                "language": ["type": "string"],
                "segments": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "required": ["start", "end", "speaker", "text"],
                        "properties": [
                            "start": ["type": "string"],
                            "end": ["type": ["string", "null"]],
                            "speaker": ["type": ["string", "null"]],
                            "text": ["type": "string"]
                        ]
                    ]
                ]
            ]
        ]

        let systemPrompt = [
            "You are an accurate verbatim audio transcription engine.",
            "Transcribe the provided meeting audio faithfully into timestamped speaker-labeled segments.",
            langHint,
            "Use \"HH:MM:SS\" format for start and end timestamps, and label distinct speakers.",
            "Return ONLY valid JSON matching { \"language\": string, \"segments\": [{ \"start\": string, \"end\": string|null, \"speaker\": string|null, \"text\": string }] }."
        ].joined(separator: "\n")

        var generationConfig: [String: Any] = [
            "responseMimeType": "application/json",
            "maxOutputTokens": 16384
        ]
        if includeJsonSchema {
            generationConfig["responseJsonSchema"] = schema
        }

        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": systemPrompt]]],
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        ["text": "Transcribe this meeting audio verbatim with timestamps and speaker labels."],
                        audioPart
                    ]
                ]
            ],
            "generationConfig": generationConfig
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await transport.send(request)
        if response.statusCode == 400 && includeJsonSchema {
            let msg = HTTPUtilities.extractErrorMessage(from: data, statusCode: 400)
            if msg.localizedCaseInsensitiveContains("responseJsonSchema") || msg.localizedCaseInsensitiveContains("Unknown name") {
                return try await callGenerateContent(
                    baseURL: baseURL,
                    model: model,
                    apiKey: apiKey,
                    audioPart: audioPart,
                    language: language,
                    includeJsonSchema: false
                )
            }
        }
        try throwIfErrorResponse(response, data: data, provider: "Google Gemini", knownSecret: apiKey)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let first = candidates.first,
              let content = first["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]]
        else {
            throw AppStoreError.providerBadResponse(
                provider: "Google Gemini",
                message: uiText("Gemini 未回傳有效的逐字稿內容。")
            )
        }

        let rawText = parts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !rawText.isEmpty else {
            throw AppStoreError.providerBadResponse(
                provider: "Google Gemini",
                message: uiText("Gemini 回傳的逐字稿內容為空。")
            )
        }

        let jsonString = HTTPUtilities.extractJSONObjectString(from: rawText)
        let looksLikeJSON = rawText.hasPrefix("{") || rawText.hasPrefix("[") || rawText.hasPrefix("```")
        guard let parsedData = jsonString.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: parsedData) as? [String: Any]
        else {
            if looksLikeJSON {
                throw AppStoreError.providerBadResponse(
                    provider: "Google Gemini",
                    message: uiText("Gemini 回傳的逐字稿 JSON 格式不完整或無法解析。")
                )
            }
            let turns = [TranscriptTurn(start: "00:00:00", end: nil, speaker: nil, text: rawText)]
            return TranscriptResult(
                providerUsed: "gemini",
                modelUsed: model,
                language: language == "auto" ? "zh-TW" : language,
                onDevice: false,
                durationSeconds: 0,
                turns: turns,
                text: AudioTranscriptionLimits.formatTurnsToTranscriptText(turns)
            )
        }

        let resolvedLang = (parsed["language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawSegments = parsed["segments"] as? [[String: Any]] else {
            throw AppStoreError.providerBadResponse(
                provider: "Google Gemini",
                message: uiText("Gemini 回傳的逐字稿 JSON 缺少有效的 segments 欄位。")
            )
        }
        var turns: [TranscriptTurn] = []
        for seg in rawSegments {
            guard let text = (seg["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                continue
            }
            let start = (seg["start"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "00:00:00"
            let end = (seg["end"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let speaker = (seg["speaker"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            turns.append(TranscriptTurn(
                start: start.isEmpty ? "00:00:00" : start,
                end: (end?.isEmpty == false) ? end : nil,
                speaker: (speaker?.isEmpty == false) ? speaker : nil,
                text: text
            ))
        }

        let formattedText = AudioTranscriptionLimits.formatTurnsToTranscriptText(turns)
        let finalLanguage: String
        if let resolvedLang, !resolvedLang.isEmpty, resolvedLang.lowercased() != "auto" {
            finalLanguage = resolvedLang
        } else if language.lowercased() != "auto" && !language.isEmpty {
            finalLanguage = language
        } else {
            finalLanguage = "zh-TW"
        }

        return TranscriptResult(
            providerUsed: "gemini",
            modelUsed: model,
            language: finalLanguage,
            onDevice: false,
            durationSeconds: 0,
            turns: turns,
            text: formattedText
        )
    }
}

// MARK: - OpenAI-Compatible Audio Transcriber

public final class OpenAICompatibleAudioTranscriber: AudioTranscribing, @unchecked Sendable {
    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    public func transcribe(
        audioFileURL: URL,
        endpoint: ResolvedAIEndpoint,
        language: String
    ) async throws -> TranscriptResult {
        guard let apiKey = endpoint.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            throw AppStoreError.missingCredentials(uiText("尚未設定語音轉錄 API 金鑰。"))
        }
        guard let baseURL = endpoint.baseURL else {
            throw AppStoreError.invalidInput(uiText("缺少 OpenAI 相容服務網址。"))
        }

        let fileMeta = try AudioTranscriptionLimits.validateAudioFile(at: audioFileURL)
        guard fileMeta.sizeBytes <= AudioTranscriptionLimits.openAIWhisperMaxBytes else {
            throw AppStoreError.inputTooLarge(
                limitBytes: Int(AudioTranscriptionLimits.openAIWhisperMaxBytes),
                actualBytes: Int(fileMeta.sizeBytes),
                message: uiText("OpenAI / Groq 語音轉錄單檔上限為 25 MB，建議改用 Google Gemini 或分割音訊")
            )
        }

        let primaryModel = endpoint.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? OpenAICompatiblePreset.openAI.defaultTranscriptionModel
            : endpoint.model

        // Do not retry a recording on an unselected model with potentially different pricing.
        return try await performTranscription(
            audioFileURL: audioFileURL, fileMeta: fileMeta, baseURL: baseURL,
            model: primaryModel, apiKey: apiKey, language: language
        )
    }

    private func performTranscription(
        audioFileURL: URL,
        fileMeta: AudioFileMetadata,
        baseURL: URL,
        model: String,
        apiKey: String,
        language: String
    ) async throws -> TranscriptResult {
        guard let url = URL(string: "\(baseURL.absoluteString)/audio/transcriptions") else {
            throw AppStoreError.invalidInput(uiText("無效的語音轉錄端點網址。"))
        }

        let audioData = try Data(contentsOf: audioFileURL)
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()

        func appendField(_ name: String, value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append(
            "Content-Disposition: form-data; name=\"file\"; filename=\"audio.\(audioFileURL.pathExtension.filter { $0.isLetter || $0.isNumber })\"\r\n".data(using: .utf8)!
        )
        body.append("Content-Type: \(fileMeta.mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(audioData)
        body.append("\r\n".data(using: .utf8)!)

        appendField("model", value: model)
        if baseURL.host != "api.mistral.ai" {
            appendField("response_format", value: model.contains("whisper") ? "verbose_json" : "json")
        }
        if let langHint = normalizeWhisperLanguageHint(language) {
            appendField("language", value: langHint)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await transport.send(request)

        if response.statusCode == 404 || response.statusCode == 405 {
            let host = baseURL.host?.lowercased() ?? ""
            if model == "gpt-4o-transcribe" && host == "api.openai.com" && response.statusCode == 404 {
                throw AppStoreError.providerBadResponse(
                    provider: "OpenAI",
                    message: uiText("模型 {0} 回傳 HTTP 404，請重新整理模型清單並選擇其他模型。", model)
                )
            }
            throw AppStoreError.providerBadResponse(
                provider: host.isEmpty ? uiText("OpenAI 相容服務") : host,
                message: uiText("此端點不支援音訊轉錄（HTTP {0}）。建議在設定中切換為「Apple 內建語音 + 單一文字整理金鑰」模式，即可使用本機語音辨識搭配現有文字金鑰完成流程。", response.statusCode)
            )
        }

        if response.statusCode == 400 && model == "gpt-4o-transcribe" {
            let msg = SecretRedactor.redact(
                HTTPUtilities.extractErrorMessage(from: data, statusCode: 400),
                knownSecrets: [apiKey]
            )
            throw AppStoreError.providerBadResponse(
                provider: "OpenAI",
                message: "HTTP 400：\(msg)"
            )
        }

        try throwIfErrorResponse(response, data: data, provider: baseURL.host ?? uiText("OpenAI 相容服務"), knownSecret: apiKey)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppStoreError.providerBadResponse(
                provider: baseURL.host ?? uiText("OpenAI 相容服務"),
                message: uiText("語音轉錄回應並非有效的 JSON 格式。")
            )
        }

        let detectedLang = (json["language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = (json["duration"] as? Double) ?? 0
        var turns: [TranscriptTurn] = []

        if let segments = json["segments"] as? [[String: Any]], !segments.isEmpty {
            for seg in segments {
                guard let segText = (seg["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !segText.isEmpty else { continue }
                let startSec = (seg["start"] as? Double) ?? 0
                let endSec = seg["end"] as? Double
                let speaker = (seg["speaker"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                turns.append(TranscriptTurn(
                    start: AudioTranscriptionLimits.formatSecondsToHMS(startSec),
                    end: endSec.map { AudioTranscriptionLimits.formatSecondsToHMS($0) },
                    speaker: (speaker?.isEmpty == false) ? speaker : nil,
                    text: segText
                ))
            }
        } else if let rawText = (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawText.isEmpty {
            for line in rawText.components(separatedBy: .newlines) {
                let cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    turns.append(TranscriptTurn(start: "00:00:00", end: nil, speaker: nil, text: cleaned))
                }
            }
        }

        let formatted = AudioTranscriptionLimits.formatTurnsToTranscriptText(turns)
        return TranscriptResult(
            providerUsed: "openai-compatible",
            modelUsed: model,
            language: (detectedLang?.isEmpty == false) ? detectedLang! : (language == "auto" ? "zh-TW" : language),
            onDevice: false,
            durationSeconds: duration,
            turns: turns,
            text: formatted
        )
    }

    private func normalizeWhisperLanguageHint(_ language: String) -> String? {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "auto" else { return nil }
        if trimmed.lowercased().hasPrefix("zh") { return "zh" }
        if trimmed.lowercased().hasPrefix("en") { return "en" }
        return trimmed.components(separatedBy: CharacterSet(charactersIn: "-_")).first?.lowercased()
    }
}

// MARK: - Apple Speech Bridge & Composite Transcriber

public final class AppleSpeechBridgeTranscriber: AudioTranscribing, @unchecked Sendable {
    private let recognizer: (any AppleSpeechRecognizing)?

    public init(recognizer: (any AppleSpeechRecognizing)? = nil) {
        self.recognizer = recognizer
    }

    public func transcribe(
        audioFileURL: URL,
        endpoint: ResolvedAIEndpoint,
        language: String
    ) async throws -> TranscriptResult {
        _ = try AudioTranscriptionLimits.validateAudioFile(at: audioFileURL)
        guard let recognizer else {
            throw AppStoreError.providerUnavailable(
                provider: uiText("Apple 語音辨識"),
                message: uiText("尚未連結系統語音辨識模組，請確認裝置權限與設定。")
            )
        }
        return try await recognizer.transcribe(audioFileURL: audioFileURL, language: language)
    }
}

public final class CompositeAudioTranscriber: AudioTranscribing, @unchecked Sendable {
    private let gemini: GeminiAudioTranscriber
    private let openAICompatible: OpenAICompatibleAudioTranscriber
    private let appleSpeech: AppleSpeechBridgeTranscriber

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        appleSpeechRecognizer: (any AppleSpeechRecognizing)? = nil,
        inlineThresholdBytes: Int64 = AudioTranscriptionLimits.geminiInlineMaxBytes,
        maxPollAttempts: Int = 120,
        pollIntervalNanoseconds: UInt64 = 1_000_000_000
    ) {
        self.gemini = GeminiAudioTranscriber(
            transport: transport,
            inlineThresholdBytes: inlineThresholdBytes,
            maxPollAttempts: maxPollAttempts,
            pollIntervalNanoseconds: pollIntervalNanoseconds
        )
        self.openAICompatible = OpenAICompatibleAudioTranscriber(transport: transport)
        self.appleSpeech = AppleSpeechBridgeTranscriber(recognizer: appleSpeechRecognizer)
    }

    public func transcribe(
        audioFileURL: URL,
        endpoint: ResolvedAIEndpoint,
        language: String
    ) async throws -> TranscriptResult {
        switch endpoint.provider {
        case .gemini:
            return try await gemini.transcribe(audioFileURL: audioFileURL, endpoint: endpoint, language: language)
        case .openAICompatible:
            return try await openAICompatible.transcribe(audioFileURL: audioFileURL, endpoint: endpoint, language: language)
        case .appleSpeech:
            return try await appleSpeech.transcribe(audioFileURL: audioFileURL, endpoint: endpoint, language: language)
        }
    }

    public func transcribe(
        audioFileURL: URL,
        plan: ResolvedAIPipelineConfig
    ) async throws -> TranscriptResult {
        try await transcribe(
            audioFileURL: audioFileURL,
            endpoint: plan.transcription,
            language: plan.preferredLanguage
        )
    }
}

// MARK: - Shared HTTP Error Mapping

func throwIfErrorResponse(
    _ response: HTTPURLResponse,
    data: Data,
    provider: String,
    knownSecret: String
) throws {
    let status = response.statusCode
    guard !(200...299).contains(status) else { return }

    let rawMessage = HTTPUtilities.extractErrorMessage(from: data, statusCode: status)
    let redacted = SecretRedactor.redact(rawMessage, knownSecrets: [knownSecret])

    if status == 401 || status == 403 {
        throw AppStoreError.authenticationFailed(provider: provider, statusCode: status, message: redacted)
    }
    if status == 429 {
        let retryAfter = HTTPUtilities.extractRetryAfterSeconds(response: response, bodyData: data)
        throw AppStoreError.rateLimited(provider: provider, retryAfterSeconds: retryAfter, message: redacted)
    }
    if status >= 500 {
        throw AppStoreError.providerUnavailable(provider: provider, message: "HTTP \(status)：\(redacted)")
    }
    throw AppStoreError.providerBadResponse(provider: provider, message: "HTTP \(status)：\(redacted)")
}

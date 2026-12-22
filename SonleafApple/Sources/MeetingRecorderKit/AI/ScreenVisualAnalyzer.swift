import MeetingRecorderCore
import Foundation

// MARK: - Swift Native Multimodal Screen Presentation Analyzer (App Store / Sandboxed Engine)

public protocol ScreenVisualAnalyzing: Sendable {
    func analyzeCompanionSlides(
        audioFileURL: URL,
        transcript: TranscriptResult,
        metadata: MinutesMetadata,
        plan: ResolvedAIPipelineConfig
    ) async -> VisualPresentationBrief?
}

public final class CompositeScreenVisualAnalyzer: ScreenVisualAnalyzing, @unchecked Sendable {
    public static let maxFramesPerRequest = 24
    public static let maxTotalImageBytes = 10 * 1024 * 1024
    public static let maxTranscriptContextChars = 16_000

    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    private struct DiskManifest: Decodable {
        struct DiskFrame: Decodable {
            let index: Int?
            let fileName: String
            let timestampSeconds: Double?
            let timestampLabel: String?
        }
        let targetLabel: String?
        let videoFileName: String?
        let frames: [DiskFrame]?
    }

    private struct LoadedFrame {
        let index: Int
        let fileName: String
        let timestampLabel: String
        let mimeType: String
        let base64: String
    }

    private struct RawVisualExtraction: Decodable {
        struct RawHighlight: Decodable {
            let timestamp: String?
            let frameFile: String?
            let slideTitle: String?
            let visualContent: String?
            let keyFiguresOrText: [String]?
            let speakerContext: String?
        }
        let overview: String?
        let slideHighlights: [RawHighlight]?
        let screenOnlyDetails: [String]?
        let visualActionImplications: [String]?
    }

    public func analyzeCompanionSlides(
        audioFileURL: URL,
        transcript: TranscriptResult,
        metadata: MinutesMetadata,
        plan: ResolvedAIPipelineConfig
    ) async -> VisualPresentationBrief? {
        let fm = FileManager.default
        let dir = audioFileURL.deletingLastPathComponent()
        let stem = audioFileURL.deletingPathExtension().lastPathComponent
        let slidesDir = dir.appendingPathComponent("\(stem)_slides", isDirectory: true)
        let manifestURL = slidesDir.appendingPathComponent("manifest.json", isDirectory: false)
        let candidateVideoMP4 = dir.appendingPathComponent("\(stem)_screen.mp4", isDirectory: false)
        let screenVideoPath = fm.fileExists(atPath: candidateVideoMP4.path) ? candidateVideoMP4.path : nil

        let hasSlidesDir = fm.fileExists(atPath: slidesDir.path)
        guard hasSlidesDir || screenVideoPath != nil else {
            return nil
        }

        var targetLabel = "會議視窗"
        var discoveredFrames: [(index: Int, fileName: String, url: URL, tsLabel: String)] = []

        if fm.fileExists(atPath: manifestURL.path),
           let data = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONDecoder().decode(DiskManifest.self, from: data) {
            if let lbl = manifest.targetLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !lbl.isEmpty {
                targetLabel = lbl
            }
            for (idx, frame) in (manifest.frames ?? []).enumerated() {
                let cleanName = URL(fileURLWithPath: frame.fileName).lastPathComponent
                let fullURL = slidesDir.appendingPathComponent(cleanName, isDirectory: false)
                if fm.fileExists(atPath: fullURL.path) {
                    discoveredFrames.append((
                        index: frame.index ?? (idx + 1),
                        fileName: cleanName,
                        url: fullURL,
                        tsLabel: (frame.timestampLabel?.isEmpty == false) ? frame.timestampLabel! : "00:00:00"
                    ))
                }
            }
        }

        if discoveredFrames.isEmpty && hasSlidesDir,
           let entries = try? fm.contentsOfDirectory(at: slidesDir, includingPropertiesForKeys: nil) {
            let images = entries
                .filter { ["jpg", "jpeg", "png", "webp"].contains($0.pathExtension.lowercased()) && !$0.lastPathComponent.hasPrefix(".") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for (idx, imgURL) in images.enumerated() {
                discoveredFrames.append((
                    index: idx + 1,
                    fileName: imgURL.lastPathComponent,
                    url: imgURL,
                    tsLabel: "00:00:00"
                ))
            }
        }

        let totalCaptured = discoveredFrames.count
        if totalCaptured == 0 {
            return VisualPresentationBrief(
                capturedSlidesCount: 0,
                analyzedSlidesCount: 0,
                captureTarget: targetLabel,
                screenVideoPath: screenVideoPath,
                providerUsed: "none",
                modelUsed: "none",
                overview: "本次會議已保存錄屏影片，但未偵測到明顯畫面變動或有效簡報截圖。您可直接播放錄屏檔案檢視細節。"
            )
        }

        let sampled = sampleFrames(discoveredFrames, limit: Self.maxFramesPerRequest)
        var loaded: [LoadedFrame] = []
        var totalBytes = 0
        for item in sampled {
            guard let data = try? Data(contentsOf: item.url), !data.isEmpty else { continue }
            if !loaded.isEmpty && totalBytes + data.count > Self.maxTotalImageBytes {
                break
            }
            let ext = item.url.pathExtension.lowercased()
            let mime = ext == "png" ? "image/png" : (ext == "webp" ? "image/webp" : "image/jpeg")
            loaded.append(LoadedFrame(
                index: item.index,
                fileName: item.fileName,
                timestampLabel: item.tsLabel,
                mimeType: mime,
                base64: data.base64EncodedString()
            ))
            totalBytes += data.count
        }
        guard !loaded.isEmpty else { return nil }

        let endpoint = plan.summarization
        do {
            let rawJSON: String
            switch endpoint.provider {
            case .gemini:
                rawJSON = try await invokeGeminiVision(
                    frames: loaded,
                    totalCaptured: totalCaptured,
                    targetLabel: targetLabel,
                    transcriptText: transcript.text,
                    metadata: metadata,
                    endpoint: endpoint
                )
            case .openAICompatible:
                guard [AIService.openAI.base, AIService.groq.base, AIService.mistral.base].contains(endpoint.baseURL?.absoluteString ?? "") else {
                    return fallbackBrief(frames: loaded, totalCaptured: totalCaptured, targetLabel: targetLabel,
                        screenVideoPath: screenVideoPath, model: endpoint.model, warning: uiText("此服務只用於文字紀要，未上傳畫面。"))
                }
                rawJSON = try await invokeOpenAICompatibleVision(
                    frames: loaded,
                    totalCaptured: totalCaptured,
                    targetLabel: targetLabel,
                    transcriptText: transcript.text,
                    metadata: metadata,
                    endpoint: endpoint
                )
            case .appleSpeech:
                return fallbackBrief(
                    frames: loaded,
                    totalCaptured: totalCaptured,
                    targetLabel: targetLabel,
                    screenVideoPath: screenVideoPath,
                    model: endpoint.model,
                    warning: uiText("本機語音引擎不支援多模態畫面分析，請設定 Gemini 或 OpenAI 相容模型金鑰。")
                )
            }

            let decoded = try decodeRawExtraction(from: rawJSON)
            let overview = TraditionalChineseNormalizer.normalize(decoded.overview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let highlights = (decoded.slideHighlights ?? []).compactMap { h -> VisualSlideHighlight? in
                let title = TraditionalChineseNormalizer.normalize(h.slideTitle ?? "展示畫面").trimmingCharacters(in: .whitespacesAndNewlines)
                let content = TraditionalChineseNormalizer.normalize(h.visualContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty || !content.isEmpty else { return nil }
                return VisualSlideHighlight(
                    timestamp: (h.timestamp?.isEmpty == false) ? h.timestamp! : "00:00:00",
                    frameFile: h.frameFile ?? "",
                    slideTitle: title.isEmpty ? "展示畫面" : title,
                    visualContent: content,
                    keyFiguresOrText: (h.keyFiguresOrText ?? [])
                        .map { TraditionalChineseNormalizer.normalize($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty },
                    speakerContext: h.speakerContext.flatMap {
                        let t = TraditionalChineseNormalizer.normalize($0).trimmingCharacters(in: .whitespacesAndNewlines)
                        return t.isEmpty ? nil : t
                    }
                )
            }

            return VisualPresentationBrief(
                capturedSlidesCount: totalCaptured,
                analyzedSlidesCount: loaded.count,
                captureTarget: targetLabel,
                screenVideoPath: screenVideoPath,
                providerUsed: endpoint.provider.rawValue,
                modelUsed: endpoint.model,
                overview: overview.isEmpty ? "已完成會議展示畫面分析，請參考下方各頁重點。" : overview,
                slideHighlights: highlights,
                screenOnlyDetails: (decoded.screenOnlyDetails ?? [])
                    .map { TraditionalChineseNormalizer.normalize($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty },
                visualActionImplications: (decoded.visualActionImplications ?? [])
                    .map { TraditionalChineseNormalizer.normalize($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            ).normalizedForWrittenTraditionalChinese()
        } catch {
            return fallbackBrief(
                frames: loaded,
                totalCaptured: totalCaptured,
                targetLabel: targetLabel,
                screenVideoPath: screenVideoPath,
                model: endpoint.model,
                warning: SecretRedactor.redact(error.localizedDescription, knownSecrets: endpoint.apiKey.map { [$0] } ?? [])
            )
        }
    }

    private func sampleFrames<T>(_ items: [T], limit: Int) -> [T] {
        guard items.count > limit, limit >= 2 else { return items }
        var out: [T] = []
        let step = Double(items.count - 1) / Double(limit - 1)
        var used = Set<Int>()
        for i in 0..<limit {
            let idx = min(items.count - 1, Int((Double(i) * step).rounded()))
            if used.insert(idx).inserted {
                out.append(items[idx])
            }
        }
        return out
    }

    private func buildSystemPrompt() -> String {
        """
        You are an executive meeting visual presentation analyst.
        Analyze the chronological screen captures from an online meeting alongside the time-aligned audio transcript.
        1. Extract accurate slide titles, visible numbers, dates, pricing, KPIs, tables, and structure strictly from the screenshots.
        2. Highlight "screenOnlyDetails": concrete details visible on screen that the speaker did NOT state clearly aloud.
        3. List "visualActionImplications": concrete verification points or follow-ups triggered by the shared screen.
        4. NEVER fabricate details not visible in the screenshots.
        5. Write ALL narrative fields strictly in standard written Traditional Chinese (標準書面繁體中文 / zh-TW), preserving English proper nouns and numbers.
        Return ONLY a single valid JSON object with keys:
        {"overview": "string", "slideHighlights": [{"timestamp": "HH:mm:ss", "frameFile": "string", "slideTitle": "string", "visualContent": "string", "keyFiguresOrText": ["string"], "speakerContext": "string|null"}], "screenOnlyDetails": ["string"], "visualActionImplications": ["string"]}.
        """
    }

    private func buildContextIntro(
        totalCaptured: Int,
        analyzedCount: Int,
        targetLabel: String,
        transcriptText: String,
        metadata: MinutesMetadata
    ) -> String {
        let trimmed = transcriptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let snippet = trimmed.count > Self.maxTranscriptContextChars
            ? String(trimmed.prefix(Self.maxTranscriptContextChars)) + "\n... [truncated]"
            : trimmed
        return """
        === MEETING CONTEXT ===
        Title: \(metadata.title)
        Date: \(metadata.date)
        Capture Target: \(targetLabel)
        Captured Keyframes: \(totalCaptured) (Analyzing \(analyzedCount))

        === TIME-ALIGNED TRANSCRIPT ===
        \(snippet.isEmpty ? "（無逐字稿，請僅依畫面內容客觀分析）" : snippet)
        """
    }

    private func invokeGeminiVision(
        frames: [LoadedFrame],
        totalCaptured: Int,
        targetLabel: String,
        transcriptText: String,
        metadata: MinutesMetadata,
        endpoint: ResolvedAIEndpoint
    ) async throws -> String {
        guard let apiKey = endpoint.apiKey, !apiKey.isEmpty else {
            throw AppStoreError.missingCredentials(uiText("缺少 Gemini API 金鑰。"))
        }
        guard let rawBaseURL = endpoint.baseURL else {
            throw AppStoreError.invalidInput(uiText("缺少 Gemini API 伺服器網址。"))
        }
        let baseURL = try URLSecurityValidator.validateHTTPSOrLoopback(rawBaseURL.absoluteString)
        let trimmedBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encodedModel = endpoint.model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? endpoint.model
        let urlString = baseURL.host?.lowercased() == "aiplatform.googleapis.com"
            ? "\(trimmedBase)/v1/publishers/google/models/\(encodedModel):generateContent"
            : "\(trimmedBase)/v1beta/models/\(encodedModel):generateContent"
        guard let url = URL(string: urlString) else {
            throw AppStoreError.invalidInput(uiText("無效的 Gemini 視覺分析 API 網址。"))
        }

        var parts: [[String: Any]] = [
            ["text": buildContextIntro(
                totalCaptured: totalCaptured,
                analyzedCount: frames.count,
                targetLabel: targetLabel,
                transcriptText: transcriptText,
                metadata: metadata
            )]
        ]
        for frame in frames {
            parts.append(["text": "[Slide #\(frame.index) | Timestamp: \(frame.timestampLabel) | File: \(frame.fileName)]"])
            parts.append(["inline_data": ["mime_type": frame.mimeType, "data": frame.base64]])
        }

        let payload: [String: Any] = [
            "systemInstruction": ["parts": [["text": buildSystemPrompt()]]],
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": [
                "responseMimeType": "application/json",
                "maxOutputTokens": 8192
            ]
        ]

        let bodyData = try JSONSerialization.data(withJSONObject: payload)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = bodyData
        let (resData, resHTTP) = try await transport.send(req)
        guard (200..<300).contains(resHTTP.statusCode) else {
            let msg = "畫面分析失敗（HTTP \(resHTTP.statusCode)）。"
            throw AppStoreError.providerBadResponse(provider: "Gemini Vision", message: msg)
        }
        guard let obj = try JSONSerialization.jsonObject(with: resData) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let first = candidates.first,
              let content = first["content"] as? [String: Any],
              let outParts = content["parts"] as? [[String: Any]] else {
            throw AppStoreError.providerBadResponse(provider: "Gemini Vision", message: uiText("無法解析視覺分析回應格式。"))
        }
        let text = outParts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppStoreError.providerBadResponse(provider: "Gemini Vision", message: uiText("視覺分析回傳空白內容。"))
        }
        return text
    }

    private func invokeOpenAICompatibleVision(
        frames: [LoadedFrame],
        totalCaptured: Int,
        targetLabel: String,
        transcriptText: String,
        metadata: MinutesMetadata,
        endpoint: ResolvedAIEndpoint
    ) async throws -> String {
        guard let apiKey = endpoint.apiKey, !apiKey.isEmpty else {
            throw AppStoreError.missingCredentials(uiText("缺少視覺分析 API 金鑰。"))
        }
        guard let rawBaseURL = endpoint.baseURL else {
            throw AppStoreError.invalidInput(uiText("缺少 Gemini API 伺服器網址。"))
        }
        let baseURL = try URLSecurityValidator.validateHTTPSOrLoopback(rawBaseURL.absoluteString)
        let trimmedBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(trimmedBase)/chat/completions") else {
            throw AppStoreError.invalidInput(uiText("無效的 OpenAI 相容視覺分析 API 網址。"))
        }

        var userContent: [[String: Any]] = [
            ["type": "text", "text": buildContextIntro(
                totalCaptured: totalCaptured,
                analyzedCount: frames.count,
                targetLabel: targetLabel,
                transcriptText: transcriptText,
                metadata: metadata
            )]
        ]
        for frame in frames {
            userContent.append(["type": "text", "text": "[Slide #\(frame.index) | Timestamp: \(frame.timestampLabel) | File: \(frame.fileName)]"])
            userContent.append([
                "type": "image_url",
                "image_url": ["url": "data:\(frame.mimeType);base64,\(frame.base64)"]
            ])
        }

        let payload: [String: Any] = [
            "model": endpoint.model,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "system", "content": buildSystemPrompt()],
                ["role": "user", "content": userContent]
            ]
        ]

        let bodyData = try JSONSerialization.data(withJSONObject: payload)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = bodyData
        let (resData, resHTTP) = try await transport.send(req)
        guard (200..<300).contains(resHTTP.statusCode) else {
            let msg = "畫面分析失敗（HTTP \(resHTTP.statusCode)）。"
            throw AppStoreError.providerBadResponse(provider: endpoint.provider.rawValue, message: msg)
        }
        guard let obj = try JSONSerialization.jsonObject(with: resData) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppStoreError.providerBadResponse(provider: endpoint.provider.rawValue, message: uiText("無法解析視覺分析回應內容。"))
        }
        return content
    }

    private func decodeRawExtraction(from rawText: String) throws -> RawVisualExtraction {
        var cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            if let firstNewline = cleaned.firstIndex(of: "\n") {
                cleaned = String(cleaned[cleaned.index(after: firstNewline)...])
            }
            if let closing = cleaned.range(of: "```", options: .backwards) {
                cleaned = String(cleaned[..<closing.lowerBound])
            }
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") {
            cleaned = String(cleaned[start...end])
        }
        guard let data = cleaned.data(using: .utf8) else {
            throw AppStoreError.providerBadResponse(provider: "VisualAnalyzer", message: uiText("無效的 UTF-8 回應。"))
        }
        return try JSONDecoder().decode(RawVisualExtraction.self, from: data)
    }

    private func fallbackBrief(
        frames: [LoadedFrame],
        totalCaptured: Int,
        targetLabel: String,
        screenVideoPath: String?,
        model: String,
        warning: String
    ) -> VisualPresentationBrief {
        VisualPresentationBrief(
            capturedSlidesCount: totalCaptured,
            analyzedSlidesCount: 0,
            captureTarget: targetLabel,
            screenVideoPath: screenVideoPath,
            providerUsed: "fallback",
            modelUsed: model,
            overview: "本次會議已保存錄屏與 \(totalCaptured) 張換頁截圖，但自動多模態畫面分析暫時未完成（\(warning)）。原始錄屏檔案與所有截圖均已安全保留。",
            slideHighlights: frames.map { f in
                VisualSlideHighlight(
                    timestamp: f.timestampLabel,
                    frameFile: f.fileName,
                    slideTitle: "畫面截圖 #\(f.index)",
                    visualContent: "時間點 \(f.timestampLabel) 擷取之畫面（\(f.fileName)）。"
                )
            },
            warning: warning
        )
    }
}

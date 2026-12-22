import MeetingRecorderCore
import Foundation

// MARK: - Transcript Chunker

public struct TranscriptChunk: Equatable, Sendable {
    public let chunkIndex: Int
    public let totalChunks: Int
    public let turns: [TranscriptTurn]
    public let text: String
    public let charCount: Int
    public let overlapTurnCount: Int

    public init(
        chunkIndex: Int,
        totalChunks: Int,
        turns: [TranscriptTurn],
        text: String,
        charCount: Int,
        overlapTurnCount: Int
    ) {
        self.chunkIndex = chunkIndex
        self.totalChunks = totalChunks
        self.turns = turns
        self.text = text
        self.charCount = charCount
        self.overlapTurnCount = overlapTurnCount
    }
}

public enum TranscriptChunker {
    public static let defaultChunkCharLimit = 12_000
    public static let defaultOverlapTurns = 2

    public static func formatTurnPrefix(_ turn: TranscriptTurn) -> String {
        var parts: [String] = []
        if !turn.start.isEmpty {
            parts.append("[\(turn.start)]")
        }
        if let speaker = turn.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
            parts.append("\(speaker):")
        }
        return parts.isEmpty ? "" : "\(parts.joined(separator: " ")) "
    }

    public static func formatTurn(_ turn: TranscriptTurn) -> String {
        "\(formatTurnPrefix(turn))\(turn.text)"
    }

    public static func formatTurns(_ turns: [TranscriptTurn]) -> String {
        turns.map { formatTurn($0) }.joined(separator: "\n")
    }

    public static func chunkTranscript(
        turns: [TranscriptTurn],
        chunkCharLimit: Int = defaultChunkCharLimit,
        chunkOverlapTurns: Int = defaultOverlapTurns
    ) throws -> [TranscriptChunk] {
        guard chunkCharLimit >= 1 else {
            throw AppStoreError.invalidInput(uiText("分段字數上限必須大於 0。"))
        }
        guard chunkOverlapTurns >= 0 else {
            throw AppStoreError.invalidInput(uiText("重疊輪次不可小於 0。"))
        }
        let nonEmptyTurns = turns.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmptyTurns.isEmpty else {
            throw AppStoreError.invalidInput(uiText("逐字稿內容為空，無法生成會議紀要。"))
        }

        let expandedTurns = nonEmptyTurns.flatMap { splitOversizedTurn($0, chunkCharLimit: chunkCharLimit) }
        let formattedAll = formatTurns(expandedTurns)
        if formattedAll.count <= chunkCharLimit {
            return [
                TranscriptChunk(
                    chunkIndex: 0,
                    totalChunks: 1,
                    turns: expandedTurns,
                    text: formattedAll,
                    charCount: formattedAll.count,
                    overlapTurnCount: 0
                )
            ]
        }

        var rawChunks: [(turns: [TranscriptTurn], text: String, overlap: Int)] = []
        var cursor = 0

        while cursor < expandedTurns.count {
            var overlapCount = rawChunks.isEmpty ? 0 : min(chunkOverlapTurns, cursor)
            var selectedTurns: [TranscriptTurn] = []

            while overlapCount > 0 {
                let candidateOverlap = Array(expandedTurns[(cursor - overlapCount)..<cursor])
                let withNext = candidateOverlap + [expandedTurns[cursor]]
                if formatTurns(withNext).count <= chunkCharLimit {
                    selectedTurns = candidateOverlap
                    break
                }
                overlapCount -= 1
            }

            let actualOverlap = selectedTurns.count
            selectedTurns.append(expandedTurns[cursor])
            var currentLength = formatTurns(selectedTurns).count
            cursor += 1

            while cursor < expandedTurns.count {
                let nextTurn = expandedTurns[cursor]
                let candidateLength = currentLength + 1 + formatTurn(nextTurn).count
                if candidateLength > chunkCharLimit {
                    break
                }
                selectedTurns.append(nextTurn)
                currentLength = candidateLength
                cursor += 1
            }

            let chunkText = formatTurns(selectedTurns)
            rawChunks.append((turns: selectedTurns, text: chunkText, overlap: actualOverlap))
        }

        let total = rawChunks.count
        return rawChunks.enumerated().map { idx, item in
            TranscriptChunk(
                chunkIndex: idx,
                totalChunks: total,
                turns: item.turns,
                text: item.text,
                charCount: item.text.count,
                overlapTurnCount: item.overlap
            )
        }
    }

    private static func splitOversizedTurn(_ turn: TranscriptTurn, chunkCharLimit: Int) -> [TranscriptTurn] {
        let formatted = formatTurn(turn)
        if formatted.count <= chunkCharLimit {
            return [turn]
        }

        let prefix = formatTurnPrefix(turn)
        let maxTextLength = chunkCharLimit - prefix.count
        if maxTextLength < 1 {
            return hardSlice(formatted, limit: chunkCharLimit).map { piece in
                TranscriptTurn(start: "", end: nil, speaker: nil, text: piece)
            }
        }

        let sentences = splitIntoSentenceSegments(turn.text)
        var subTurns: [TranscriptTurn] = []
        var buffer = ""

        func flushBuffer() {
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                subTurns.append(TranscriptTurn(start: turn.start, end: turn.end, speaker: turn.speaker, text: trimmed))
            }
            buffer = ""
        }

        for segment in sentences {
            if segment.count <= maxTextLength {
                let candidate = buffer.isEmpty ? segment : "\(buffer)\(segment)"
                if candidate.trimmingCharacters(in: .whitespacesAndNewlines).count <= maxTextLength {
                    buffer = candidate
                } else {
                    flushBuffer()
                    buffer = segment
                }
                continue
            }

            flushBuffer()
            let cleaned = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            for slice in hardSlice(cleaned, limit: maxTextLength) {
                let trimmedSlice = slice.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedSlice.isEmpty {
                    subTurns.append(TranscriptTurn(start: turn.start, end: turn.end, speaker: turn.speaker, text: trimmedSlice))
                }
            }
        }
        flushBuffer()

        var verified: [TranscriptTurn] = []
        for sub in subTurns {
            if formatTurn(sub).count <= chunkCharLimit {
                verified.append(sub)
            } else {
                let safeLimit = max(1, chunkCharLimit - formatTurnPrefix(sub).count)
                for slice in hardSlice(sub.text, limit: safeLimit) {
                    verified.append(TranscriptTurn(start: sub.start, end: sub.end, speaker: sub.speaker, text: slice))
                }
            }
        }

        return verified.isEmpty ? [turn] : verified
    }

    private static func splitIntoSentenceSegments(_ text: String) -> [String] {
        let delimiters: Set<Character> = ["\n", ".", "!", "?", "。", "！", "？", ";", "；", "，", ","]
        var segments: [String] = []
        var current = ""
        for ch in text {
            current.append(ch)
            if delimiters.contains(ch) {
                segments.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            segments.append(current)
        }
        return segments
    }

    private static func hardSlice(_ text: String, limit: Int) -> [String] {
        guard limit >= 1, !text.isEmpty else { return [] }
        var slices: [String] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            let next = text.index(idx, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
            slices.append(String(text[idx..<next]))
            idx = next
        }
        return slices
    }
}

// MARK: - Protocol & Prompts

public protocol MinutesGenerating: Sendable {
    func generateMinutes(
        transcript: TranscriptResult,
        metadata: MinutesMetadata,
        plan: ResolvedAIPipelineConfig
    ) async throws -> MeetingMinutesDocument

    func generateEnglishMinutes(
        from chineseMinutes: MeetingMinutesDocument,
        plan: ResolvedAIPipelineConfig
    ) async throws -> MeetingMinutesDocument?
}

public extension MinutesGenerating {
    func generateEnglishMinutes(
        from chineseMinutes: MeetingMinutesDocument,
        plan: ResolvedAIPipelineConfig
    ) async throws -> MeetingMinutesDocument? {
        nil
    }
}

enum MinutesPromptBuilder {
    static let writtenChineseRule = """
    IMPORTANT LANGUAGE STYLE RULE: Write ALL narrative fields (executiveSummary, topics, decisions, actionItems, openQuestions, risks, nextSteps, memoryAnchors, summaryNotes) strictly in standard written Traditional Chinese (標準書面繁體中文 / zh-TW). NEVER use Cantonese colloquialisms or spoken dialect particles, and NEVER use Simplified Chinese characters. Preserve English technical terms, product names, and proper nouns accurately, and set "detectedLanguage" to "zh-TW".
    """

    static let antiHallucinationRules = """
    STRICT GROUNDING & ANTI-HALLUCINATION RULES:
    1. Only extract facts, topics, decisions, action items, owners, due dates, open questions, and risks that are explicitly stated or directly supported by the provided transcript.
    2. NEVER invent, guess, or assume an owner or due date. For actionItems, if no owner is stated, set "owner" to "Unassigned". For decisions and openQuestions, if no owner is stated, set "owner" to null. If no due date is mentioned, set "dueDate" to null.
    3. Use exact allowed enum values only:
       - actionItems[].priority: "high" | "medium" | "low"
       - actionItems[].status: "open" | "in_progress" | "done"
       - risks[].severity: "high" | "medium" | "low"
    4. Do NOT fabricate items; return [] for empty arrays.
    5. Return ONLY a single valid JSON object with no markdown code fences or extra commentary.
    """

    static func makeExtractionJSONSchema() -> [String: Any] {
        let topicSchema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["title", "summary", "keyPoints", "speakers"],
            "properties": [
                "title": ["type": "string"],
                "summary": ["type": "string"],
                "keyPoints": ["type": "array", "items": ["type": "string"]],
                "speakers": ["type": "array", "items": ["type": "string"]]
            ]
        ]
        let decisionSchema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["decision", "owner", "rationale"],
            "properties": [
                "decision": ["type": "string"],
                "owner": ["type": ["string", "null"]],
                "rationale": ["type": ["string", "null"]]
            ]
        ]
        let actionSchema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["task", "owner", "dueDate", "priority", "status", "context"],
            "properties": [
                "task": ["type": "string"],
                "owner": ["type": "string"],
                "dueDate": ["type": ["string", "null"]],
                "priority": ["type": "string", "enum": ["high", "medium", "low"]],
                "status": ["type": "string", "enum": ["open", "in_progress", "done"]],
                "context": ["type": ["string", "null"]]
            ]
        ]
        let questionSchema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["question", "owner", "impact"],
            "properties": [
                "question": ["type": "string"],
                "owner": ["type": ["string", "null"]],
                "impact": ["type": ["string", "null"]]
            ]
        ]
        let riskSchema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["risk", "severity", "mitigation"],
            "properties": [
                "risk": ["type": "string"],
                "severity": ["type": "string", "enum": ["high", "medium", "low"]],
                "mitigation": ["type": ["string", "null"]]
            ]
        ]
        let properties: [String: Any] = [
            "detectedLanguage": ["type": "string"],
            "executiveSummary": ["type": "string"],
            "topics": ["type": "array", "items": topicSchema],
            "decisions": ["type": "array", "items": decisionSchema],
            "actionItems": ["type": "array", "items": actionSchema],
            "openQuestions": ["type": "array", "items": questionSchema],
            "risks": ["type": "array", "items": riskSchema],
            "nextSteps": ["type": "array", "items": ["type": "string"]],
            "memoryAnchors": ["type": "array", "items": ["type": "string"]]
        ]
        return [
            "type": "object",
            "additionalProperties": false,
            "required": [
                "detectedLanguage", "executiveSummary", "topics", "decisions",
                "actionItems", "openQuestions", "risks", "nextSteps", "memoryAnchors"
            ],
            "properties": properties
        ]
    }

    static func makeChunkJSONSchema() -> [String: Any] {
        let baseProps = makeExtractionJSONSchema()["properties"] as? [String: Any] ?? [:]
        var chunkProps: [String: Any] = [
            "chunkIndex": ["type": "integer"],
            "summaryNotes": ["type": "string"],
            "memoryAnchors": ["type": "array", "items": ["type": "string"]]
        ]
        for key in ["topics", "decisions", "actionItems", "openQuestions", "risks"] {
            if let value = baseProps[key] {
                chunkProps[key] = value
            }
        }
        return [
            "type": "object",
            "additionalProperties": false,
            "required": [
                "chunkIndex", "summaryNotes", "topics", "decisions",
                "actionItems", "openQuestions", "risks", "memoryAnchors"
            ],
            "properties": chunkProps
        ]
    }

    static func languageInstruction(preferredLanguage: String, forceWrittenTraditionalChinese: Bool) -> String {
        if forceWrittenTraditionalChinese || preferredLanguage.lowercased().hasPrefix("zh-tw") || preferredLanguage.lowercased().hasPrefix("zh-hant") {
            return writtenChineseRule
        }
        if preferredLanguage.lowercased().hasPrefix("en") {
            return "Write all narrative fields in clear, concise English and set \"detectedLanguage\" to \"en\"."
        }
        return writtenChineseRule
    }

    static func metadataContext(metadata: MinutesMetadata) -> String {
        let attendees = metadata.attendees.isEmpty ? "Not explicitly listed" : metadata.attendees.joined(separator: ", ")
        return """
        Title: \(metadata.title)
        Date: \(metadata.date)
        Time: \(metadata.time ?? "Not specified")
        Duration: \(metadata.duration ?? "Not specified")
        Attendees: \(attendees)
        """
    }
}

// MARK: - Raw LLM Extraction Decoding

private struct RawLLMExtraction: Decodable {
    struct RawTopic: Decodable {
        var title: String?
        var summary: String?
        var keyPoints: [String]?
        var speakers: [String]?
    }
    struct RawDecision: Decodable {
        var decision: String?
        var owner: String?
        var rationale: String?
    }
    struct RawActionItem: Decodable {
        var task: String?
        var owner: String?
        var dueDate: String?
        var priority: String?
        var status: String?
        var context: String?
    }
    struct RawOpenQuestion: Decodable {
        var question: String?
        var owner: String?
        var impact: String?
    }
    struct RawRisk: Decodable {
        var risk: String?
        var severity: String?
        var mitigation: String?
    }

    var detectedLanguage: String?
    var executiveSummary: String?
    var topics: [RawTopic]?
    var decisions: [RawDecision]?
    var actionItems: [RawActionItem]?
    var openQuestions: [RawOpenQuestion]?
    var risks: [RawRisk]?
    var nextSteps: [String]?
    var memoryAnchors: [String]?
}

// MARK: - Gemini Minutes Generator

public final class GeminiMinutesGenerator: @unchecked Sendable {
    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    public func generateJSON(
        systemPrompt: String,
        userPrompt: String,
        schema: [String: Any],
        endpoint: ResolvedAIEndpoint,
        includeJsonSchema: Bool = true
    ) async throws -> String {
        guard let apiKey = endpoint.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            throw AppStoreError.missingCredentials(uiText("尚未設定 Google Gemini API 金鑰。"))
        }
        guard let baseURL = endpoint.baseURL else {
            throw AppStoreError.invalidInput(uiText("缺少 Google Gemini 伺服器網址。"))
        }
        let model = endpoint.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AIConfiguration.defaultGeminiModel
            : endpoint.model
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        guard let url = URL(string: "\(baseURL.absoluteString)/v1beta/models/\(encodedModel):generateContent") else {
            throw AppStoreError.invalidInput(uiText("無效的 Gemini 伺服器網址。"))
        }

        var generationConfig: [String: Any] = [
            "responseMimeType": "application/json",
            "maxOutputTokens": 16384
        ]
        var effectiveSystemPrompt = systemPrompt
        if includeJsonSchema {
            generationConfig["responseJsonSchema"] = schema
        } else if let schemaData = try? JSONSerialization.data(withJSONObject: schema),
                  let schemaText = String(data: schemaData, encoding: .utf8) {
            effectiveSystemPrompt += "\n\nReturn strictly valid JSON matching this JSON Schema:\n\(schemaText)"
        }

        let payload: [String: Any] = [
            "systemInstruction": ["parts": [["text": effectiveSystemPrompt]]],
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": userPrompt]]
                ]
            ],
            "generationConfig": generationConfig
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await transport.send(request)
        if response.statusCode == 400 && includeJsonSchema {
            return try await generateJSON(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                schema: schema,
                endpoint: endpoint,
                includeJsonSchema: false
            )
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
                message: uiText("Gemini 未回傳會議紀要內容。")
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
                message: uiText("Gemini 回傳的會議紀要為空。")
            )
        }
        return HTTPUtilities.extractJSONObjectString(from: rawText)
    }
}

// MARK: - OpenAI-Compatible Minutes Generator

public final class OpenAICompatibleMinutesGenerator: @unchecked Sendable {
    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    public func generateJSON(
        systemPrompt: String,
        userPrompt: String,
        schemaName: String,
        schema: [String: Any],
        endpoint: ResolvedAIEndpoint,
        useStrictJSONSchema: Bool = true
    ) async throws -> String {
        guard let apiKey = endpoint.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            throw AppStoreError.missingCredentials(uiText("尚未設定會議紀要生成 API 金鑰。"))
        }
        guard let baseURL = endpoint.baseURL else {
            throw AppStoreError.invalidInput(uiText("缺少 OpenAI 相容伺服器網址。"))
        }
        let model = endpoint.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? OpenAICompatiblePreset.openAI.defaultSummarizationModel
            : endpoint.model
        if baseURL.absoluteString == AIService.claude.base {
            let schemaText = String(decoding: try JSONSerialization.data(withJSONObject: schema), as: UTF8.self)
            var request = URLRequest(url: baseURL.appending(path: "messages"))
            request.httpMethod = "POST"
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": model, "max_tokens": 4096,
                "system": systemPrompt + "\nReturn only JSON matching this schema:\n" + schemaText,
                "messages": [["role": "user", "content": userPrompt]]
            ])
            let (data, response) = try await transport.send(request)
            try throwIfErrorResponse(response, data: data, provider: "Claude", knownSecret: apiKey)
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["stop_reason"] as? String != "max_tokens",
                  let blocks = json["content"] as? [[String: Any]],
                  let answer = blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String else {
                throw AppStoreError.providerBadResponse(provider: "Claude", message: uiText("未收到完整紀要，請縮短內容再試。"))
            }
            return HTTPUtilities.extractJSONObjectString(from: answer)
        }
        guard let url = URL(string: "\(baseURL.absoluteString)/chat/completions") else {
            throw AppStoreError.invalidInput(uiText("無效的對話補全端點網址。"))
        }

        let strict = useStrictJSONSchema && [AIService.openAI.base, AIService.groq.base].contains(baseURL.absoluteString)
        let responseFormat: [String: Any]
        var effectiveSystemPrompt = systemPrompt
        if strict {
            responseFormat = [
                "type": "json_schema",
                "json_schema": [
                    "name": schemaName,
                    "strict": true,
                    "schema": schema
                ]
            ]
        } else {
            responseFormat = ["type": "json_object"]
            if let schemaData = try? JSONSerialization.data(withJSONObject: schema),
               let schemaText = String(data: schemaData, encoding: .utf8) {
                effectiveSystemPrompt += "\n\nReturn strictly valid JSON matching this JSON Schema:\n\(schemaText)"
            }
        }

        var payload: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": effectiveSystemPrompt],
                ["role": "user", "content": userPrompt]
            ],
            "response_format": responseFormat
        ]

        if !strict && ![AIService.openAI.base, AIService.groq.base, AIService.deepSeek.base, AIService.mistral.base].contains(baseURL.absoluteString) {
            payload.removeValue(forKey: "response_format")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await transport.send(request)
        if (response.statusCode == 400 || response.statusCode == 422) && strict {
            return try await generateJSON(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                schemaName: schemaName,
                schema: schema,
                endpoint: endpoint,
                useStrictJSONSchema: false
            )
        }
        try throwIfErrorResponse(response, data: data, provider: baseURL.host ?? uiText("OpenAI 相容服務"), knownSecret: apiKey)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String
        else {
            throw AppStoreError.providerBadResponse(
                provider: baseURL.host ?? uiText("OpenAI 相容服務"),
                message: uiText("無法解析對話模型回傳的會議紀要結構。")
            )
        }

        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AppStoreError.providerBadResponse(
                provider: baseURL.host ?? uiText("OpenAI 相容服務"),
                message: uiText("模型回傳的會議紀要為空。")
            )
        }
        return HTTPUtilities.extractJSONObjectString(from: trimmed)
    }
}

// MARK: - Composite Minutes Generator (Single-Pass & Map-Reduce)

public final class CompositeMinutesGenerator: MinutesGenerating, @unchecked Sendable {
    private let geminiGenerator: GeminiMinutesGenerator
    private let openAIGenerator: OpenAICompatibleMinutesGenerator
    private let chunkCharLimit: Int
    private let chunkOverlapTurns: Int

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        chunkCharLimit: Int = TranscriptChunker.defaultChunkCharLimit,
        chunkOverlapTurns: Int = TranscriptChunker.defaultOverlapTurns
    ) {
        self.geminiGenerator = GeminiMinutesGenerator(transport: transport)
        self.openAIGenerator = OpenAICompatibleMinutesGenerator(transport: transport)
        self.chunkCharLimit = chunkCharLimit
        self.chunkOverlapTurns = chunkOverlapTurns
    }

    public func generateMinutes(
        transcript: TranscriptResult,
        metadata: MinutesMetadata,
        plan: ResolvedAIPipelineConfig
    ) async throws -> MeetingMinutesDocument {
        let sourceTurns: [TranscriptTurn]
        if !transcript.turns.isEmpty {
            sourceTurns = transcript.turns
        } else {
            let fallbackLines = transcript.text
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            sourceTurns = fallbackLines.map { TranscriptTurn(start: "00:00:00", end: nil, speaker: nil, text: $0) }
        }

        let chunks = try TranscriptChunker.chunkTranscript(
            turns: sourceTurns,
            chunkCharLimit: chunkCharLimit,
            chunkOverlapTurns: chunkOverlapTurns
        )

        let langRule = MinutesPromptBuilder.languageInstruction(
            preferredLanguage: plan.preferredLanguage,
            forceWrittenTraditionalChinese: plan.forceWrittenTraditionalChinese
        )
        let metaBlock = MinutesPromptBuilder.metadataContext(metadata: metadata)

        let finalJSONString: String
        if chunks.count == 1 {
            let systemPrompt = [
                "You are a precise, objective meeting minutes analyst.",
                "Analyze the meeting transcript and extract structured meeting minutes.",
                langRule,
                MinutesPromptBuilder.antiHallucinationRules
            ].joined(separator: "\n\n")

            let userPrompt = """
            === MEETING METADATA ===
            \(metaBlock)

            === TRANSCRIPT ===
            \(chunks[0].text)
            """

            finalJSONString = try await invokeProvider(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                schemaName: "LlmMinutesExtractionSchema",
                schema: MinutesPromptBuilder.makeExtractionJSONSchema(),
                endpoint: plan.summarization
            )
        } else {
            var chunkJSONSummaries: [String] = []
            for chunk in chunks {
                let mapSystem = [
                    "You are a precise, objective meeting minutes analyst processing one segment of a multi-part transcript.",
                    "Extract structured notes for chunkIndex=\(chunk.chunkIndex) (segment \(chunk.chunkIndex + 1) of \(chunk.totalChunks)).",
                    langRule,
                    MinutesPromptBuilder.antiHallucinationRules
                ].joined(separator: "\n\n")

                let mapUser = """
                === MEETING METADATA ===
                \(metaBlock)
                Chunk: \(chunk.chunkIndex + 1) of \(chunk.totalChunks) (chunkIndex=\(chunk.chunkIndex))

                === TRANSCRIPT CHUNK ===
                \(chunk.text)
                """

                let chunkResult = try await invokeProvider(
                    systemPrompt: mapSystem,
                    userPrompt: mapUser,
                    schemaName: "ChunkSummarySchema",
                    schema: MinutesPromptBuilder.makeChunkJSONSchema(),
                    endpoint: plan.summarization
                )
                chunkJSONSummaries.append(chunkResult)
            }

            let reduceSystem = [
                "You are a precise, objective meeting minutes analyst.",
                "Synthesize the intermediate chunk summaries below into one cohesive, deduplicated, final meeting minutes JSON object.",
                langRule,
                MinutesPromptBuilder.antiHallucinationRules
            ].joined(separator: "\n\n")

            let reduceUser = """
            === MEETING METADATA ===
            \(metaBlock)

            === INTERMEDIATE CHUNK SUMMARIES ===
            [\(chunkJSONSummaries.joined(separator: ",\n"))]
            """

            finalJSONString = try await invokeProvider(
                systemPrompt: reduceSystem,
                userPrompt: reduceUser,
                schemaName: "LlmMinutesExtractionSchema",
                schema: MinutesPromptBuilder.makeExtractionJSONSchema(),
                endpoint: plan.summarization
            )
        }

        let document = try buildMinutesDocument(
            fromJSONString: finalJSONString,
            metadata: metadata,
            endpoint: plan.summarization
        )
        return plan.forceWrittenTraditionalChinese
            ? document.normalizedForWrittenTraditionalChinese()
            : document
    }

    public func generateEnglishMinutes(
        from chineseMinutes: MeetingMinutesDocument,
        plan: ResolvedAIPipelineConfig
    ) async throws -> MeetingMinutesDocument? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let sourceData = try encoder.encode(chineseMinutes)
        let sourceJSON = String(data: sourceData, encoding: .utf8) ?? "{}"

        let systemPrompt = [
            "You are a precise bilingual executive meeting analyst.",
            "Translate and adapt the validated Traditional Chinese (zh-TW) meeting minutes below into a clear, natural, concise, executive-ready English Meeting Brief.",
            "BILINGUAL ALIGNMENT RULES:",
            "1. Preserve 1:1 structural and factual alignment with the source minutes: keep the exact same number and order of topics, decisions, actionItems, openQuestions, risks, nextSteps, and memoryAnchors.",
            "2. Preserve proper nouns, personal names, organizations, numbers, currencies, dates, and codes accurately.",
            "3. Keep actionItems[].owner faithful to the source owner name (use \"Unassigned\" when unknown) and keep dueDate, priority, status, and severity enum values identical.",
            "4. Write ALL narrative fields in natural business English and set \"detectedLanguage\" to \"en\".",
            MinutesPromptBuilder.antiHallucinationRules
        ].joined(separator: "\n\n")

        let userPrompt = """
        === MEETING METADATA ===
        \(MinutesPromptBuilder.metadataContext(metadata: chineseMinutes.metadata))

        === SOURCE MINUTES (zh-TW) TO TRANSLATE INTO ENGLISH ===
        \(sourceJSON)
        """

        let rawJSON = try await invokeProvider(
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            schemaName: "LlmMinutesExtractionSchema",
            schema: MinutesPromptBuilder.makeExtractionJSONSchema(),
            endpoint: plan.summarization
        )

        var englishMetadata = chineseMinutes.metadata
        englishMetadata.language = "en"
        let doc = try buildMinutesDocument(
            fromJSONString: rawJSON,
            metadata: englishMetadata,
            endpoint: plan.summarization
        )
        return doc.normalizedForWrittenTraditionalChinese()
    }

    public func testConnection(endpoint: ResolvedAIEndpoint) async throws -> String {
        let probeSchema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["ok"],
            "properties": ["ok": ["type": "boolean"]]
        ]
        let raw = try await invokeProvider(
            systemPrompt: "Return ONLY valid JSON matching {\"ok\": true}.",
            userPrompt: "Health check ping. Respond with {\"ok\": true}.",
            schemaName: "ConnectionProbe",
            schema: probeSchema,
            endpoint: endpoint
        )
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["ok"] as? Bool) == true
        else {
            throw AppStoreError.providerBadResponse(
                provider: endpoint.provider.displayName,
                message: uiText("連線測試回應格式不正確。")
            )
        }
        return uiText("連線成功（模型：{0}）", endpoint.model)
    }

    private func invokeProvider(
        systemPrompt: String,
        userPrompt: String,
        schemaName: String,
        schema: [String: Any],
        endpoint: ResolvedAIEndpoint
    ) async throws -> String {
        switch endpoint.provider {
        case .gemini:
            return try await geminiGenerator.generateJSON(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                schema: schema,
                endpoint: endpoint
            )
        case .openAICompatible:
            return try await openAIGenerator.generateJSON(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                schemaName: schemaName,
                schema: schema,
                endpoint: endpoint
            )
        case .appleSpeech:
            throw AppStoreError.invalidInput(uiText("Apple 內建語音僅支援語音轉逐字稿，請為會議紀要整理選擇 Gemini 或 OpenAI 相容服務。"))
        }
    }

    private func buildMinutesDocument(
        fromJSONString jsonString: String,
        metadata: MinutesMetadata,
        endpoint: ResolvedAIEndpoint
    ) throws -> MeetingMinutesDocument {
        guard let data = jsonString.data(using: .utf8) else {
            throw AppStoreError.providerBadResponse(
                provider: endpoint.provider.displayName,
                message: uiText("無法將會議紀要轉為 UTF-8 資料。")
            )
        }
        let decoded: RawLLMExtraction
        do {
            decoded = try JSONDecoder().decode(RawLLMExtraction.self, from: data)
        } catch {
            throw AppStoreError.providerBadResponse(
                provider: endpoint.provider.displayName,
                message: uiText("會議紀要 JSON 結構解析失敗：{0}", error.localizedDescription)
            )
        }

        let execSummary = (decoded.executiveSummary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !execSummary.isEmpty else {
            throw AppStoreError.providerBadResponse(
                provider: endpoint.provider.displayName,
                message: uiText("生成的會議紀要缺少核心摘要（executiveSummary）。")
            )
        }

        var updatedMetadata = metadata
        if let lang = decoded.detectedLanguage?.trimmingCharacters(in: .whitespacesAndNewlines), !lang.isEmpty {
            updatedMetadata.language = lang
        }

        let topics = (decoded.topics ?? []).compactMap { raw -> MinutesTopic? in
            let title = (raw.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (raw.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty || !summary.isEmpty else { return nil }
            return MinutesTopic(
                title: title.isEmpty ? "討論項目" : title,
                summary: summary,
                keyPoints: (raw.keyPoints ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
                speakers: (raw.speakers ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            )
        }

        let decisions = (decoded.decisions ?? []).enumerated().compactMap { idx, raw -> MinutesDecision? in
            let text = (raw.decision ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let id = String(format: "DEC-%03d", idx + 1)
            return MinutesDecision(
                id: id,
                decision: text,
                owner: raw.owner?.trimmingCharacters(in: .whitespacesAndNewlines),
                rationale: raw.rationale?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        let actionItems = (decoded.actionItems ?? []).enumerated().compactMap { idx, raw -> MinutesActionItem? in
            let task = (raw.task ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty else { return nil }
            let id = String(format: "ACT-%03d", idx + 1)
            let owner = (raw.owner ?? "Unassigned").trimmingCharacters(in: .whitespacesAndNewlines)
            let priority = normalizeEnum(raw.priority, allowed: ["high", "medium", "low"], defaultValue: "medium")
            let status = normalizeEnum(raw.status, allowed: ["open", "in_progress", "done"], defaultValue: "open")
            return MinutesActionItem(
                id: id,
                task: task,
                owner: owner.isEmpty ? "Unassigned" : owner,
                dueDate: raw.dueDate?.trimmingCharacters(in: .whitespacesAndNewlines),
                priority: priority,
                status: status,
                context: raw.context?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        let openQuestions = (decoded.openQuestions ?? []).compactMap { raw -> MinutesOpenQuestion? in
            let question = (raw.question ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !question.isEmpty else { return nil }
            return MinutesOpenQuestion(
                question: question,
                owner: raw.owner?.trimmingCharacters(in: .whitespacesAndNewlines),
                impact: raw.impact?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        let risks = (decoded.risks ?? []).compactMap { raw -> MinutesRisk? in
            let risk = (raw.risk ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !risk.isEmpty else { return nil }
            return MinutesRisk(
                risk: risk,
                severity: normalizeEnum(raw.severity, allowed: ["high", "medium", "low"], defaultValue: "medium"),
                mitigation: raw.mitigation?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        let nextSteps = (decoded.nextSteps ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let memoryAnchors = (decoded.memoryAnchors ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return MeetingMinutesDocument(
            schemaVersion: "1.0",
            metadata: updatedMetadata,
            executiveSummary: execSummary,
            topics: topics,
            decisions: decisions,
            actionItems: actionItems,
            openQuestions: openQuestions,
            risks: risks,
            nextSteps: nextSteps,
            memoryAnchors: memoryAnchors
        )
    }

    private func normalizeEnum(_ raw: String?, allowed: Set<String>, defaultValue: String) -> String {
        let lower = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allowed.contains(lower) ? lower : defaultValue
    }
}

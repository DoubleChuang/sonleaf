import MeetingRecorderCore
import Foundation

/// One selected service per credential. Never probe a list of hosts to identify a key.
public enum AIService: String, CaseIterable, Identifiable, Sendable {
    case gemini = "Google Gemini"
    case openAI = "OpenAI"
    case groq = "Groq"
    case mistral = "Mistral"
    case claude = "Anthropic Claude"
    case deepSeek = "DeepSeek"
    case router = "OpenRouter"
    case xAI = "xAI"
    case cohere = "Cohere"
    case qwen = "Qwen · 國際版"
    case together = "Together AI"
    case cerebras = "Cerebras"
    case custom = "自訂 OpenAI 相容服務"
    case apple = "Apple 語音辨識"

    public var id: String { rawValue }
    var kind: AIProviderKind {
        self == .apple ? .appleSpeech : self == .gemini ? .gemini : .openAICompatible
    }
    var base: String {
        switch self {
        case .gemini: return AIConfiguration.defaultGeminiBaseURL
        case .openAI: return OpenAICompatiblePreset.openAI.rawValue
        case .groq: return OpenAICompatiblePreset.groq.rawValue
        case .mistral: return "https://api.mistral.ai/v1"
        case .claude: return "https://api.anthropic.com/v1"
        case .deepSeek: return "https://api.deepseek.com"
        case .router: return "https://openrouter.ai/api/v1"
        case .xAI: return "https://api.x.ai/v1"
        case .cohere: return "https://api.cohere.ai/compatibility/v1"
        case .qwen: return "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"
        case .together: return "https://api.together.ai/v1"
        case .cerebras: return "https://api.cerebras.ai/v1"
        case .custom, .apple: return ""
        }
    }
    var supportsTranscription: Bool {
        [.gemini, .openAI, .groq, .mistral, .together, .custom, .apple].contains(self)
    }
    static func resolve(_ kind: AIProviderKind, base: String) -> AIService {
        if kind == .appleSpeech { return .apple }
        if kind == .gemini { return .gemini }
        return allCases.first { $0.kind == kind && $0.base == base } ?? .custom
    }
}

public struct ModelChoices: Equatable, Sendable {
    public var transcription: [String] = []
    public var minutes: [String] = []
    public init() {}
}

enum AIAddress {
    static func validate(_ input: String, provider: AIProviderKind) throws -> URL {
        var raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        guard raw.count <= 512, !raw.contains("\\"), !raw.contains("%"),
              !raw.contains(where: { $0.isWhitespace }),
              let parts = URLComponents(string: raw), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let url = try? URLSecurityValidator.validateHTTPSOrLoopback(raw),
              provider != .gemini || raw == AIService.gemini.base
        else { throw AppStoreError.insecureBaseURL(uiText("請確認服務網址。只接受 HTTPS 或本機網址，請勿在網址中加入金鑰或參數。")) }
        return url
    }

    static func safeModel(_ id: String, gemini: Bool) -> Bool {
        !id.isEmpty && id.utf8.count <= 192 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || (gemini ? [45, 46, 95] : [45, 46, 47, 58, 64, 95, 43]).contains($0)
        } && !id.contains("..") && !id.hasPrefix(".")
    }
}

public struct ModelCatalog: Sendable {
    private let transport: any HTTPTransport
    public init(transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    public func list(service: AIService, customURL: String = "", key: String) async throws -> ModelChoices {
        guard service != .apple, !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else {
            throw AppStoreError.invalidInput(uiText("請輸入完整金鑰。"))
        }
        // This is a local typo check, not an authentication test or a reason to contact another provider.
        let hints: [(String, AIService)] = [("sk-ant-", .claude), ("sk-proj-", .openAI), ("sk-or-", .router),
                                           ("gsk_", .groq), ("AIza", .gemini), ("xai-", .xAI)]
        if let hint = hints.first(where: { key.hasPrefix($0.0) }), hint.1 != service {
            throw AppStoreError.invalidInput(uiText("金鑰格式似乎屬於 {0}。請先確認服務商，尚未傳送金鑰。", hint.1.rawValue))
        }
        let base = try AIAddress.validate(service == .custom ? customURL : service.base, provider: service.kind)
        let suffix = service == .gemini ? "v1beta/models" : service == .router ? "models/user" : "models"
        var speech = Set<String>(), chat = Set<String>(), pages = Set<String>()
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            var url = base.appending(path: suffix)
            if service == .cohere {
                url = base.deletingLastPathComponent().deletingLastPathComponent().appending(path: "v1/models")
                url.append(queryItems: [.init(name: "endpoint", value: "chat")])
            }
            if let cursor {
                guard pages.count < 30, cursor.utf8.count <= 4096, pages.insert(cursor).inserted else {
                    throw failure(uiText("模型清單分頁異常，請稍後重試。"))
                }
                url.append(queryItems: [.init(name: service == .gemini ? "pageToken" : service == .cohere ? "page_token" : "after_id", value: cursor)])
            }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            switch service {
            case .gemini: request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            case .claude:
                request.setValue(key, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            default: request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            let (data, response) = try await transport.send(request)
            try Task.checkCancellation()
            switch response.statusCode {
            case 200: break
            case 401, 403: throw failure(uiText("金鑰或模型清單權限不符。請確認服務商和帳戶權限。"))
            case 429: throw failure(uiText("查詢次數已達上限，請稍後重新整理。"))
            case 404, 405: throw failure(uiText("服務沒有提供模型清單，請確認網址或改用支援列出模型的服務。"))
            default: throw failure(uiText("暫時無法取得模型（HTTP {0}）。", response.statusCode))
            }
            guard data.count <= 16_000_000, let body = try? JSONSerialization.jsonObject(with: data) else {
                throw failure(uiText("無法讀取模型清單，請確認服務格式。"))
            }
            let json = body as? [String: Any] ?? [:]
            let named = service == .gemini || service == .cohere
            guard let entries = (json[named ? "models" : "data"] ?? body) as? [[String: Any]] else {
                throw failure(uiText("無法讀取模型清單，請確認服務格式。"))
            }
            for item in entries {
                guard var id = item[named ? "name" : "id"] as? String,
                      !id.contains(key), !id.hasPrefix("sk-"), !id.hasPrefix("AIza"), item["active"] as? Bool != false else { continue }
                if service == .gemini {
                    guard id.hasPrefix("models/"),
                          (item["supportedGenerationMethods"] as? [String])?.contains("generateContent") == true else { continue }
                    id.removeFirst("models/".count)
                }
                guard AIAddress.safeModel(id, gemini: service == .gemini) else { continue }
                let name = id.lowercased()
                let caps = item["capabilities"] as? [String: Any]
                let architecture = item["architecture"] as? [String: Any]
                let inputs = architecture?["input_modalities"] as? [String]
                let outputs = architecture?["output_modalities"] as? [String]
                let audio = name.contains("whisper") || name.contains("transcrib") || name.contains("transcription")
                let type = item["type"] as? String
                if service == .together, let type, !["chat", "audio", "transcribe", "transcription"].contains(type) { continue }
                let excluded = ["embedding", "embed-", "moderation", "rerank", "tts", "realtime", "image", "imagine", "dall-e", "sora", "video", "native-audio", "audio-preview", "speech", "guard-", "ocr-", "live-", "music", "codex", "deep-research", "computer-use", "babbage", "davinci", "instruct", "safety", "robotics"].contains(where: name.contains)
                let generative = service == .gemini && name.hasPrefix("gemini-") && !excluded
                if service.supportsTranscription && !name.contains("diarize") && !name.contains("realtime")
                    && (caps?["audio_transcription"] as? Bool ?? (audio || generative)) {
                    speech.insert(id)
                }
                if !audio && !excluded && caps?["completion_chat"] as? Bool != false
                    && inputs?.contains("text") != false && outputs?.contains("text") != false
                    && (service != .gemini || generative || name.hasPrefix("gemma-"))
                    && (service != .openAI || ["gpt-", "o1", "o3", "o4", "ft:"].contains(where: name.hasPrefix))
                    && (!name.contains("voxtral") || caps?["completion_chat"] as? Bool == true) {
                    chat.insert(id)
                }
            }
            cursor = nil
            if service == .gemini { cursor = json["nextPageToken"] as? String }
            if service == .cohere { cursor = json["next_page_token"] as? String }
            if service == .claude && json["has_more"] as? Bool == true {
                guard let last = json["last_id"] as? String, !last.isEmpty else { throw failure(uiText("模型清單分頁不完整。")) }
                cursor = last
            }
        } while cursor?.isEmpty == false
        var result = ModelChoices()
        result.transcription = speech.sorted()
        result.minutes = chat.sorted()
        return result
    }

    private func failure(_ message: String) -> AppStoreError {
        .providerBadResponse(provider: uiText("模型清單"), message: message)
    }
}

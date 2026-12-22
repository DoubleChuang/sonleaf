import MeetingRecorderCore
import Foundation

public enum AIKeyConfigurationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case singleKey
    case appleSpeechPlusKey
    case separateKeys

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .singleKey:
            return uiText("同一服務處理兩項工作")
        case .appleSpeechPlusKey:
            return uiText("Apple 轉錄，AI 整理紀要")
        case .separateKeys:
            return uiText("分開選擇服務")
        }
    }

    public var summaryDescription: String {
        switch self {
        case .singleKey:
            return uiText("只需一組 API 金鑰，即可同時完成語音轉逐字稿與會議紀要整理。")
        case .appleSpeechPlusKey:
            return uiText("使用裝置內建 Apple 語音辨識轉逐字稿，再以一組文字 AI 金鑰生成會議紀要。")
        case .separateKeys:
            return uiText("可分別指定不同的語音轉錄服務與會議摘要模型。")
        }
    }
}

public enum AIProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case gemini
    case openAICompatible
    case appleSpeech

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .gemini:
            return "Google Gemini"
        case .openAICompatible:
            return uiText("OpenAI 相容服務（OpenAI / Groq / 自訂）")
        case .appleSpeech:
            return uiText("Apple 內建語音辨識")
        }
    }
}

public enum OpenAICompatiblePreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAI = "https://api.openai.com/v1"
    case groq   = "https://api.groq.com/openai/v1"
    case custom = ""

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAI: return "OpenAI"
        case .groq:   return "Groq"
        case .custom: return uiText("自訂 HTTPS 端點")
        }
    }

    public var defaultTranscriptionModel: String {
        switch self {
        case .openAI: return "gpt-4o-transcribe"
        case .groq:   return "whisper-large-v3-turbo"
        case .custom: return "whisper-1"
        }
    }

    public var defaultSummarizationModel: String {
        switch self {
        case .openAI: return "gpt-4o-mini"
        case .groq:   return "openai/gpt-oss-120b"
        case .custom: return "gpt-4o-mini"
        }
    }
}

public struct AIConfiguration: Codable, Equatable, Sendable {
    public static let defaultGeminiBaseURL = "https://generativelanguage.googleapis.com"
    public static let defaultGeminiModel = "gemini-2.5-flash"

    public var mode: AIKeyConfigurationMode
    public var primaryProvider: AIProviderKind
    public var primaryBaseURL: String
    public var primaryTranscriptionModel: String
    public var primarySummarizationModel: String
    public var transcriptionProvider: AIProviderKind
    public var transcriptionBaseURL: String
    public var transcriptionModel: String
    public var summarizationProvider: AIProviderKind
    public var summarizationBaseURL: String
    public var summarizationModel: String
    public var preferredLanguage: String
    public var forceWrittenTraditionalChinese: Bool

    public init(
        mode: AIKeyConfigurationMode = .singleKey,
        primaryProvider: AIProviderKind = .gemini,
        primaryBaseURL: String = AIConfiguration.defaultGeminiBaseURL,
        primaryTranscriptionModel: String = AIConfiguration.defaultGeminiModel,
        primarySummarizationModel: String = AIConfiguration.defaultGeminiModel,
        transcriptionProvider: AIProviderKind = .gemini,
        transcriptionBaseURL: String = AIConfiguration.defaultGeminiBaseURL,
        transcriptionModel: String = AIConfiguration.defaultGeminiModel,
        summarizationProvider: AIProviderKind = .gemini,
        summarizationBaseURL: String = AIConfiguration.defaultGeminiBaseURL,
        summarizationModel: String = AIConfiguration.defaultGeminiModel,
        preferredLanguage: String = "auto",
        forceWrittenTraditionalChinese: Bool = true
    ) {
        self.mode = mode
        self.primaryProvider = primaryProvider
        self.primaryBaseURL = primaryBaseURL
        self.primaryTranscriptionModel = primaryTranscriptionModel
        self.primarySummarizationModel = primarySummarizationModel
        self.transcriptionProvider = transcriptionProvider
        self.transcriptionBaseURL = transcriptionBaseURL
        self.transcriptionModel = transcriptionModel
        self.summarizationProvider = summarizationProvider
        self.summarizationBaseURL = summarizationBaseURL
        self.summarizationModel = summarizationModel
        self.preferredLanguage = preferredLanguage
        self.forceWrittenTraditionalChinese = forceWrittenTraditionalChinese
    }

    public static func defaultFor(provider: AIProviderKind, openAIPreset: OpenAICompatiblePreset = .openAI) -> AIConfiguration {
        switch provider {
        case .gemini:
            return AIConfiguration(
                mode: .singleKey,
                primaryProvider: .gemini,
                primaryBaseURL: defaultGeminiBaseURL,
                primaryTranscriptionModel: defaultGeminiModel,
                primarySummarizationModel: defaultGeminiModel
            )
        case .openAICompatible:
            let base = openAIPreset == .custom ? OpenAICompatiblePreset.openAI.rawValue : openAIPreset.rawValue
            return AIConfiguration(
                mode: .singleKey,
                primaryProvider: .openAICompatible,
                primaryBaseURL: base,
                primaryTranscriptionModel: openAIPreset.defaultTranscriptionModel,
                primarySummarizationModel: openAIPreset.defaultSummarizationModel,
                transcriptionProvider: .openAICompatible,
                transcriptionBaseURL: base,
                transcriptionModel: openAIPreset.defaultTranscriptionModel,
                summarizationProvider: .openAICompatible,
                summarizationBaseURL: base,
                summarizationModel: openAIPreset.defaultSummarizationModel
            )
        case .appleSpeech:
            return AIConfiguration(
                mode: .appleSpeechPlusKey,
                primaryProvider: .gemini,
                primaryBaseURL: defaultGeminiBaseURL,
                primaryTranscriptionModel: "apple-speech",
                primarySummarizationModel: defaultGeminiModel,
                transcriptionProvider: .appleSpeech,
                transcriptionBaseURL: "",
                transcriptionModel: "apple-speech",
                summarizationProvider: .gemini,
                summarizationBaseURL: defaultGeminiBaseURL,
                summarizationModel: defaultGeminiModel
            )
        }
    }
}

public struct ResolvedAIEndpoint: Equatable, Sendable {
    public let provider: AIProviderKind
    public let baseURL: URL?
    public let model: String
    public let apiKey: String?

    public init(provider: AIProviderKind, baseURL: URL?, model: String, apiKey: String?) {
        self.provider = provider
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
    }
}

public struct ResolvedAIPipelineConfig: Equatable, Sendable {
    public let mode: AIKeyConfigurationMode
    public let transcription: ResolvedAIEndpoint
    public let summarization: ResolvedAIEndpoint
    public let preferredLanguage: String
    public let forceWrittenTraditionalChinese: Bool

    public init(
        mode: AIKeyConfigurationMode,
        transcription: ResolvedAIEndpoint,
        summarization: ResolvedAIEndpoint,
        preferredLanguage: String,
        forceWrittenTraditionalChinese: Bool
    ) {
        self.mode = mode
        self.transcription = transcription
        self.summarization = summarization
        self.preferredLanguage = preferredLanguage
        self.forceWrittenTraditionalChinese = forceWrittenTraditionalChinese
    }
}

public final class AIConfigurationStore: @unchecked Sendable {
    public static let defaultUserDefaultsKey = "dev.olk.sonleaf.aiConfiguration.v1"

    private let userDefaults: UserDefaults
    private let defaultsKey: String
    private let lock = NSLock()

    public init(
        userDefaults: UserDefaults = .standard,
        defaultsKey: String = AIConfigurationStore.defaultUserDefaultsKey
    ) {
        self.userDefaults = userDefaults
        self.defaultsKey = defaultsKey
    }

    public func load() -> AIConfiguration {
        lock.lock()
        defer { lock.unlock() }
        guard let data = userDefaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(AIConfiguration.self, from: data)
        else {
            return AIConfiguration()
        }
        return decoded
    }

    public func save(_ config: AIConfiguration) throws {
        let data = try JSONEncoder().encode(config)
        lock.lock()
        defer { lock.unlock() }
        userDefaults.set(data, forKey: defaultsKey)
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        userDefaults.removeObject(forKey: defaultsKey)
    }

    public static func resolveExecutionPlan(
        config: AIConfiguration,
        keychain: any KeychainStoring
    ) throws -> ResolvedAIPipelineConfig {
        for slot in AIKeySlot.active(config) {
            let (kind, raw) = slot.address(config)
            let base = try AIAddress.validate(raw, provider: kind)
            let service = AIService.resolve(kind, base: base.absoluteString)
            var models: [String] = []
            if slot == .speech || (slot == .primary && config.mode == .singleKey) {
                guard service.supportsTranscription else {
                    throw AppStoreError.invalidInput(uiText("請選擇支援語音轉錄的服務，或改用 Apple 語音辨識。"))
                }
                models.append(slot == .primary ? config.primaryTranscriptionModel : config.transcriptionModel)
            }
            if slot != .speech {
                models.append(slot == .minutes ? config.summarizationModel : config.primarySummarizationModel)
            }
            guard models.allSatisfy({ AIAddress.safeModel($0, gemini: kind == .gemini) }) else {
                throw AppStoreError.invalidInput(uiText("請從清單選擇模型。"))
            }
        }
        switch config.mode {
        case .singleKey:
            guard config.primaryProvider != .appleSpeech else {
                throw AppStoreError.invalidInput(uiText("單一金鑰模式需選擇 Gemini 或 OpenAI 相容服務。"))
            }
            let rawKey = try ProviderCredential.read(.primary, config: config, from: keychain)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawKey.isEmpty else {
                throw AppStoreError.missingCredentials(uiText("尚未設定主要 AI API 金鑰，請先於設定中輸入。"))
            }

            let baseURL = try validatedBaseURL(
                for: config.primaryProvider,
                rawBaseURL: config.primaryBaseURL
            )
            let txModel = resolvedModelName(
                config.primaryTranscriptionModel,
                fallback: defaultTranscriptionModel(for: config.primaryProvider, baseURL: baseURL)
            )
            let sumModel = resolvedModelName(
                config.primarySummarizationModel,
                fallback: defaultSummarizationModel(for: config.primaryProvider, baseURL: baseURL)
            )

            return ResolvedAIPipelineConfig(
                mode: .singleKey,
                transcription: ResolvedAIEndpoint(
                    provider: config.primaryProvider,
                    baseURL: baseURL,
                    model: txModel,
                    apiKey: rawKey
                ),
                summarization: ResolvedAIEndpoint(
                    provider: config.primaryProvider,
                    baseURL: baseURL,
                    model: sumModel,
                    apiKey: rawKey
                ),
                preferredLanguage: config.preferredLanguage,
                forceWrittenTraditionalChinese: config.forceWrittenTraditionalChinese
            )

        case .appleSpeechPlusKey:
            guard config.primaryProvider != .appleSpeech else {
                throw AppStoreError.invalidInput(uiText("請選擇 Gemini 或 OpenAI 相容服務作為會議紀要整理模型。"))
            }
            let rawKey = try ProviderCredential.read(.primary, config: config, from: keychain)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawKey.isEmpty else {
                throw AppStoreError.missingCredentials(uiText("尚未設定文字整理 AI API 金鑰，請先於設定中輸入。"))
            }

            let baseURL = try validatedBaseURL(
                for: config.primaryProvider,
                rawBaseURL: config.primaryBaseURL
            )
            let sumModel = resolvedModelName(
                config.primarySummarizationModel,
                fallback: defaultSummarizationModel(for: config.primaryProvider, baseURL: baseURL)
            )

            return ResolvedAIPipelineConfig(
                mode: .appleSpeechPlusKey,
                transcription: ResolvedAIEndpoint(
                    provider: .appleSpeech,
                    baseURL: nil,
                    model: "apple-speech",
                    apiKey: nil
                ),
                summarization: ResolvedAIEndpoint(
                    provider: config.primaryProvider,
                    baseURL: baseURL,
                    model: sumModel,
                    apiKey: rawKey
                ),
                preferredLanguage: config.preferredLanguage,
                forceWrittenTraditionalChinese: config.forceWrittenTraditionalChinese
            )

        case .separateKeys:
            let txEndpoint: ResolvedAIEndpoint
            if config.transcriptionProvider == .appleSpeech {
                txEndpoint = ResolvedAIEndpoint(
                    provider: .appleSpeech,
                    baseURL: nil,
                    model: "apple-speech",
                    apiKey: nil
                )
            } else {
                let txKey = try ProviderCredential.read(.speech, config: config, from: keychain)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !txKey.isEmpty else {
                    throw AppStoreError.missingCredentials(uiText("尚未設定語音轉錄專用 API 金鑰，請先於設定中輸入。"))
                }
                let txBase = try validatedBaseURL(
                    for: config.transcriptionProvider,
                    rawBaseURL: config.transcriptionBaseURL
                )
                let txModel = resolvedModelName(
                    config.transcriptionModel,
                    fallback: defaultTranscriptionModel(for: config.transcriptionProvider, baseURL: txBase)
                )
                txEndpoint = ResolvedAIEndpoint(
                    provider: config.transcriptionProvider,
                    baseURL: txBase,
                    model: txModel,
                    apiKey: txKey
                )
            }

            guard config.summarizationProvider != .appleSpeech else {
                throw AppStoreError.invalidInput(uiText("會議紀要整理模型需使用 Gemini 或 OpenAI 相容服務。"))
            }
            let sumKey = try ProviderCredential.read(.minutes, config: config, from: keychain)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !sumKey.isEmpty else {
                throw AppStoreError.missingCredentials(uiText("尚未設定會議紀要整理專用 API 金鑰，請先於設定中輸入。"))
            }
            let sumBase = try validatedBaseURL(
                for: config.summarizationProvider,
                rawBaseURL: config.summarizationBaseURL
            )
            let sumModel = resolvedModelName(
                config.summarizationModel,
                fallback: defaultSummarizationModel(for: config.summarizationProvider, baseURL: sumBase)
            )
            let sumEndpoint = ResolvedAIEndpoint(
                provider: config.summarizationProvider,
                baseURL: sumBase,
                model: sumModel,
                apiKey: sumKey
            )

            return ResolvedAIPipelineConfig(
                mode: .separateKeys,
                transcription: txEndpoint,
                summarization: sumEndpoint,
                preferredLanguage: config.preferredLanguage,
                forceWrittenTraditionalChinese: config.forceWrittenTraditionalChinese
            )
        }
    }

    private static func validatedBaseURL(for provider: AIProviderKind, rawBaseURL: String) throws -> URL {
        try AIAddress.validate(rawBaseURL, provider: provider)
    }

    private static func resolvedModelName(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    private static func defaultTranscriptionModel(for provider: AIProviderKind, baseURL: URL) -> String {
        switch provider {
        case .gemini:
            return AIConfiguration.defaultGeminiModel
        case .appleSpeech:
            return "apple-speech"
        case .openAICompatible:
            let host = baseURL.host?.lowercased() ?? ""
            if host == "api.groq.com" {
                return OpenAICompatiblePreset.groq.defaultTranscriptionModel
            }
            return OpenAICompatiblePreset.openAI.defaultTranscriptionModel
        }
    }

    private static func defaultSummarizationModel(for provider: AIProviderKind, baseURL: URL) -> String {
        switch provider {
        case .gemini:
            return AIConfiguration.defaultGeminiModel
        case .appleSpeech:
            return AIConfiguration.defaultGeminiModel
        case .openAICompatible:
            let host = baseURL.host?.lowercased() ?? ""
            if host == "api.groq.com" {
                return OpenAICompatiblePreset.groq.defaultSummarizationModel
            }
            return OpenAICompatiblePreset.openAI.defaultSummarizationModel
        }
    }
}

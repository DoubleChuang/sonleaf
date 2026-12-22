import Foundation
import Testing
@testable import MeetingRecorderKit

// MARK: - Test Doubles

final class MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: String
        let headers: [String: String]
        let bodyData: Data?
        let uploadedFileURL: URL?
    }

    private let lock = NSLock()
    private var handler: @Sendable (URLRequest, URL?) throws -> (Data, HTTPURLResponse)
    private(set) var recordedRequests: [RecordedRequest] = []

    init(handler: @escaping @Sendable (URLRequest, URL?) throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try recordAndExecute(request, uploadedFileURL: nil)
    }

    func uploadFile(_ request: URLRequest, fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        try recordAndExecute(request, uploadedFileURL: fileURL)
    }

    private func recordAndExecute(_ request: URLRequest, uploadedFileURL: URL?) throws -> (Data, HTTPURLResponse) {
        let recorded = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: request.url?.absoluteString ?? "",
            headers: request.allHTTPHeaderFields ?? [:],
            bodyData: request.httpBody,
            uploadedFileURL: uploadedFileURL
        )
        lock.lock()
        recordedRequests.append(recorded)
        lock.unlock()
        return try handler(request, uploadedFileURL)
    }

    func requestsSnapshot() -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }
}

struct MockAppleSpeechRecognizer: AppleSpeechRecognizing {
    let resultToReturn: TranscriptResult

    func transcribe(audioFileURL: URL, language: String) async throws -> TranscriptResult {
        resultToReturn
    }
}

final class MockBookmarkResolver: BookmarkResolving, @unchecked Sendable {
    private let lock = NSLock()
    var resolvedURL: URL
    var isStaleOnResolve: Bool
    var failResolve: Bool
    var activeAccessCount: Int = 0
    var totalStartCalls: Int = 0
    var totalStopCalls: Int = 0

    init(resolvedURL: URL, isStaleOnResolve: Bool = false, failResolve: Bool = false) {
        self.resolvedURL = resolvedURL
        self.isStaleOnResolve = isStaleOnResolve
        self.failResolve = failResolve
    }

    func createBookmark(for url: URL) throws -> Data {
        Data(url.path.utf8)
    }

    func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if failResolve {
            throw AppStoreError.storagePermissionDenied("模擬書籤失效")
        }
        return (resolvedURL, isStaleOnResolve)
    }

    func startAccessing(_ url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        activeAccessCount += 1
        totalStartCalls += 1
        return true
    }

    func stopAccessing(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        activeAccessCount -= 1
        totalStopCalls += 1
    }
}

func makeHTTPResponse(url: URL, statusCode: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
}

func makeTempDirectory(prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - Tests

@Suite("MeetingRecorderKit Core Engine Tests")
struct CoreEngineTests {
    @Test func timeCodedMinutesPreserveIdentifiersAndWrittenChinese() {
        let markers = (0..<312).map { index in
            "[00:12:34] ACT-\(index) DEC-\(index) review@example.org https://example.org/a_b?id=\(index)"
        }
        let source = markers.map { "我哋已经确认会议纪要，詳見\($0)。" }.joined(separator: "\n")
        let expected = markers.map { "我們已經確認會議紀要，詳見\($0)。" }.joined(separator: "\n")
        #expect(TraditionalChineseNormalizer.normalize(source) == expected)
    }


    @Test("Keychain store saves, loads, updates, deletes, and rejects empty secrets")
    func keychainCrudAndValidation() throws {
        let store = InMemoryKeychainStore()
        for account in CredentialAccount.allCases {
            try store.saveSecret("secret-\(account.rawValue)", for: account)
            #expect(try store.loadSecret(for: account) == "secret-\(account.rawValue)")
        }
        #expect(try store.allStoredAccounts().count == CredentialAccount.allCases.count)

        try store.saveSecret("updated-primary-key", for: .aiPrimaryApiKey)
        #expect(try store.loadSecret(for: .aiPrimaryApiKey) == "updated-primary-key")

        try store.deleteSecret(for: .aiPrimaryApiKey)
        #expect(try store.loadSecret(for: .aiPrimaryApiKey) == nil)

        #expect(throws: AppStoreError.invalidInput("金鑰或密碼不可為空白。")) {
            try store.saveSecret("   \n\t ", for: .aiPrimaryApiKey)
        }

        // Verify AppleKeychainStore rejects empty input without requiring OS keychain write
        let appleStore = AppleKeychainStore(service: "dev.olk.sonleaf.test.\(UUID().uuidString)")
        #expect(throws: AppStoreError.invalidInput("金鑰或密碼不可為空白。")) {
            try appleStore.saveSecret("  ", for: .aiPrimaryApiKey)
        }
    }

    @Test("AIConfigurationStore resolves singleKey, appleSpeechPlusKey, and separateKeys without leaking secrets")
    func aiConfigurationModesAndIsolation() throws {
        let suiteName = "mmp-kit-ai-config-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let configStore = AIConfigurationStore(userDefaults: defaults)
        let keychain = InMemoryKeychainStore()

        // 1. Single key mode with Gemini
        let singleConfig = AIConfiguration.defaultFor(provider: .gemini)
        try configStore.save(singleConfig)
        try keychain.saveSecret("AIzaTestPrimaryKey123456", for: .aiPrimaryApiKey)

        let rawSavedData = defaults.data(forKey: AIConfigurationStore.defaultUserDefaultsKey)!
        let rawSavedString = String(data: rawSavedData, encoding: .utf8)!
        #expect(!rawSavedString.contains("AIzaTestPrimaryKey123456"))

        let singlePlan = try AIConfigurationStore.resolveExecutionPlan(config: configStore.load(), keychain: keychain)
        #expect(singlePlan.mode == .singleKey)
        #expect(singlePlan.transcription.provider == .gemini)
        #expect(singlePlan.summarization.provider == .gemini)
        #expect(singlePlan.transcription.apiKey == "AIzaTestPrimaryKey123456")
        #expect(singlePlan.summarization.apiKey == "AIzaTestPrimaryKey123456")

        // 2. Apple Speech + single LLM key mode
        var hybridConfig = AIConfiguration.defaultFor(provider: .appleSpeech)
        hybridConfig.primaryProvider = .openAICompatible
        hybridConfig.primaryBaseURL = OpenAICompatiblePreset.groq.rawValue
        hybridConfig.primarySummarizationModel = OpenAICompatiblePreset.groq.defaultSummarizationModel

        let hybridPlan = try AIConfigurationStore.resolveExecutionPlan(config: hybridConfig, keychain: keychain)
        #expect(hybridPlan.transcription.provider == .appleSpeech)
        #expect(hybridPlan.transcription.apiKey == nil)
        #expect(hybridPlan.summarization.provider == .openAICompatible)
        #expect(hybridPlan.summarization.baseURL?.absoluteString == "https://api.groq.com/openai/v1")
        #expect(hybridPlan.summarization.apiKey == "AIzaTestPrimaryKey123456")

        // 3. Separate keys mode
        try keychain.saveSecret("sk-tx-separate-9999", for: .aiTranscriptionApiKey)
        try keychain.saveSecret("AIzaSumSeparate8888", for: .aiSummarizationApiKey)
        var separateConfig = AIConfiguration()
        separateConfig.mode = .separateKeys
        separateConfig.transcriptionProvider = .openAICompatible
        separateConfig.transcriptionBaseURL = OpenAICompatiblePreset.openAI.rawValue
        separateConfig.transcriptionModel = "whisper-1"
        separateConfig.summarizationProvider = .gemini
        separateConfig.summarizationBaseURL = AIConfiguration.defaultGeminiBaseURL
        separateConfig.summarizationModel = "gemini-2.5-flash"

        let separatePlan = try AIConfigurationStore.resolveExecutionPlan(config: separateConfig, keychain: keychain)
        #expect(separatePlan.transcription.provider == .openAICompatible)
        #expect(separatePlan.transcription.apiKey == "sk-tx-separate-9999")
        #expect(separatePlan.summarization.provider == .gemini)
        #expect(separatePlan.summarization.apiKey == "AIzaSumSeparate8888")

        // Missing key error
        try keychain.deleteSecret(for: .aiPrimaryApiKey)
        #expect(throws: AppStoreError.self) {
            _ = try AIConfigurationStore.resolveExecutionPlan(config: singleConfig, keychain: keychain)
        }
    }

    @Test("URLSecurityValidator allows HTTPS and loopback HTTP, rejects non-loopback HTTP")
    func urlSecurityValidation() throws {
        #expect(try URLSecurityValidator.validateHTTPSOrLoopback("https://generativelanguage.googleapis.com").scheme == "https")
        #expect(try URLSecurityValidator.validateHTTPSOrLoopback("http://127.0.0.1:11434/v1").host == "127.0.0.1")
        #expect(try URLSecurityValidator.validateHTTPSOrLoopback("http://localhost:8080/v1").host == "localhost")
        #expect(try URLSecurityValidator.validateHTTPSOrLoopback("http://[::1]:8080").scheme == "http")

        #expect(throws: AppStoreError.self) {
            _ = try URLSecurityValidator.validateHTTPSOrLoopback("http://api.example.com/v1")
        }
        #expect(throws: AppStoreError.self) {
            _ = try URLSecurityValidator.validateHTTPSOrLoopback("ftp://example.com")
        }
    }

    @Test("SecretRedactor redacts secrets and headers and masks keys cleanly")
    func secretRedactionAndMasking() {
        let secret = "my-super-secret-value-1234"
        let raw = "Failed Authorization: Bearer sk-abc1234567890 with x-goog-api-key: AIzaSyTestKey1234567 and \(secret)"
        let redacted = SecretRedactor.redact(raw, knownSecrets: [secret])

        #expect(!redacted.contains(secret))
        #expect(!redacted.contains("sk-abc1234567890"))
        #expect(!redacted.contains("AIzaSyTestKey1234567"))
        #expect(redacted.contains("[REDACTED]"))

        #expect(SecretRedactor.mask("123456") == "••••")
        #expect(SecretRedactor.mask("sk-1234567890abcd") == "••••abcd")
    }

    @Test("TraditionalChineseNormalizer converts Cantonese and Simplified Chinese without false positives on 關係/係數 and preserves URLs")
    func traditionalChineseNormalization() {
        // False-positive protection
        let validFormal = "我們已經確認系統與體系之間的關係和係數，請檢視 https://example.com/path?x=1。"
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(validFormal))
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(validFormal))

        // Cantonese detection & conversion + URL/ID preservation
        let cantoneseInput = "我哋而家喺度討論佢嘅項目，係咪需要更新 https://example.com/a_b?id=1 同埋 ACT-001？"
        #expect(TraditionalChineseNormalizer.containsColloquialCantonese(cantoneseInput))
        let normalizedCantonese = TraditionalChineseNormalizer.normalize(cantoneseInput)
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(normalizedCantonese))
        #expect(normalizedCantonese.contains("https://example.com/a_b?id=1"))
        #expect(normalizedCantonese.contains("ACT-001"))

        // Simplified Chinese detection & conversion + email/timestamp preservation
        let simplifiedInput = "请确认这次会议纪要与音频文件链接，负责人为测试人员，详见 test.user@example.com 于 14:30 提交。"
        #expect(TraditionalChineseNormalizer.containsSimplifiedChinese(simplifiedInput))
        let normalizedSimplified = TraditionalChineseNormalizer.normalize(simplifiedInput)
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(normalizedSimplified))
        #expect(normalizedSimplified.contains("會議紀要"))
        #expect(normalizedSimplified.contains("音訊"))
        #expect(normalizedSimplified.contains("test.user@example.com"))
        #expect(normalizedSimplified.contains("14:30"))
    }

    @Test("GeminiAudioTranscriber uses inline_data for <=14MB and Files API upload+polling for >14MB")
    func geminiAudioInlineAndFilesAPI() async throws {
        let tempDir = try makeTempDirectory(prefix: "mmp-kit-gemini-audio")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = tempDir.appendingPathComponent("meeting.m4a")
        try Data(repeating: 0x41, count: 64).write(to: audioURL)

        let endpoint = ResolvedAIEndpoint(
            provider: .gemini,
            baseURL: URL(string: "https://generativelanguage.googleapis.com")!,
            model: "gemini-2.5-flash",
            apiKey: "AIzaMockGeminiKey987654"
        )

        // 1. Inline path
        let inlineTransport = MockHTTPTransport { request, _ in
            let bodyJSON: [String: Any] = [
                "candidates": [
                    [
                        "content": [
                            "parts": [
                                ["text": "{\"language\":\"zh-TW\",\"segments\":[{\"start\":\"00:00:01\",\"end\":\"00:00:05\",\"speaker\":\"Alex\",\"text\":\"確認下週發佈計畫。\"}]}"]
                            ]
                        ]
                    ]
                ]
            ]
            return (try JSONSerialization.data(withJSONObject: bodyJSON), makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let inlineTranscriber = GeminiAudioTranscriber(transport: inlineTransport, inlineThresholdBytes: 1024)
        let inlineResult = try await inlineTranscriber.transcribe(audioFileURL: audioURL, endpoint: endpoint, language: "auto")
        #expect(inlineResult.turns.count == 1)
        #expect(inlineResult.turns[0].speaker == "Alex")
        #expect(inlineTransport.requestsSnapshot().count == 1)
        let inlineReq = inlineTransport.requestsSnapshot()[0]
        #expect(!inlineReq.url.contains("AIzaMockGeminiKey987654"))
        #expect(inlineReq.headers["x-goog-api-key"] == "AIzaMockGeminiKey987654")
        let inlineBodyString = String(data: inlineReq.bodyData ?? Data(), encoding: .utf8) ?? ""
        #expect(inlineBodyString.contains("inline_data"))

        // 2. Files API path (threshold 16 bytes -> 64 byte file triggers resumable upload)
        final class PollCounter: @unchecked Sendable {
            private let lock = NSLock()
            var pollCount = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                pollCount += 1
                return pollCount
            }
        }
        let pollCounter = PollCounter()
        let filesTransport = MockHTTPTransport { request, uploadedFile in
            let urlStr = request.url!.absoluteString
            if urlStr.contains("/upload/v1beta/files") {
                return (
                    Data("{}".utf8),
                    makeHTTPResponse(
                        url: request.url!,
                        statusCode: 200,
                        headers: ["x-goog-upload-url": "https://generativelanguage.googleapis.com/upload/session/abc"]
                    )
                )
            }
            if urlStr.contains("/upload/session/abc") {
                #expect(uploadedFile == audioURL)
                let obj: [String: Any] = [
                    "file": [
                        "name": "files/test123",
                        "uri": "https://generativelanguage.googleapis.com/v1beta/files/test123",
                        "mimeType": "audio/mp4",
                        "state": "PROCESSING"
                    ]
                ]
                return (try JSONSerialization.data(withJSONObject: obj), makeHTTPResponse(url: request.url!, statusCode: 200))
            }
            if request.httpMethod == "GET" && urlStr.contains("/v1beta/files/test123") {
                let count = pollCounter.next()
                let state = count >= 2 ? "ACTIVE" : "PROCESSING"
                let obj: [String: Any] = [
                    "file": [
                        "name": "files/test123",
                        "uri": "https://generativelanguage.googleapis.com/v1beta/files/test123",
                        "mimeType": "audio/mp4",
                        "state": state
                    ]
                ]
                return (try JSONSerialization.data(withJSONObject: obj), makeHTTPResponse(url: request.url!, statusCode: 200))
            }
            if request.httpMethod == "POST" && urlStr.contains(":generateContent") {
                let obj: [String: Any] = [
                    "candidates": [
                        [
                            "content": [
                                "parts": [
                                    ["text": "{\"language\":\"zh-TW\",\"segments\":[{\"start\":\"00:00:10\",\"end\":null,\"speaker\":\"Speaker 1\",\"text\":\"大型錄音檔案轉錄完成。\"}]}"]
                                ]
                            ]
                        ]
                    ]
                ]
                return (try JSONSerialization.data(withJSONObject: obj), makeHTTPResponse(url: request.url!, statusCode: 200))
            }
            return (Data("{}".utf8), makeHTTPResponse(url: request.url!, statusCode: 200))
        }

        let filesTranscriber = GeminiAudioTranscriber(
            transport: filesTransport,
            inlineThresholdBytes: 16,
            maxPollAttempts: 5,
            pollIntervalNanoseconds: 1_000_000
        )
        let filesResult = try await filesTranscriber.transcribe(audioFileURL: audioURL, endpoint: endpoint, language: "zh-TW")
        #expect(filesResult.turns[0].text == "大型錄音檔案轉錄完成。")
        let recorded = filesTransport.requestsSnapshot()
        #expect(recorded.contains { $0.uploadedFileURL == audioURL })
        #expect(recorded.contains { $0.method == "GET" && $0.url.contains("/v1beta/files/test123") })
        let genReq = recorded.first { $0.url.contains(":generateContent") }!
        let genBody = String(data: genReq.bodyData ?? Data(), encoding: .utf8) ?? ""
        #expect(genBody.contains("file_data"))
    }

    @Test("OpenAICompatibleAudioTranscriber enforces 25MB limit, respects explicit model choice, and gives Chinese guidance on 404/405")
    func openAIAudioGuardFallbackAndGuidance() async throws {
        let tempDir = try makeTempDirectory(prefix: "mmp-kit-openai-audio")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let smallAudio = tempDir.appendingPathComponent("small.m4a")
        try Data(repeating: 0x55, count: 64).write(to: smallAudio)

        // 1. 25 MB limit guard using sparse file
        let bigAudio = tempDir.appendingPathComponent("oversized.m4a")
        FileManager.default.createFile(atPath: bigAudio.path, contents: nil)
        let handle = try FileHandle(forWritingTo: bigAudio)
        try handle.truncate(atOffset: UInt64(AudioTranscriptionLimits.openAIWhisperMaxBytes + 1))
        try handle.close()

        let dummyTransport = MockHTTPTransport { req, _ in
            (Data(), makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        let openAITranscriber = OpenAICompatibleAudioTranscriber(transport: dummyTransport)
        let openAIEndpoint = ResolvedAIEndpoint(
            provider: .openAICompatible,
            baseURL: URL(string: "https://api.openai.com/v1")!,
            model: "gpt-4o-transcribe",
            apiKey: "sk-openai-test-1234"
        )

        do {
            _ = try await openAITranscriber.transcribe(audioFileURL: bigAudio, endpoint: openAIEndpoint, language: "auto")
            Issue.record("Expected inputTooLarge error for >25MB file")
        } catch let err as AppStoreError {
            if case .inputTooLarge = err {
                // expected
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // The selected model must not silently change on an API error.
        let unavailable = MockHTTPTransport { req, _ in
            (Data(), makeHTTPResponse(url: req.url!, statusCode: 404))
        }
        let selected = OpenAICompatibleAudioTranscriber(transport: unavailable)
        await #expect(throws: AppStoreError.self) {
            try await selected.transcribe(audioFileURL: smallAudio, endpoint: openAIEndpoint, language: "zh-TW")
        }
        #expect(unavailable.requestsSnapshot().count == 1)
        let working = MockHTTPTransport { req, _ in
            let payload = #"{"language":"zh","duration":12.5,"segments":[{"start":0.0,"end":4.0,"text":"確認本週交付進度。"}]}"#
            return (Data(payload.utf8), makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        let result = try await OpenAICompatibleAudioTranscriber(transport: working)
            .transcribe(audioFileURL: smallAudio, endpoint: openAIEndpoint, language: "zh-TW")
        #expect(result.modelUsed == "gpt-4o-transcribe")
        #expect(result.turns.first?.text == "確認本週交付進度。")

        // 3. Text-only endpoint 405 guidance recommending appleSpeechPlusKey
        let openRouterEndpoint = ResolvedAIEndpoint(
            provider: .openAICompatible,
            baseURL: URL(string: "https://openrouter.ai/api/v1")!,
            model: "openai/gpt-4o-mini",
            apiKey: "sk-or-test-1234"
        )
        let textOnlyTransport = MockHTTPTransport { req, _ in
            (Data("Method Not Allowed".utf8), makeHTTPResponse(url: req.url!, statusCode: 405))
        }
        let textOnlyTranscriber = OpenAICompatibleAudioTranscriber(transport: textOnlyTransport)
        do {
            _ = try await textOnlyTranscriber.transcribe(audioFileURL: smallAudio, endpoint: openRouterEndpoint, language: "auto")
            Issue.record("Expected providerBadResponse on 405")
        } catch let err as AppStoreError {
            if case .providerBadResponse(_, let message) = err {
                #expect(message.contains("Apple 內建語音 + 單一文字整理金鑰"))
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
    }

    @Test("TranscriptChunker splits oversized single turns and honors overlap & limit strictly")
    func transcriptChunkerOversizedTurn() throws {
        let longText = Array(repeating: "這是一個很長的討論句子，包含具體的數據與時間表。", count: 8).joined()
        let turns = [
            TranscriptTurn(start: "00:00:01", speaker: "Alex", text: longText),
            TranscriptTurn(start: "00:01:00", speaker: "Alice", text: "好的，我們下週二前完成驗證。")
        ]
        let limit = 45
        let chunks = try TranscriptChunker.chunkTranscript(turns: turns, chunkCharLimit: limit, chunkOverlapTurns: 1)
        #expect(chunks.count > 2)
        for chunk in chunks {
            #expect(chunk.text.count <= limit)
            #expect(chunk.charCount == chunk.text.count)
        }
    }

    @Test("CompositeMinutesGenerator runs single-pass Gemini with 400 schema fallback and OpenAI map-reduce")
    func minutesGenerationSinglePassAndMapReduce() async throws {
        let meta = MinutesMetadata(
            title: "產品發佈檢討",
            date: "2026-12-08",
            time: "14:00",
            duration: "30m",
            language: "zh-TW",
            attendees: ["Alex", "Alice"],
            sourceFile: "20261208_1400_產品發佈檢討_external.m4a",
            sourceFormat: "m4a",
            generatedAt: "2026-12-08T14:30:00+08:00"
        )

        // 1. Gemini single-pass with HTTP 400 responseJsonSchema fallback & Cantonese/Simplified normalization
        let geminiTransport = MockHTTPTransport { req, _ in
            let bodyStr = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
            if bodyStr.contains("responseJsonSchema") {
                return (
                    Data("{\"error\":{\"message\":\"Unknown name responseJsonSchema\"}}".utf8),
                    makeHTTPResponse(url: req.url!, statusCode: 400)
                )
            }
            let extraction: [String: Any] = [
                "detectedLanguage": "zh-TW",
                "executiveSummary": "我哋今天确认了项目发布时间与数据链接。",
                "topics": [
                    ["title": "发布进度", "summary": "确认系统上线关系。", "keyPoints": ["已完成测试"], "speakers": ["Alex", "Alice"]]
                ],
                "decisions": [
                    ["decision": "定于周五上线", "owner": "Alex", "rationale": "全部测试通过"]
                ],
                "actionItems": [
                    ["task": "上传最终版本", "owner": "我", "dueDate": "2026-12-10", "priority": "high", "status": "open", "context": "App Store"],
                    ["task": "补充隐私说明", "owner": "Alice", "dueDate": "2026-12-11", "priority": "medium", "status": "open", "context": NSNull()]
                ],
                "openQuestions": [],
                "risks": [],
                "nextSteps": ["提交审核"],
                "memoryAnchors": ["周五正式上线"]
            ]
            let jsonText = String(data: try JSONSerialization.data(withJSONObject: extraction), encoding: .utf8)!
            let responseObj: [String: Any] = [
                "candidates": [["content": ["parts": [["text": jsonText]]]]]
            ]
            return (try JSONSerialization.data(withJSONObject: responseObj), makeHTTPResponse(url: req.url!, statusCode: 200))
        }

        let keychain = InMemoryKeychainStore(initialSecrets: [.aiPrimaryApiKey: "AIzaSingleKeyTest1234"])
        let plan = try AIConfigurationStore.resolveExecutionPlan(
            config: AIConfiguration.defaultFor(provider: .gemini),
            keychain: keychain
        )
        let transcript = TranscriptResult(
            providerUsed: "gemini",
            modelUsed: "gemini-2.5-flash",
            language: "zh-TW",
            onDevice: false,
            durationSeconds: 1800,
            turns: [TranscriptTurn(start: "00:00:05", speaker: "Alex", text: "今天確認週五發佈。")],
            text: "[00:00:05] Alex: 今天確認週五發佈。"
        )

        let generator = CompositeMinutesGenerator(transport: geminiTransport, chunkCharLimit: 500, chunkOverlapTurns: 1)
        let minutes = try await generator.generateMinutes(transcript: transcript, metadata: meta, plan: plan)

        #expect(minutes.decisions.first?.id == "DEC-001")
        #expect(minutes.actionItems.first?.id == "ACT-001")
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(minutes.executiveSummary))
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(minutes.executiveSummary))
        #expect(minutes.topics.first?.summary.contains("關係") == true)

        let markdown = MinutesMarkdownRenderer.renderWrittenChinese(
            minutes: minutes,
            driveLink: "https://drive.google.com/file/d/abc/view",
            meetingApp: "Zoom",
            sourceTag: "internal"
        )
        #expect(markdown.contains("https://drive.google.com/file/d/abc/view"))
        #expect(markdown.contains("我的待辦事項"))
        #expect(markdown.contains("提醒 Alice"))
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(markdown))
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(markdown))

        // 2. OpenAI-compatible map-reduce across 2 chunks + json_schema -> json_object 400 fallback
        let openAITransport = MockHTTPTransport { req, _ in
            let bodyStr = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
            if bodyStr.contains("\"json_schema\"") {
                return (
                    Data("{\"error\":{\"message\":\"json_schema unsupported\"}}".utf8),
                    makeHTTPResponse(url: req.url!, statusCode: 400)
                )
            }
            if bodyStr.contains("TRANSCRIPT CHUNK") {
                let chunkObj: [String: Any] = [
                    "chunkIndex": 0,
                    "summaryNotes": "段落摘要",
                    "topics": [],
                    "decisions": [],
                    "actionItems": [],
                    "openQuestions": [],
                    "risks": [],
                    "memoryAnchors": ["關鍵進度"]
                ]
                let content = String(data: try JSONSerialization.data(withJSONObject: chunkObj), encoding: .utf8)!
                return (
                    try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]]),
                    makeHTTPResponse(url: req.url!, statusCode: 200)
                )
            }
            let finalObj: [String: Any] = [
                "detectedLanguage": "zh-TW",
                "executiveSummary": "整合各段摘要後的最終結論。",
                "topics": [],
                "decisions": [],
                "actionItems": [],
                "openQuestions": [],
                "risks": [],
                "nextSteps": ["完成驗收"],
                "memoryAnchors": ["驗收通過"]
            ]
            let content = String(data: try JSONSerialization.data(withJSONObject: finalObj), encoding: .utf8)!
            return (
                try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]]),
                makeHTTPResponse(url: req.url!, statusCode: 200)
            )
        }

        let hybridPlan = ResolvedAIPipelineConfig(
            mode: .appleSpeechPlusKey,
            transcription: ResolvedAIEndpoint(provider: .appleSpeech, baseURL: nil, model: "apple-speech", apiKey: nil),
            summarization: ResolvedAIEndpoint(
                provider: .openAICompatible,
                baseURL: URL(string: "https://api.openai.com/v1")!,
                model: "gpt-4o-mini",
                apiKey: "sk-hybrid-key-9999"
            ),
            preferredLanguage: "zh-TW",
            forceWrittenTraditionalChinese: true
        )

        let appleBridge = CompositeAudioTranscriber(
            transport: openAITransport,
            appleSpeechRecognizer: MockAppleSpeechRecognizer(resultToReturn: TranscriptResult(
                providerUsed: "apple-speech",
                modelUsed: "SFSpeechRecognizer",
                language: "zh-TW",
                onDevice: true,
                durationSeconds: 120,
                turns: [
                    TranscriptTurn(start: "00:00:01", speaker: "Alex", text: String(repeating: "第一段重要內容。", count: 8)),
                    TranscriptTurn(start: "00:01:00", speaker: "Alice", text: String(repeating: "第二段重要內容。", count: 8))
                ],
                text: "Apple Speech 逐字稿"
            ))
        )
        let appleTx = try await appleBridge.transcribe(
            audioFileURL: {
                let tmp = try makeTempDirectory(prefix: "mmp-kit-apple")
                let f = tmp.appendingPathComponent("voice.m4a")
                try Data([0x01, 0x02]).write(to: f)
                return f
            }(),
            plan: hybridPlan
        )
        #expect(appleTx.onDevice == true)

        let mapReduceGen = CompositeMinutesGenerator(transport: openAITransport, chunkCharLimit: 90, chunkOverlapTurns: 0)
        let reducedMinutes = try await mapReduceGen.generateMinutes(transcript: appleTx, metadata: meta, plan: hybridPlan)
        #expect(reducedMinutes.executiveSummary == "整合各段摘要後的最終結論。")
        // Should have at least 2 map requests + 1 reduce request (+ fallback retries)
        #expect(openAITransport.requestsSnapshot().count >= 3)
    }

    @Test("AudioStorageManager switches destinations, enforces Audio-Preservation Invariant on failure, and filters scanned files")
    func audioStorageDestinationsFallbackAndScan() throws {
        let suiteName = "mmp-kit-storage-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempRoot = try makeTempDirectory(prefix: "mmp-kit-storage-root")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let appDocs = tempRoot.appendingPathComponent("AppDocuments/Recordings", isDirectory: true)
        let customFolder = tempRoot.appendingPathComponent("CustomFolder", isDirectory: true)
        let stagingDir = tempRoot.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: customFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let resolver = MockBookmarkResolver(resolvedURL: customFolder)
        let manager = AudioStorageManager(
            appDocumentsRootURL: appDocs,
            userDefaults: defaults,
            bookmarkResolver: resolver
        )

        var comps = DateComponents()
        comps.year = 2026
        comps.month = 12
        comps.day = 8
        comps.hour = 3
        comps.minute = 30
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        let fixedDate = Calendar(identifier: .gregorian).date(from: comps)! // 11:30 HKT

        // 1. Default appDocuments save
        let staging1 = stagingDir.appendingPathComponent("rec1.m4a")
        try Data([0x10, 0x20, 0x30]).write(to: staging1)
        let res1 = try manager.saveAudioFile(from: staging1, title: "Product Sync", sourceTag: "external", date: fixedDate)
        #expect(!res1.usedFallbackToAppDocuments)
        #expect(res1.fileName == "20261208_1130_Product_Sync_external.m4a")
        #expect(res1.relativeSubpath == "2026-12/2026-12-08/20261208_1130_Product_Sync_external.m4a")
        #expect(FileManager.default.fileExists(atPath: res1.finalURL.path))
        #expect(!FileManager.default.fileExists(atPath: staging1.path))

        // 2. Switch to customFolder, verify balanced scoped access, _v2 collision, and scan filtering
        let switched = try manager.switchDestination(preset: .customFolder, folderURL: customFolder, displayName: "自訂雲端碟")
        #expect(switched.activePreset == .customFolder)
        #expect(resolver.activeAccessCount == 0)

        let staging2a = stagingDir.appendingPathComponent("rec2a.m4a")
        try Data([0x40, 0x50]).write(to: staging2a)
        let res2a = try manager.saveAudioFile(from: staging2a, title: "Weekly Review", sourceTag: "internal", date: fixedDate)
        #expect(res2a.finalURL.path.hasPrefix(customFolder.path))
        #expect(resolver.activeAccessCount == 0)

        let staging2b = stagingDir.appendingPathComponent("rec2b.m4a")
        try Data([0x60, 0x70]).write(to: staging2b)
        let res2b = try manager.saveAudioFile(from: staging2b, title: "Weekly Review", sourceTag: "internal", date: fixedDate)
        #expect(res2b.fileName == "20261208_1130_Weekly_Review_internal_v2.m4a")

        // Create noise files that scanRecordings() MUST ignore
        try Data([0x01]).write(to: customFolder.appendingPathComponent(".hidden.m4a"))
        try Data([0x01]).write(to: customFolder.appendingPathComponent("._appledouble.m4a"))
        try Data([0x01]).write(to: customFolder.appendingPathComponent("incomplete.m4a.tmp"))
        try Data([0x01]).write(to: customFolder.appendingPathComponent("partial.m4a.part"))
        try Data().write(to: customFolder.appendingPathComponent("empty.m4a"))

        let scanned = try manager.scanRecordings()
        #expect(scanned.count == 2)
        #expect(resolver.activeAccessCount == 0)

        // 3. Simulate revoked bookmark -> Audio-Preservation Invariant falls back to appDocuments without data loss
        resolver.failResolve = true
        let staging3 = stagingDir.appendingPathComponent("critical_recording.m4a")
        let criticalBytes = Data("CRITICAL-MEETING-AUDIO".utf8)
        try criticalBytes.write(to: staging3)

        let res3 = try manager.saveAudioFile(from: staging3, title: "Important Call", sourceTag: "external", date: fixedDate)
        #expect(res3.usedFallbackToAppDocuments == true)
        #expect(res3.warningMessage != nil)
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(res3.warningMessage ?? ""))
        #expect(res3.finalURL.path.hasPrefix(appDocs.path))
        #expect(try Data(contentsOf: res3.finalURL) == criticalBytes)
        #expect(!FileManager.default.fileExists(atPath: staging3.path))
    }

    @Test("AudioStorageManager preserves all 10 files under concurrent saveAudioFile calls with unique _vN names")
    func concurrentSaveAudioFilePreservesAllFiles() async throws {
        let suiteName = "mmp-kit-concurrent-storage-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempRoot = try makeTempDirectory(prefix: "mmp-kit-concurrent-root")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let appDocs = tempRoot.appendingPathComponent("AppDocuments/Recordings", isDirectory: true)
        let stagingDir = tempRoot.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let manager = AudioStorageManager(appDocumentsRootURL: appDocs, userDefaults: defaults)

        var comps = DateComponents()
        comps.year = 2026
        comps.month = 12
        comps.day = 8
        comps.hour = 3
        comps.minute = 30
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        let fixedDate = Calendar(identifier: .gregorian).date(from: comps)!

        var stagingFiles: [(Int, URL, Data)] = []
        for idx in 0..<10 {
            let fileURL = stagingDir.appendingPathComponent("staging_\(idx).m4a")
            let payload = Data("AUDIO-PAYLOAD-\(idx)-\(UUID().uuidString)".utf8)
            try payload.write(to: fileURL)
            stagingFiles.append((idx, fileURL, payload))
        }

        let results = try await withThrowingTaskGroup(of: SavedAudioArchiveResult.self) { group in
            for (_, fileURL, _) in stagingFiles {
                group.addTask {
                    try manager.saveAudioFile(
                        from: fileURL,
                        title: "Concurrent Sync",
                        sourceTag: "external",
                        date: fixedDate
                    )
                }
            }
            var collected: [SavedAudioArchiveResult] = []
            for try await result in group {
                collected.append(result)
            }
            return collected
        }

        #expect(results.count == 10)
        let uniqueNames = Set(results.map(\.fileName))
        #expect(uniqueNames.count == 10)
        for result in results {
            #expect(FileManager.default.fileExists(atPath: result.finalURL.path))
        }
        let scanned = try manager.scanRecordings()
        #expect(scanned.count == 10)
    }

    @Test("AudioStorageManager scanRecordings computes clean relativePath across symlinked /tmp root")
    func scanRecordingsResolvesSymlinkedRelativePath() throws {
        let suiteName = "mmp-kit-symlink-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let realRoot = try makeTempDirectory(prefix: "mmp-kit-real-root")
        defer { try? FileManager.default.removeItem(at: realRoot) }

        let symlinkURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-kit-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: realRoot)
        defer { try? FileManager.default.removeItem(at: symlinkURL) }

        let stagingDir = realRoot.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let stagingFile = stagingDir.appendingPathComponent("sample.m4a")
        try Data("SYMLINK-AUDIO".utf8).write(to: stagingFile)

        let docsViaSymlink = symlinkURL.appendingPathComponent("Recordings", isDirectory: true)
        let manager = AudioStorageManager(appDocumentsRootURL: docsViaSymlink, userDefaults: defaults)
        let saved = try manager.saveAudioFile(from: stagingFile, title: "Symlink Test", sourceTag: "external")

        let scanned = try manager.scanRecordings()
        #expect(scanned.count == 1)
        #expect(scanned[0].relativePath == saved.relativeSubpath)
        #expect(!scanned[0].relativePath.hasPrefix("/"))
        #expect(!scanned[0].relativePath.contains("private/"))
    }

    @Test("GeminiAudioTranscriber rejects truncated or malformed JSON instead of emitting raw JSON as transcript")
    func geminiAudioRejectsMalformedJSON() async throws {
        let tempDir = try makeTempDirectory(prefix: "mmp-kit-gemini-malformed")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = tempDir.appendingPathComponent("meeting.m4a")
        try Data(repeating: 0x42, count: 32).write(to: audioURL)

        let endpoint = ResolvedAIEndpoint(
            provider: .gemini,
            baseURL: URL(string: "https://generativelanguage.googleapis.com")!,
            model: "gemini-2.5-flash",
            apiKey: "AIzaMockGeminiKey987654"
        )

        let malformedTransport = MockHTTPTransport { req, _ in
            let obj: [String: Any] = [
                "candidates": [
                    [
                        "content": [
                            "parts": [
                                ["text": "{\"language\":\"zh-TW\",\"segments\":[{\"start\":\"00:00:01\""]
                            ]
                        ]
                    ]
                ]
            ]
            return (try JSONSerialization.data(withJSONObject: obj), makeHTTPResponse(url: req.url!, statusCode: 200))
        }

        let transcriber = GeminiAudioTranscriber(transport: malformedTransport)
        do {
            _ = try await transcriber.transcribe(audioFileURL: audioURL, endpoint: endpoint, language: "zh-TW")
            Issue.record("Expected providerBadResponse when Gemini returns truncated JSON")
        } catch let error as AppStoreError {
            if case .providerBadResponse = error {
                // expected
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("HTTPUtilities.extractJSONObjectString strips code fence and trailing commentary containing braces")
    func extractJSONObjectStripsTrailingCommentary() {
        let raw = """
        ```json
        {
          "ok": true,
          "summary": "測試"
        }
        ```
        以上為分析結果 {附加說明: 非 JSON}
        """
        let extracted = HTTPUtilities.extractJSONObjectString(from: raw)
        let data = extracted.data(using: .utf8)!
        let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect((parsed?["ok"] as? Bool) == true)
        #expect((parsed?["summary"] as? String) == "測試")
    }

    @Test("TraditionalChineseNormalizer handles 重點係/係唔係/联系/详见/谢谢 and preserves adjacent URL")
    func traditionalChineseNormalizerPrecisionRegressions() {
        let cantonesePhrase = "我哋嘅重點係討論呢個問題，係唔係應該立即處理？"
        let normalizedCantonese = TraditionalChineseNormalizer.normalize(cantonesePhrase)
        #expect(normalizedCantonese == "我們的重點是討論這個問題，是不是應該立即處理？")
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(normalizedCantonese))

        let contactInput = "请保持联系并检查账号设置。"
        let normalizedContact = TraditionalChineseNormalizer.normalize(contactInput)
        #expect(normalizedContact.contains("聯繫"))
        #expect(normalizedContact.contains("檢查"))
        #expect(normalizedContact.contains("帳號"))
        #expect(normalizedContact.contains("設定"))

        let urlAdjacent = "详见https://example.com/doc，谢谢。"
        let normalizedURLAdjacent = TraditionalChineseNormalizer.normalize(urlAdjacent)
        #expect(normalizedURLAdjacent == "詳見https://example.com/doc，謝謝。")
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(normalizedURLAdjacent))
    }

    @Test("AudioStorageManager deduplicates identical SHA-256 audio saves and deletes files cleanly")
    func storageManagerSha256DedupeAndDelete() throws {
        let suiteName = "mmp-kit-dedupe-delete-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempRoot = try makeTempDirectory(prefix: "mmp-kit-dedupe-root")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let appDocs = tempRoot.appendingPathComponent("AppDocuments/Recordings", isDirectory: true)
        let stagingDir = tempRoot.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let manager = AudioStorageManager(appDocumentsRootURL: appDocs, userDefaults: defaults)

        var comps = DateComponents()
        comps.year = 2026
        comps.month = 12
        comps.day = 11
        comps.hour = 9
        comps.minute = 26
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        let fixedDate = Calendar(identifier: .gregorian).date(from: comps)!

        let identicalBytes = Data("IDENTICAL-TEAMS-MEETING-PAYLOAD-20261211".utf8)
        let stagingA = stagingDir.appendingPathComponent("takeA.m4a")
        let stagingB = stagingDir.appendingPathComponent("takeB.m4a")
        let stagingDistinct = stagingDir.appendingPathComponent("takeC.m4a")
        try identicalBytes.write(to: stagingA)
        try identicalBytes.write(to: stagingB)
        try Data("DISTINCT-MEETING-PAYLOAD".utf8).write(to: stagingDistinct)

        let savedA = try manager.saveAudioFile(from: stagingA, title: "Teams", sourceTag: "external", date: fixedDate)
        let savedB = try manager.saveAudioFile(from: stagingB, title: "Teams", sourceTag: "external", date: fixedDate)
        let savedDistinct = try manager.saveAudioFile(from: stagingDistinct, title: "Teams", sourceTag: "external", date: fixedDate)

        // Identical SHA-256 reuses existing file rather than creating _v2
        #expect(savedA.fileName == savedB.fileName)
        #expect(savedA.finalURL.standardizedFileURL == savedB.finalURL.standardizedFileURL)
        #expect(!FileManager.default.fileExists(atPath: stagingB.path))
        // Distinct bytes still get _v2
        #expect(savedDistinct.fileName.contains("_v2.m4a"))
        #expect(try manager.scanRecordings().count == 2)

        // Delete removes the stored audio cleanly
        try manager.deleteAudioFile(at: savedA.finalURL)
        #expect(!FileManager.default.fileExists(atPath: savedA.finalURL.path))
        #expect(try manager.scanRecordings().count == 1)
    }

}

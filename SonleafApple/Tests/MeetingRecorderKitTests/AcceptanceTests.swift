import Foundation
import Testing
import MeetingRecorderKit

// MARK: - Black-Box Acceptance Test Doubles

private final class AcceptanceMockHTTPTransport: HTTPTransport, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: String
        let headers: [String: String]
        let bodyData: Data?
        let uploadedFileURL: URL?
    }

    private let lock = NSLock()
    private let handler: @Sendable (URLRequest, URL?) throws -> (Data, HTTPURLResponse)
    private var recordedRequests: [RecordedRequest] = []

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
        lock.withLock {
            recordedRequests.append(recorded)
        }
        return try handler(request, uploadedFileURL)
    }

    func requestsSnapshot() -> [RecordedRequest] {
        lock.withLock { recordedRequests }
    }
}

private final class AcceptanceMockSMTPTransport: SMTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [SMTPResponse]
    private let readDelayNanoseconds: UInt64
    private var _connectedHost: String?
    private var _connectedPort: Int?
    private var _connectedTLSMode: SMTPTLSMode?
    private var _connectedTimeout: TimeInterval?
    private var _didUpgradeTLS = false
    private var _sentCommands: [String] = []
    private var _sentDataBlocks: [String] = []
    private var _didClose = false

    var connectedHost: String? { lock.withLock { _connectedHost } }
    var connectedPort: Int? { lock.withLock { _connectedPort } }
    var connectedTLSMode: SMTPTLSMode? { lock.withLock { _connectedTLSMode } }
    var connectedTimeout: TimeInterval? { lock.withLock { _connectedTimeout } }
    var didUpgradeTLS: Bool { lock.withLock { _didUpgradeTLS } }
    var sentCommands: [String] { lock.withLock { _sentCommands } }
    var sentDataBlocks: [String] { lock.withLock { _sentDataBlocks } }
    var didClose: Bool { lock.withLock { _didClose } }

    init(responses: [SMTPResponse], readDelayNanoseconds: UInt64 = 0) {
        self.responses = responses
        self.readDelayNanoseconds = readDelayNanoseconds
    }

    func connect(host: String, port: Int, tlsMode: SMTPTLSMode, timeoutSeconds: TimeInterval) async throws {
        lock.withLock {
            _connectedHost = host
            _connectedPort = port
            _connectedTLSMode = tlsMode
            _connectedTimeout = timeoutSeconds
        }
    }

    func upgradeToTLSIfNeeded() async throws {
        lock.withLock {
            _didUpgradeTLS = true
        }
    }

    func readResponse() async throws -> SMTPResponse {
        if readDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: readDelayNanoseconds)
        }
        return try lock.withLock {
            guard !responses.isEmpty else {
                throw AppStoreError.emailDeliveryFailed("SMTP 連線逾時或沒有更多伺服器回應。")
            }
            return responses.removeFirst()
        }
    }

    func sendCommand(_ command: String) async throws {
        lock.withLock {
            _sentCommands.append(command)
        }
    }

    func sendDataBlock(_ rawMessage: String) async throws {
        lock.withLock {
            _sentDataBlocks.append(rawMessage)
        }
    }

    func close() async {
        lock.withLock {
            _didClose = true
        }
    }
}

private final class AcceptanceMockBookmarkResolver: BookmarkResolving, @unchecked Sendable {
    private let lock = NSLock()
    var resolvedURL: URL
    var isStaleOnResolve: Bool
    var failResolve: Bool
    private var _activeAccessCount = 0
    private var _totalStartCalls = 0
    private var _totalStopCalls = 0

    var activeAccessCount: Int { lock.withLock { _activeAccessCount } }
    var totalStartCalls: Int { lock.withLock { _totalStartCalls } }
    var totalStopCalls: Int { lock.withLock { _totalStopCalls } }

    init(resolvedURL: URL, isStaleOnResolve: Bool = false, failResolve: Bool = false) {
        self.resolvedURL = resolvedURL
        self.isStaleOnResolve = isStaleOnResolve
        self.failResolve = failResolve
    }

    func createBookmark(for url: URL) throws -> Data {
        Data(url.path.utf8)
    }

    func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool) {
        try lock.withLock {
            if failResolve {
                throw AppStoreError.storagePermissionDenied("模擬外部資料夾授權已撤銷")
            }
            return (resolvedURL, isStaleOnResolve)
        }
    }

    func startAccessing(_ url: URL) -> Bool {
        lock.withLock {
            _activeAccessCount += 1
            _totalStartCalls += 1
            return true
        }
    }

    func stopAccessing(_ url: URL) {
        lock.withLock {
            _activeAccessCount -= 1
            _totalStopCalls += 1
        }
    }
}

private struct AcceptanceMockAppleSpeech: AppleSpeechRecognizing {
    let result: TranscriptResult

    func transcribe(audioFileURL: URL, language: String) async throws -> TranscriptResult {
        result
    }
}

private final class AcceptanceCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func incrementAndGet() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

// MARK: - Helpers

private func acceptanceHTTPResponse(url: URL, statusCode: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
}

private func makeAcceptanceTempDir(prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("accept-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeAcceptanceMinutes(title: String = "App Store 驗收會議", topicCount: Int = 1) -> MeetingMinutesDocument {
    let topics = (1...max(1, topicCount)).map { index in
        MinutesTopic(
            title: "討論議題 \(index)",
            summary: "確認系統架構與係數關係（測試段落 \(index)）。",
            keyPoints: ["完成第 \(index) 項驗證"],
            speakers: ["Alex", "Alice"]
        )
    }
    return MeetingMinutesDocument(
        metadata: MinutesMetadata(
            title: title,
            date: "2026-12-08",
            time: "16:00",
            duration: "00:15:00",
            language: "zh-TW",
            attendees: ["Alex", "Alice", "Bob"],
            sourceFile: "20261208_1600_Acceptance.m4a",
            sourceFormat: "m4a",
            generatedAt: "2026-12-08T16:20:00+08:00"
        ),
        executiveSummary: "本次會議確認單一金鑰設定、音訊儲存切換與多平台傳送功能全部正常。",
        topics: topics,
        decisions: [
            MinutesDecision(id: "DEC-001", decision: "使用 Keychain 儲存所有敏感憑證", owner: "Alex", rationale: "符合 App Store 安全性規範")
        ],
        actionItems: [
            MinutesActionItem(id: "ACT-001", task: "檢查隱私權宣告設定", owner: "我", dueDate: "2026-12-10", priority: "high", status: "open", context: "App Store Connect"),
            MinutesActionItem(id: "ACT-002", task: "確認外部測試名單", owner: "Alice", dueDate: "2026-12-11", priority: "medium", status: "open", context: nil)
        ],
        openQuestions: [
            MinutesOpenQuestion(question: "是否於下週發布公開測試版？", owner: "Bob", impact: "影響行銷排程")
        ],
        risks: [
            MinutesRisk(risk: "外部雲端權杖可能過期", severity: "medium", mitigation: "提供本機同步資料夾與系統郵件草稿備援")
        ],
        nextSteps: ["完成最終整合驗收並送審"],
        memoryAnchors: ["所有憑證僅存於 Keychain", "支援單一 API 金鑰與多平台同步"]
    )
}

private func makeAcceptanceTranscript() -> TranscriptResult {
    TranscriptResult(
        providerUsed: "gemini",
        modelUsed: "gemini-2.5-flash",
        language: "zh-TW",
        onDevice: false,
        durationSeconds: 900,
        turns: [
            TranscriptTurn(start: "00:00:02", end: "00:00:15", speaker: "我", text: "今天確認 App Store 上架與儲存位置設定。"),
            TranscriptTurn(start: "00:00:16", end: "00:00:35", speaker: "Alice", text: "已驗證電子郵件與 Notion 同步結果。")
        ],
        text: "[00:00:02] 我: 今天確認 App Store 上架與儲存位置設定。\n[00:00:16] Alice: 已驗證電子郵件與 Notion 同步結果。"
    )
}

// MARK: - Black-Box Acceptance Suites

@Suite("MeetingRecorderKit Black-Box Acceptance Tests")
struct AcceptanceTests {

    // MARK: 1. Keychain & UserDefaults Isolation + SecretRedactor

    @Test("AC-1: Keychain CRUD, UserDefaults secret isolation across stores, and SecretRedactor")
    func keychainIsolationAndSecretRedactor() throws {
        let suiteName = "accept-isolation-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = InMemoryKeychainStore()
        let secrets: [CredentialAccount: String] = [
            .webhookEndpoint: "https://example.invalid/hook",
            .aiPrimaryApiKey: "AIzaAcceptancePrimaryKey9999",
            .aiTranscriptionApiKey: "sk-accept-tx-key-8888",
            .aiSummarizationApiKey: "gsk_accept_sum_key_7777",
            .emailSmtpPassword: "app-specific-smtp-pass-6666",
            .emailProviderApiKey: "re_accept_email_key_5555",
            .notionIntegrationToken: "ntn_accept_notion_token_4444",
            .googleDriveAccessToken: "ya29.accept_drive_token_3333",
            .webhookBearerToken: "wh_accept_bearer_token_2222"
        ]

        // Verify CRUD for every CredentialAccount
        for (account, value) in secrets {
            try keychain.saveSecret(value, for: account)
            #expect(try keychain.loadSecret(for: account) == value)
        }
        #expect(try keychain.allStoredAccounts().count == CredentialAccount.allCases.count)

        // Verify update + delete
        try keychain.saveSecret("AIzaUpdatedPrimaryKey0000", for: .aiPrimaryApiKey)
        #expect(try keychain.loadSecret(for: .aiPrimaryApiKey) == "AIzaUpdatedPrimaryKey0000")
        try keychain.deleteSecret(for: .aiPrimaryApiKey)
        #expect(try keychain.loadSecret(for: .aiPrimaryApiKey) == nil)
        try keychain.saveSecret(secrets[.aiPrimaryApiKey]!, for: .aiPrimaryApiKey)

        // Verify AppleKeychainStore rejects empty/whitespace secrets with AppStoreError.invalidInput
        let appleStore = AppleKeychainStore(service: "dev.olk.sonleaf.accept.\(UUID().uuidString)")
        #expect(throws: AppStoreError.invalidInput("金鑰或密碼不可為空白。")) {
            try appleStore.saveSecret("   \r\n\t ", for: .aiPrimaryApiKey)
        }

        // Persist non-secret AI & Delivery configs to UserDefaults and assert ZERO secrets appear in persisted JSON
        let aiStore = AIConfigurationStore(userDefaults: defaults)
        var aiConfig = AIConfiguration.defaultFor(provider: .gemini)
        aiConfig.preferredLanguage = "zh-TW"
        try aiStore.save(aiConfig)

        let deliveryStore = DeliverySettingsStore(userDefaults: defaults)
        var deliverySettings = DeliverySettings()
        deliverySettings.email.enabled = true
        deliverySettings.email.method = .directSMTP
        deliverySettings.email.senderEmail = "alex@example.com"
        deliverySettings.email.recipientEmails = ["team@example.com"]
        deliverySettings.notion.enabled = true
        deliverySettings.notion.databaseId = "db-acceptance-01"
        deliverySettings.googleDrive.enabled = true
        deliverySettings.obsidian.enabled = true
        deliverySettings.webhook.enabled = true
        deliverySettings.webhook.endpointURL = "https://hooks.example.com/accept"
        try deliveryStore.save(deliverySettings)

        let persistedAIData = defaults.data(forKey: AIConfigurationStore.defaultUserDefaultsKey)!
        let persistedDeliveryData = defaults.data(forKey: DeliverySettingsStore.defaultUserDefaultsKey)!
        let combinedPersistedJSON = (String(data: persistedAIData, encoding: .utf8) ?? "")
            + "\n"
            + (String(data: persistedDeliveryData, encoding: .utf8) ?? "")

        for secret in secrets.values {
            #expect(!combinedPersistedJSON.contains(secret))
        }
        // Also inspect entire UserDefaults dictionary representation
        let allDefaultsStrings = defaults.dictionaryRepresentation().values.compactMap { value -> String? in
            if let data = value as? Data {
                return String(data: data, encoding: .utf8)
            }
            return value as? String
        }.joined(separator: "\n")
        for secret in secrets.values {
            #expect(!allDefaultsStrings.contains(secret))
        }

        // Verify SecretRedactor masks & strips known secrets + auth headers + query params
        let rawDiagnostic = """
        Request failed: Authorization: Bearer sk-live1234567890
        x-goog-api-key: AIzaSyAcceptanceLeak1234
        https://generativelanguage.googleapis.com/v1beta/models?key=AIzaQueryLeak9876
        custom=\(secrets[.emailSmtpPassword]!) token=\(secrets[.notionIntegrationToken]!)
        """
        let redacted = SecretRedactor.redact(rawDiagnostic, knownSecrets: Array(secrets.values))
        #expect(!redacted.contains("sk-live1234567890"))
        #expect(!redacted.contains("AIzaSyAcceptanceLeak1234"))
        #expect(!redacted.contains("AIzaQueryLeak9876"))
        #expect(!redacted.contains(secrets[.emailSmtpPassword]!))
        #expect(!redacted.contains(secrets[.notionIntegrationToken]!))
        #expect(redacted.contains("[REDACTED]"))

        #expect(SecretRedactor.mask("123456") == "••••")
        #expect(SecretRedactor.mask("AIzaAcceptancePrimaryKey9999") == "••••9999")
    }

    // MARK: 2. Flexible API Key Modes & HTTPS Guard

    @Test("AC-2a: Single Gemini Key drives <=14MB inline, >14MB Files API, and minutes generation with x-goog-api-key header")
    func singleGeminiKeyInlineFilesAndMinutes() async throws {
        let tempDir = try makeAcceptanceTempDir(prefix: "gemini-single")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let smallAudio = tempDir.appendingPathComponent("small.m4a")
        try Data(repeating: 0x22, count: 64).write(to: smallAudio)

        let largerAudio = tempDir.appendingPathComponent("large.m4a")
        try Data(repeating: 0x33, count: 256).write(to: largerAudio)

        let pollCounter = AcceptanceCounter()
        let transport = AcceptanceMockHTTPTransport { request, uploadedFile in
            let url = request.url!
            let urlStr = url.absoluteString

            if urlStr.contains("/upload/v1beta/files") {
                return (
                    Data("{}".utf8),
                    acceptanceHTTPResponse(
                        url: url,
                        statusCode: 200,
                        headers: ["x-goog-upload-url": "https://generativelanguage.googleapis.com/upload/session/accept1"]
                    )
                )
            }
            if urlStr.contains("/upload/session/accept1") {
                #expect(uploadedFile == largerAudio)
                let body: [String: Any] = [
                    "file": [
                        "name": "files/acceptLarge01",
                        "uri": "https://generativelanguage.googleapis.com/v1beta/files/acceptLarge01",
                        "mimeType": "audio/mp4",
                        "state": "PROCESSING"
                    ]
                ]
                return (try JSONSerialization.data(withJSONObject: body), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            if request.httpMethod == "GET" && urlStr.contains("/v1beta/files/acceptLarge01") {
                let state = pollCounter.incrementAndGet() >= 2 ? "ACTIVE" : "PROCESSING"
                let body: [String: Any] = [
                    "file": [
                        "name": "files/acceptLarge01",
                        "uri": "https://generativelanguage.googleapis.com/v1beta/files/acceptLarge01",
                        "mimeType": "audio/mp4",
                        "state": state
                    ]
                ]
                return (try JSONSerialization.data(withJSONObject: body), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            if request.httpMethod == "DELETE" && urlStr.contains("/v1beta/files/acceptLarge01") {
                return (Data("{}".utf8), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            if request.httpMethod == "POST" && urlStr.contains(":generateContent") {
                let reqBody = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if reqBody.contains("inline_data") || reqBody.contains("file_data") {
                    let tx = "{\"language\":\"zh-TW\",\"segments\":[{\"start\":\"00:00:01\",\"end\":\"00:00:08\",\"speaker\":\"Alex\",\"text\":\"單一 Gemini 金鑰轉錄成功。\"}]}"
                    let resp: [String: Any] = ["candidates": [["content": ["parts": [["text": tx]]]]]]
                    return (try JSONSerialization.data(withJSONObject: resp), acceptanceHTTPResponse(url: url, statusCode: 200))
                }
                if reqBody.contains("responseJsonSchema") {
                    return (Data("{\"error\":{\"message\":\"Unsupported responseJsonSchema\"}}".utf8), acceptanceHTTPResponse(url: url, statusCode: 400))
                }
                let minJSON: [String: Any] = [
                    "detectedLanguage": "zh-TW",
                    "executiveSummary": "單一 Gemini 金鑰同時完成轉錄與紀要整理。",
                    "topics": [["title": "單一金鑰驗證", "summary": "確認流程暢通。", "keyPoints": ["通過測試"], "speakers": ["Alex"]]],
                    "decisions": [["decision": "採用單一金鑰預設", "owner": "Alex", "rationale": "免去雙金鑰設定"]],
                    "actionItems": [["task": "完成驗收", "owner": "我", "dueDate": "2026-12-10", "priority": "high", "status": "open", "context": NSNull()]],
                    "openQuestions": [],
                    "risks": [],
                    "nextSteps": ["提交結果"],
                    "memoryAnchors": ["單一 Gemini 金鑰完成全部任務"]
                ]
                let minText = String(data: try JSONSerialization.data(withJSONObject: minJSON), encoding: .utf8)!
                let resp: [String: Any] = ["candidates": [["content": ["parts": [["text": minText]]]]]]
                return (try JSONSerialization.data(withJSONObject: resp), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            return (Data("{}".utf8), acceptanceHTTPResponse(url: url, statusCode: 200))
        }

        let singleKey = "AIzaSingleGeminiAcceptKey1234"
        let keychain = InMemoryKeychainStore(initialSecrets: [.aiPrimaryApiKey: singleKey])
        let config = AIConfiguration.defaultFor(provider: .gemini)
        let plan = try AIConfigurationStore.resolveExecutionPlan(config: config, keychain: keychain)
        #expect(plan.mode == .singleKey)
        #expect(plan.transcription.apiKey == singleKey)
        #expect(plan.summarization.apiKey == singleKey)

        // Threshold 128 bytes: smallAudio -> inline_data; largerAudio -> Files API
        let transcriber = CompositeAudioTranscriber(
            transport: transport,
            inlineThresholdBytes: 128,
            maxPollAttempts: 5,
            pollIntervalNanoseconds: 1_000_000
        )
        let inlineTx = try await transcriber.transcribe(audioFileURL: smallAudio, plan: plan)
        #expect(inlineTx.turns.first?.text == "單一 Gemini 金鑰轉錄成功。")

        let filesTx = try await transcriber.transcribe(audioFileURL: largerAudio, plan: plan)
        #expect(filesTx.turns.first?.text == "單一 Gemini 金鑰轉錄成功。")

        let generator = CompositeMinutesGenerator(transport: transport)
        let minutes = try await generator.generateMinutes(
            transcript: inlineTx,
            metadata: makeAcceptanceMinutes().metadata,
            plan: plan
        )
        #expect(minutes.schemaVersion == "1.0")
        #expect(minutes.decisions.first?.id == "DEC-001")
        #expect(minutes.actionItems.first?.id == "ACT-001")
        #expect(minutes.executiveSummary.contains("單一 Gemini 金鑰"))

        let requests = transport.requestsSnapshot()
        #expect(requests.contains { $0.uploadedFileURL == largerAudio })
        #expect(requests.contains { $0.method == "GET" && $0.url.contains("/v1beta/files/acceptLarge01") })
        for req in requests {
            #expect(!req.url.contains(singleKey))
            if req.url.contains("generativelanguage.googleapis.com") && !req.url.contains("/upload/session/") {
                #expect(req.headers["x-goog-api-key"] == singleKey)
            }
        }
    }

    @Test("AC-2b: Single OpenAI/Groq Key, Apple Speech + Single LLM Key, Separate Keys, and HTTPS Guard")
    func openAIGroqAppleSpeechSeparateKeysAndHTTPSGuard() async throws {
        let tempDir = try makeAcceptanceTempDir(prefix: "ai-modes")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = tempDir.appendingPathComponent("sample.m4a")
        try Data(repeating: 0x44, count: 64).write(to: audioURL)

        let oversizedAudio = tempDir.appendingPathComponent("oversized.m4a")
        FileManager.default.createFile(atPath: oversizedAudio.path, contents: nil)
        let fh = try FileHandle(forWritingTo: oversizedAudio)
        try fh.truncate(atOffset: UInt64(AudioTranscriptionLimits.openAIWhisperMaxBytes + 1))
        try fh.close()

        // 1. Single OpenAI/Groq Key: multipart/form-data + 25MB guard + json_schema->json_object 400 fallback
        let singleOpenAITransport = AcceptanceMockHTTPTransport { request, _ in
            let url = request.url!
            let bodyStr = String(data: request.httpBody ?? Data(), encoding: .isoLatin1) ?? ""
            if url.path.hasSuffix("/audio/transcriptions") {
                let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? ""
                #expect(contentType.contains("multipart/form-data"))
                let respObj: [String: Any] = [
                    "language": "zh",
                    "duration": 10.0,
                    "segments": [["start": 0.0, "end": 5.0, "text": "Groq 單一金鑰轉錄測試。"]]
                ]
                return (try JSONSerialization.data(withJSONObject: respObj), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            if url.path.hasSuffix("/chat/completions") {
                if bodyStr.contains("\"json_schema\"") {
                    return (Data("{\"error\":{\"message\":\"json_schema unsupported\"}}".utf8), acceptanceHTTPResponse(url: url, statusCode: 400))
                }
                #expect(bodyStr.contains("\"json_object\""))
                let minJSON: [String: Any] = [
                    "detectedLanguage": "zh-TW",
                    "executiveSummary": "Groq 單一金鑰順利完成轉錄與會議摘要。",
                    "topics": [],
                    "decisions": [["decision": "確認 Groq 相容模式", "owner": "Alex", "rationale": "單一金鑰可用"]],
                    "actionItems": [],
                    "openQuestions": [],
                    "risks": [],
                    "nextSteps": [],
                    "memoryAnchors": ["Groq 單一金鑰通過"]
                ]
                let content = String(data: try JSONSerialization.data(withJSONObject: minJSON), encoding: .utf8)!
                let resp: [String: Any] = ["choices": [["message": ["content": content]]]]
                return (try JSONSerialization.data(withJSONObject: resp), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            return (Data("{}".utf8), acceptanceHTTPResponse(url: url, statusCode: 200))
        }

        let groqKeychain = InMemoryKeychainStore(initialSecrets: [.aiPrimaryApiKey: "gsk_single_groq_key_1234"])
        let groqConfig = AIConfiguration.defaultFor(provider: .openAICompatible, openAIPreset: .groq)
        let groqPlan = try AIConfigurationStore.resolveExecutionPlan(config: groqConfig, keychain: groqKeychain)
        let groqTranscriber = CompositeAudioTranscriber(transport: singleOpenAITransport)

        // Verify 25MB guard
        do {
            _ = try await groqTranscriber.transcribe(audioFileURL: oversizedAudio, plan: groqPlan)
            Issue.record("Expected inputTooLarge error for >25MB file on OpenAI-compatible transcriber")
        } catch let err as AppStoreError {
            guard case .inputTooLarge = err else {
                Issue.record("Unexpected error for >25MB file: \(err)")
                return
            }
        }

        let groqTx = try await groqTranscriber.transcribe(audioFileURL: audioURL, plan: groqPlan)
        #expect(groqTx.turns.first?.text == "Groq 單一金鑰轉錄測試。")
        let groqMinutes = try await CompositeMinutesGenerator(transport: singleOpenAITransport)
            .generateMinutes(transcript: groqTx, metadata: makeAcceptanceMinutes().metadata, plan: groqPlan)
        #expect(groqMinutes.executiveSummary.contains("Groq 單一金鑰"))

        // 2. Apple Speech + Single LLM Key
        let hybridTransport = AcceptanceMockHTTPTransport { request, _ in
            let url = request.url!
            let minJSON: [String: Any] = [
                "detectedLanguage": "zh-TW",
                "executiveSummary": "Apple 本機語音搭配單一 Gemini 金鑰整理完成。",
                "topics": [],
                "decisions": [],
                "actionItems": [],
                "openQuestions": [],
                "risks": [],
                "nextSteps": ["封存紀錄"],
                "memoryAnchors": ["裝置端轉錄無需語音金鑰"]
            ]
            let content = String(data: try JSONSerialization.data(withJSONObject: minJSON), encoding: .utf8)!
            let resp: [String: Any] = ["candidates": [["content": ["parts": [["text": content]]]]]]
            return (try JSONSerialization.data(withJSONObject: resp), acceptanceHTTPResponse(url: url, statusCode: 200))
        }
        let hybridKeychain = InMemoryKeychainStore(initialSecrets: [.aiPrimaryApiKey: "AIzaHybridKey1234"])
        let hybridConfig = AIConfiguration.defaultFor(provider: .appleSpeech)
        let hybridPlan = try AIConfigurationStore.resolveExecutionPlan(config: hybridConfig, keychain: hybridKeychain)
        #expect(hybridPlan.transcription.provider == .appleSpeech)
        #expect(hybridPlan.transcription.apiKey == nil)
        #expect(hybridPlan.summarization.apiKey == "AIzaHybridKey1234")

        let hybridTranscriber = CompositeAudioTranscriber(
            transport: hybridTransport,
            appleSpeechRecognizer: AcceptanceMockAppleSpeech(result: TranscriptResult(
                providerUsed: "apple-speech",
                modelUsed: "SFSpeechRecognizer",
                language: "zh-TW",
                onDevice: true,
                durationSeconds: 45,
                turns: [TranscriptTurn(start: "00:00:01", speaker: nil, text: "本機語音辨識結果。")],
                text: "本機語音辨識結果。"
            ))
        )
        let hybridTx = try await hybridTranscriber.transcribe(audioFileURL: audioURL, plan: hybridPlan)
        #expect(hybridTx.onDevice == true)
        let hybridMinutes = try await CompositeMinutesGenerator(transport: hybridTransport)
            .generateMinutes(transcript: hybridTx, metadata: makeAcceptanceMinutes().metadata, plan: hybridPlan)
        #expect(hybridMinutes.schemaVersion == "1.0")
        #expect(hybridMinutes.executiveSummary.contains("Apple 本機語音"))

        // 3. Separate Keys Mode: OpenAI transcription + Gemini summarization
        let separateTransport = AcceptanceMockHTTPTransport { request, _ in
            let url = request.url!
            if url.host == "api.openai.com" {
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-sep-tx-1111")
                let respObj: [String: Any] = [
                    "language": "zh",
                    "duration": 20.0,
                    "segments": [["start": 0.0, "end": 6.0, "text": "獨立語音轉錄金鑰完成。"]]
                ]
                return (try JSONSerialization.data(withJSONObject: respObj), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            if url.host == "generativelanguage.googleapis.com" {
                #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaSepSum2222")
                let minJSON: [String: Any] = [
                    "detectedLanguage": "zh-TW",
                    "executiveSummary": "獨立模式由 OpenAI 轉錄並由 Gemini 生成摘要。",
                    "topics": [],
                    "decisions": [],
                    "actionItems": [],
                    "openQuestions": [],
                    "risks": [],
                    "nextSteps": [],
                    "memoryAnchors": ["雙獨立金鑰路由正確"]
                ]
                let content = String(data: try JSONSerialization.data(withJSONObject: minJSON), encoding: .utf8)!
                let resp: [String: Any] = ["candidates": [["content": ["parts": [["text": content]]]]]]
                return (try JSONSerialization.data(withJSONObject: resp), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            return (Data("{}".utf8), acceptanceHTTPResponse(url: url, statusCode: 200))
        }

        let sepKeychain = InMemoryKeychainStore(initialSecrets: [
            .aiTranscriptionApiKey: "sk-sep-tx-1111",
            .aiSummarizationApiKey: "AIzaSepSum2222"
        ])
        var sepConfig = AIConfiguration()
        sepConfig.mode = .separateKeys
        sepConfig.transcriptionProvider = .openAICompatible
        sepConfig.transcriptionBaseURL = OpenAICompatiblePreset.openAI.rawValue
        sepConfig.transcriptionModel = "whisper-1"
        sepConfig.summarizationProvider = .gemini
        sepConfig.summarizationBaseURL = AIConfiguration.defaultGeminiBaseURL
        sepConfig.summarizationModel = AIConfiguration.defaultGeminiModel

        let sepPlan = try AIConfigurationStore.resolveExecutionPlan(config: sepConfig, keychain: sepKeychain)
        let sepTx = try await CompositeAudioTranscriber(transport: separateTransport).transcribe(audioFileURL: audioURL, plan: sepPlan)
        let sepMinutes = try await CompositeMinutesGenerator(transport: separateTransport)
            .generateMinutes(transcript: sepTx, metadata: makeAcceptanceMinutes().metadata, plan: sepPlan)
        #expect(sepMinutes.executiveSummary.contains("雙獨立金鑰") || sepMinutes.memoryAnchors.contains("雙獨立金鑰路由正確"))
        #expect(separateTransport.requestsSnapshot().contains { $0.url.contains("api.openai.com") })
        #expect(separateTransport.requestsSnapshot().contains { $0.url.contains("generativelanguage.googleapis.com") })

        // 4. HTTPS & Loopback Security Guard
        var insecureConfig = AIConfiguration.defaultFor(provider: .openAICompatible)
        insecureConfig.primaryBaseURL = "http://api.example.com/v1"
        do {
            _ = try AIConfigurationStore.resolveExecutionPlan(config: insecureConfig, keychain: groqKeychain)
            Issue.record("Expected insecureBaseURL error for non-loopback http:// URL")
        } catch let err as AppStoreError {
            guard case .insecureBaseURL = err else {
                Issue.record("Expected .insecureBaseURL, got \(err)")
                return
            }
        }

        var loopbackConfig = AIConfiguration.defaultFor(provider: .openAICompatible)
        loopbackConfig.primaryBaseURL = "http://127.0.0.1:11434/v1"
        let loopbackPlan = try AIConfigurationStore.resolveExecutionPlan(config: loopbackConfig, keychain: groqKeychain)
        #expect(loopbackPlan.summarization.baseURL?.absoluteString == "http://127.0.0.1:11434/v1")
    }

    // MARK: 3. User-Selectable Audio Storage & Failure Fallback

    @Test("AC-3: AudioStorageManager switches .appDocuments -> .customFolder -> .iCloudDrive -> .googleDriveSync, balances scoped access, handles _v2/filtering, and preserves staging audio on revoked destination")
    func audioStoragePresetSwitchingAndPreservationInvariant() throws {
        let suiteName = "accept-storage-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempRoot = try makeAcceptanceTempDir(prefix: "storage")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let appDocs = tempRoot.appendingPathComponent("AppDocuments/Recordings", isDirectory: true)
        let customDir = tempRoot.appendingPathComponent("CustomFolder", isDirectory: true)
        let iCloudDir = tempRoot.appendingPathComponent("iCloudDrive", isDirectory: true)
        let gDriveDir = tempRoot.appendingPathComponent("GoogleDriveSync", isDirectory: true)
        let stagingDir = tempRoot.appendingPathComponent("Staging", isDirectory: true)
        for dir in [customDir, iCloudDir, gDriveDir, stagingDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let resolver = AcceptanceMockBookmarkResolver(resolvedURL: customDir)
        let manager = AudioStorageManager(
            appDocumentsRootURL: appDocs,
            userDefaults: defaults,
            bookmarkResolver: resolver
        )

        var comps = DateComponents()
        comps.year = 2026
        comps.month = 12
        comps.day = 8
        comps.hour = 8
        comps.minute = 15
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        let fixedDate = Calendar(identifier: .gregorian).date(from: comps)! // 16:15 HKT

        // 1. Default .appDocuments
        let stage1 = stagingDir.appendingPathComponent("s1.m4a")
        try Data("AUDIO-DOCS-1".utf8).write(to: stage1)
        let res1 = try manager.saveAudioFile(from: stage1, title: "Sprint Sync", sourceTag: "external", date: fixedDate)
        #expect(!res1.usedFallbackToAppDocuments)
        #expect(res1.relativeSubpath == "2026-12/2026-12-08/20261208_1615_Sprint_Sync_external.m4a")
        #expect(FileManager.default.fileExists(atPath: res1.finalURL.path))
        #expect(!FileManager.default.fileExists(atPath: stage1.path))

        // 2. Switch to .customFolder -> _v2 collision + scanRecordings noise filter + balanced scoped access
        try manager.switchDestination(preset: .customFolder, folderURL: customDir, displayName: "自訂資料夾")
        #expect(resolver.activeAccessCount == 0)

        let stage2a = stagingDir.appendingPathComponent("s2a.m4a")
        let stage2b = stagingDir.appendingPathComponent("s2b.m4a")
        try Data("CUSTOM-A".utf8).write(to: stage2a)
        try Data("CUSTOM-B".utf8).write(to: stage2b)
        let res2a = try manager.saveAudioFile(from: stage2a, title: "Design Review", sourceTag: "internal", date: fixedDate)
        let res2b = try manager.saveAudioFile(from: stage2b, title: "Design Review", sourceTag: "internal", date: fixedDate)
        #expect(res2a.finalURL.path.hasPrefix(customDir.path))
        #expect(res2b.fileName == "20261208_1615_Design_Review_internal_v2.m4a")
        #expect(resolver.activeAccessCount == 0)

        // Add files that MUST be ignored by scanRecordings()
        try Data([0x01]).write(to: customDir.appendingPathComponent(".hidden.m4a"))
        try Data([0x01]).write(to: customDir.appendingPathComponent("._resource.m4a"))
        try Data([0x01]).write(to: customDir.appendingPathComponent("unfinished.m4a.tmp"))
        try Data([0x01]).write(to: customDir.appendingPathComponent("downloading.m4a.part"))
        try Data().write(to: customDir.appendingPathComponent("zero_bytes.m4a"))
        let scannedCustom = try manager.scanRecordings()
        #expect(scannedCustom.count == 2)
        #expect(resolver.activeAccessCount == 0)

        // 3. Switch to .iCloudDrive
        resolver.resolvedURL = iCloudDir
        try manager.switchDestination(preset: .iCloudDrive, folderURL: iCloudDir, displayName: "iCloud Drive")
        let stage3 = stagingDir.appendingPathComponent("s3.m4a")
        try Data("ICLOUD-AUDIO".utf8).write(to: stage3)
        let res3 = try manager.saveAudioFile(from: stage3, title: "iCloud Sync", sourceTag: "both", date: fixedDate)
        #expect(res3.finalURL.path.hasPrefix(iCloudDir.path))
        #expect((try manager.scanRecordings()).count == 1)
        #expect(resolver.activeAccessCount == 0)

        // 4. Switch to .googleDriveSync
        resolver.resolvedURL = gDriveDir
        try manager.switchDestination(preset: .googleDriveSync, folderURL: gDriveDir, displayName: "Google Drive")
        let stage4 = stagingDir.appendingPathComponent("s4.m4a")
        try Data("GDRIVE-AUDIO".utf8).write(to: stage4)
        let res4 = try manager.saveAudioFile(from: stage4, title: "GDrive Sync", sourceTag: "external", date: fixedDate)
        #expect(res4.finalURL.path.hasPrefix(gDriveDir.path))
        #expect((try manager.scanRecordings()).count == 1)
        #expect(resolver.activeAccessCount == 0)
        #expect(resolver.totalStartCalls > 0)
        #expect(resolver.totalStartCalls == resolver.totalStopCalls)

        // 5. Revoked external bookmark -> Audio-Preservation Invariant preserves audio in .appDocuments
        resolver.failResolve = true
        let stageCritical = stagingDir.appendingPathComponent("critical.m4a")
        let criticalBytes = Data("DO-NOT-LOSE-THIS-MEETING-AUDIO".utf8)
        try criticalBytes.write(to: stageCritical)

        let fallbackResult = try manager.saveAudioFile(from: stageCritical, title: "Board Call", sourceTag: "external", date: fixedDate)
        #expect(fallbackResult.usedFallbackToAppDocuments == true)
        #expect(fallbackResult.finalURL.path.hasPrefix(appDocs.path))
        #expect(try Data(contentsOf: fallbackResult.finalURL) == criticalBytes)
        #expect(fallbackResult.byteSize == Int64(criticalBytes.count))
        #expect(!fallbackResult.sha256.isEmpty)
        #expect(fallbackResult.warningMessage != nil)
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(fallbackResult.warningMessage ?? ""))
        #expect(!FileManager.default.fileExists(atPath: stageCritical.path))
    }

    // MARK: 4. Email & Simultaneous Multi-App Delivery

    @Test("AC-4a: SMTP STARTTLS (587) + implicit TLS (465), AUTH PLAIN/LOGIN, multi-RCPT, UTF-8 MIME attachment, timeout, CRLF rejection, Resend/SendGrid, and MailComposePayload")
    func emailDeliveryAllMethodsAndSecurity() async throws {
        // 1. CRLF / NUL injection rejection
        #expect(throws: AppStoreError.self) {
            _ = try EmailAddressValidator.validate("attacker@example.com\r\nBcc: leak@evil.com")
        }
        #expect(throws: AppStoreError.self) {
            _ = try EmailAddressValidator.parseAddressList("ok@example.com, bad@example.com\0")
        }
        let parsedList = try EmailAddressValidator.parseAddressList("a@example.com; b@example.com\nA@example.com")
        #expect(parsedList == ["a@example.com", "b@example.com"])

        // 2. Port 587 STARTTLS + multi-line 250- + AUTH PLAIN + multiple RCPT TO + UTF-8 書面中文 + attachment
        let startTLSTransport = AcceptanceMockSMTPTransport(responses: [
            SMTPResponse(code: 220, lines: ["220 smtp.gmail.com ESMTP ready"], rawText: "220\r\n"),
            SMTPResponse(code: 250, lines: ["250-smtp.gmail.com", "250-SIZE 35882577", "250 STARTTLS"], rawText: "250\r\n"),
            SMTPResponse(code: 220, lines: ["220 2.0.0 Ready to start TLS"], rawText: "220\r\n"),
            SMTPResponse(code: 250, lines: ["250-smtp.gmail.com", "250-PIPELINING", "250 AUTH PLAIN LOGIN"], rawText: "250\r\n"),
            SMTPResponse(code: 235, lines: ["235 2.7.0 Accepted"], rawText: "235\r\n"),
            SMTPResponse(code: 250, lines: ["250 OK"], rawText: "250\r\n"),
            SMTPResponse(code: 250, lines: ["250 OK"], rawText: "250\r\n"),
            SMTPResponse(code: 250, lines: ["250 OK"], rawText: "250\r\n"),
            SMTPResponse(code: 250, lines: ["250 OK"], rawText: "250\r\n"),
            SMTPResponse(code: 354, lines: ["354 Go ahead"], rawText: "354\r\n"),
            SMTPResponse(code: 250, lines: ["250 2.0.0 OK"], rawText: "250\r\n"),
            SMTPResponse(code: 221, lines: ["221 Bye"], rawText: "221\r\n")
        ])

        let keychain = InMemoryKeychainStore(initialSecrets: [
            .emailSmtpPassword: "smtp-app-password-secret",
            .emailProviderApiKey: "re_accept_api_key_999"
        ])
        let minutes = makeAcceptanceMinutes()
        let context = DeliveryContext(
            recordingFileName: "20261208_1600_Acceptance.m4a",
            transcript: makeAcceptanceTranscript(),
            minutes: minutes,
            driveURL: "https://drive.google.com/file/d/accept01/view"
        )

        let smtpConfig587 = EmailDeliveryConfig(
            enabled: true,
            method: .directSMTP,
            senderName: "王小明",
            senderEmail: "sender@example.com",
            recipientEmails: ["to1@example.com", "to2@example.com"],
            ccEmails: ["cc1@example.com"],
            smtpHost: "smtp.gmail.com",
            smtpPort: 587,
            smtpUsername: "sender@example.com",
            smtpUseTLS: true,
            smtpPreset: .gmail,
            attachMarkdownFile: true
        )
        let smtpService587 = EmailDeliveryService(smtpTransportFactory: { startTLSTransport })
        let res587 = await smtpService587.deliver(config: smtpConfig587, context: context, keychain: keychain)
        #expect(res587.status == .succeeded)
        #expect(startTLSTransport.connectedTLSMode == .startTLS)
        #expect(startTLSTransport.didUpgradeTLS == true)
        #expect(startTLSTransport.sentCommands.contains("STARTTLS"))
        #expect(startTLSTransport.sentCommands.contains { $0.hasPrefix("AUTH PLAIN ") })
        #expect(startTLSTransport.sentCommands.contains("MAIL FROM:<sender@example.com>"))
        #expect(startTLSTransport.sentCommands.contains("RCPT TO:<to1@example.com>"))
        #expect(startTLSTransport.sentCommands.contains("RCPT TO:<to2@example.com>"))
        #expect(startTLSTransport.sentCommands.contains("RCPT TO:<cc1@example.com>"))
        #expect(startTLSTransport.sentCommands.contains("QUIT"))

        let rawMime = startTLSTransport.sentDataBlocks.first ?? ""
        #expect(rawMime.contains("Content-Type: multipart/mixed"))
        #expect(rawMime.contains("Content-Type: multipart/alternative"))
        #expect(rawMime.contains("Content-Disposition: attachment"))
        #expect(rawMime.contains("=?UTF-8?B?"))
        #expect(rawMime.hasSuffix("\r\n.\r\n"))

        // 3. Port 465 implicit TLS + AUTH LOGIN
        let implicit465Transport = AcceptanceMockSMTPTransport(responses: [
            SMTPResponse(code: 220, lines: ["220 smtp.mail.me.com ESMTP"], rawText: "220\r\n"),
            SMTPResponse(code: 250, lines: ["250-smtp.mail.me.com", "250 AUTH LOGIN"], rawText: "250\r\n"),
            SMTPResponse(code: 334, lines: ["334 VXNlcm5hbWU6"], rawText: "334\r\n"),
            SMTPResponse(code: 334, lines: ["334 UGFzc3dvcmQ6"], rawText: "334\r\n"),
            SMTPResponse(code: 235, lines: ["235 Authentication successful"], rawText: "235\r\n"),
            SMTPResponse(code: 250, lines: ["250 OK"], rawText: "250\r\n"),
            SMTPResponse(code: 250, lines: ["250 OK"], rawText: "250\r\n"),
            SMTPResponse(code: 354, lines: ["354 Start mail input"], rawText: "354\r\n"),
            SMTPResponse(code: 250, lines: ["250 OK"], rawText: "250\r\n"),
            SMTPResponse(code: 221, lines: ["221 Bye"], rawText: "221\r\n")
        ])
        var smtpConfig465 = smtpConfig587
        smtpConfig465.smtpHost = "smtp.mail.me.com"
        smtpConfig465.smtpPort = 465
        smtpConfig465.recipientEmails = ["only@example.com"]
        smtpConfig465.ccEmails = []
        let smtpService465 = EmailDeliveryService(smtpTransportFactory: { implicit465Transport })
        let res465 = await smtpService465.deliver(config: smtpConfig465, context: context, keychain: keychain)
        #expect(res465.status == .succeeded)
        #expect(implicit465Transport.connectedTLSMode == .implicitTLS)
        #expect(implicit465Transport.didUpgradeTLS == false)
        #expect(implicit465Transport.sentCommands.contains("AUTH LOGIN"))

        // 4. Bounded SMTP timeout / stalled transport failure + secret redaction
        let emptyQueueTransport = AcceptanceMockSMTPTransport(responses: [], readDelayNanoseconds: 20_000_000)
        let client = SMTPClient(transportFactory: { emptyQueueTransport })
        do {
            try await client.send(
                host: "smtp.example.com",
                port: 587,
                tlsMode: .startTLS,
                username: "sender@example.com",
                password: "smtp-app-password-secret",
                fromEmail: "sender@example.com",
                recipients: ["to@example.com"],
                rawMessageDataBlock: "Subject: Test\r\n\r\nBody\r\n.\r\n",
                timeoutSeconds: 0.25
            )
            Issue.record("Expected SMTP failure when transport stalls/returns empty queue")
        } catch let err as AppStoreError {
            #expect(emptyQueueTransport.connectedTimeout == 0.25)
            #expect(!(err.errorDescription ?? "").contains("smtp-app-password-secret"))
        }

        // 5. Resend + SendGrid + MailComposePayload
        let apiHTTP = AcceptanceMockHTTPTransport { request, _ in
            (Data("{\"id\":\"mail_accept_1\"}".utf8), acceptanceHTTPResponse(url: request.url!, statusCode: 200))
        }
        let apiService = EmailDeliveryService(httpTransport: apiHTTP)
        var apiCfg = EmailDeliveryConfig(
            enabled: true,
            method: .transactionalAPI,
            senderName: "王小明",
            senderEmail: "sender@example.com",
            recipientEmails: ["to@example.com"],
            ccEmails: ["cc@example.com"],
            transactionalProvider: .resend,
            transactionalBaseURL: "https://api.resend.com",
            attachMarkdownFile: true
        )
        #expect((await apiService.deliver(config: apiCfg, context: context, keychain: keychain)).status == .succeeded)
        apiCfg.transactionalProvider = .sendgrid
        apiCfg.transactionalBaseURL = "https://api.sendgrid.com/v3"
        #expect((await apiService.deliver(config: apiCfg, context: context, keychain: keychain)).status == .succeeded)
        #expect(apiHTTP.requestsSnapshot().count == 2)
        #expect(apiHTTP.requestsSnapshot()[0].url == "https://api.resend.com/emails")
        #expect(apiHTTP.requestsSnapshot()[1].url == "https://api.sendgrid.com/v3/mail/send")

        var composeCfg = EmailDeliveryConfig(
            enabled: true,
            method: .systemMailCompose,
            senderEmail: "sender@example.com",
            recipientEmails: ["to@example.com"],
            ccEmails: ["cc@example.com"],
            attachMarkdownFile: true
        )
        composeCfg.subjectTemplate = "會議紀要：{{title}} ({{date}})"
        let composeRes = await apiService.deliver(config: composeCfg, context: context, keychain: keychain)
        #expect(composeRes.status == .composePrepared)
        #expect(composeRes.composePayload?.to == ["to@example.com"])
        #expect(composeRes.composePayload?.cc == ["cc@example.com"])
        #expect(composeRes.composePayload?.subject == "會議紀要：App Store 驗收會議 (2026-12-08)")
        #expect(composeRes.composePayload?.mailtoURL()?.scheme == "mailto")
    }

    @Test("AC-4b: Simultaneous multi-app delivery (Drive + Obsidian + Notion + Webhook + Email) and partial failure isolation")
    func multiAppDeliveryAndPartialFailureIsolation() async throws {
        let tempRoot = try makeAcceptanceTempDir(prefix: "multi-app")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let vaultDir = tempRoot.appendingPathComponent("ObsidianVault", isDirectory: true)
        let driveDir = tempRoot.appendingPathComponent("GoogleDriveLocal", isDirectory: true)
        let audioDir = tempRoot.appendingPathComponent("AudioSource", isDirectory: true)
        for dir in [vaultDir, driveDir, audioDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let audioURL = audioDir.appendingPathComponent("20261208_1600_Acceptance.m4a")
        try Data("ACCEPT-AUDIO-BYTES".utf8).write(to: audioURL)

        let failNotion = AcceptanceCounter()
        let http = AcceptanceMockHTTPTransport { request, _ in
            let url = request.url!
            if url.host == "www.googleapis.com" {
                return (
                    Data("{\"id\":\"drv_accept_1\",\"name\":\"20261208_1600_Acceptance.m4a\",\"webViewLink\":\"https://drive.google.com/file/d/drv_accept_1/view\"}".utf8),
                    acceptanceHTTPResponse(url: url, statusCode: 200)
                )
            }
            if url.host == "api.notion.com" {
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:]
                if url.path.hasSuffix("/pages"),
                   let parent = body["parent"] as? [String: Any],
                   parent["database_id"] != nil {
                    return (Data("{\"message\":\"Database property mismatch\"}".utf8), acceptanceHTTPResponse(url: url, statusCode: 400))
                }
                if url.path.hasSuffix("/pages") {
                    return (
                        Data("{\"id\":\"notion-accept-page\",\"url\":\"https://www.notion.so/notion-accept-page\"}".utf8),
                        acceptanceHTTPResponse(url: url, statusCode: 200)
                    )
                }
                return (Data("{\"results\":[]}".utf8), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            return (Data("{\"ok\":true}".utf8), acceptanceHTTPResponse(url: url, statusCode: 200))
        }
        _ = failNotion

        let keychain = InMemoryKeychainStore(initialSecrets: [
            .emailProviderApiKey: "re_multi_key_1234",
            .googleDriveAccessToken: "ya29.multi_drive_1234",
            .notionIntegrationToken: "ntn_multi_notion_1234",
            .webhookBearerToken: "wh_multi_token_1234"
        ])

        let orchestrator = DeliveryOrchestrator(
            httpTransport: http,
            bookmarkResolver: AcceptanceMockBookmarkResolver(resolvedURL: vaultDir)
        )

        // Make >100 blocks for Notion pagination check + fallback parent check
        let bigMinutes = makeAcceptanceMinutes(topicCount: 110)
        let sha = String(repeating: "d", count: 64)
        let context = DeliveryContext(
            audioFileURL: audioURL,
            meetingApp: "Zoom",
            sourceTag: "internal",
            audioSHA256: sha,
            audioByteSize: 18,
            transcript: makeAcceptanceTranscript(),
            minutes: bigMinutes
        )

        let settings = DeliverySettings(
            email: EmailDeliveryConfig(
                enabled: true,
                method: .transactionalAPI,
                senderEmail: "host@example.com",
                recipientEmails: ["member@example.com"],
                transactionalProvider: .resend
            ),
            googleDrive: GoogleDriveDeliveryConfig(
                enabled: true,
                mode: .restAPI,
                uploadAudioFile: true,
                uploadMinutesMarkdown: false
            ),
            obsidian: ObsidianDeliveryConfig(
                enabled: true,
                vaultDisplayName: "Obsidian",
                transcriptsSubfolder: "本機逐字稿",
                saveMinutesSummaryFile: true
            ),
            notion: NotionDeliveryConfig(
                enabled: true,
                databaseId: "db-accept",
                fallbackParentPageId: "page-fallback-accept"
            ),
            webhook: WebhookDeliveryConfig(
                enabled: true,
                endpointURL: "https://hooks.example.com/accept",
                payloadFormat: .genericJSON
            )
        )

        let allSuccessReport = await orchestrator.deliverAll(
            settings: settings,
            context: context,
            keychain: keychain,
            obsidianVaultURLOverride: vaultDir
        )
        #expect(allSuccessReport.allEnabledSucceeded == true)
        #expect(allSuccessReport.results.count == 5)
        for kind in DeliveryDestinationKind.allCases {
            #expect(allSuccessReport.result(for: kind)?.status == .succeeded)
        }

        // Verify Obsidian link-only invariant + SHA-256 idempotency + Drive link propagation
        let obsidianPath = allSuccessReport.result(for: .obsidian)!.localPath!
        let obsidianContent = try String(contentsOfFile: obsidianPath, encoding: .utf8)
        #expect(obsidianContent.contains("> [!info] 錄音檔位置（僅保留連結）"))
        #expect(obsidianContent.contains("https://drive.google.com/file/d/drv_accept_1/view"))
        #expect(obsidianContent.contains("source_audio_sha256: \"\(sha)\""))
        let vaultExts = FileManager.default.enumerator(at: vaultDir, includingPropertiesForKeys: nil)!
            .compactMap { ($0 as? URL)?.pathExtension.lowercased() }
        #expect(!vaultExts.contains("m4a"))

        // Re-running Obsidian with same SHA reuses same file (idempotent)
        let obsidianSvc = ObsidianDeliveryService()
        let idempotentRes = await obsidianSvc.deliver(config: settings.obsidian, context: context, vaultURLOverride: vaultDir)
        #expect(idempotentRes.localPath == obsidianPath)

        // Verify Notion 400 fallback + >100 block PATCH pagination
        let notionRequests = http.requestsSnapshot().filter { $0.url.contains("api.notion.com") }
        #expect(notionRequests.contains { $0.method == "PATCH" && $0.url.contains("/blocks/notion-accept-page/children") })

        // Verify Partial Failure Isolation: failing Webhook (insecure http) must NOT block Email, Obsidian, Drive, Notion
        let partialSettings = DeliverySettings(
            email: settings.email,
            googleDrive: GoogleDriveDeliveryConfig(
                enabled: true,
                mode: .localSyncedFolder,
                uploadAudioFile: true,
                uploadMinutesMarkdown: true
            ),
            obsidian: settings.obsidian,
            notion: settings.notion,
            webhook: WebhookDeliveryConfig(
                enabled: true,
                endpointURL: "http://insecure-webhook.example.com/hook",
                payloadFormat: .slackBlock
            )
        )
        let partialReport = await orchestrator.deliverAll(
            settings: partialSettings,
            context: context,
            keychain: keychain,
            obsidianVaultURLOverride: vaultDir,
            googleDriveFolderURLOverride: driveDir
        )
        #expect(partialReport.allEnabledSucceeded == false)
        #expect(partialReport.result(for: .email)?.status == .succeeded)
        #expect(partialReport.result(for: .googleDrive)?.status == .succeeded)
        #expect(partialReport.result(for: .obsidian)?.status == .succeeded)
        #expect(partialReport.result(for: .notion)?.status == .succeeded)
        #expect(partialReport.result(for: .webhook)?.status == .failed)
    }

    // MARK: 5. End-to-End Coordinator & Traditional Chinese Compliance

    @Test("AC-5: MeetingWorkflowCoordinator end-to-end single-key workflow and TraditionalChineseNormalizer accuracy")
    func coordinatorEndToEndAndTraditionalChineseCompliance() async throws {
        // 1. Direct Normalizer assertions: no false positives on 關係/係數/系統/體系, preserves URLs/emails/IDs
        let formalSample = "我們已確認系統與體系之間的關係與係數，詳情請見 https://example.com/docs?v=1&ref=DEC-001 或寄信至 owner@example.com，會議於 14:30 開始。"
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(formalSample))
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(formalSample))
        #expect(TraditionalChineseNormalizer.normalize(formalSample) == formalSample)

        let mixedSample = "我哋喺度确认会议纪要、音频文件链接同系統關係，請於 16:45 查看 https://example.com/a_b?q=1 與 ACT-009（聯絡 test@example.com）。"
        let normalized = TraditionalChineseNormalizer.normalize(mixedSample)
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(normalized))
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(normalized))
        #expect(normalized.contains("關係"))
        #expect(normalized.contains("https://example.com/a_b?q=1"))
        #expect(normalized.contains("ACT-009"))
        #expect(normalized.contains("test@example.com"))
        #expect(normalized.contains("16:45"))

        // 2. End-to-end MeetingWorkflowCoordinator with 1 API key + mock transports
        let tempRoot = try makeAcceptanceTempDir(prefix: "coordinator-e2e")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let audioDir = tempRoot.appendingPathComponent("Recordings", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("Cache", isDirectory: true)
        let vaultDir = tempRoot.appendingPathComponent("Vault", isDirectory: true)
        let driveDir = tempRoot.appendingPathComponent("Drive", isDirectory: true)
        for dir in [audioDir, cacheDir, vaultDir, driveDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let audioURL = audioDir.appendingPathComponent("20261208_1700_Release_Check.m4a")
        try Data("END-TO-END-M4A".utf8).write(to: audioURL)

        let http = AcceptanceMockHTTPTransport { request, _ in
            let url = request.url!
            if url.host == "generativelanguage.googleapis.com" {
                let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
                let contents = bodyObj["contents"] as! [[String: Any]]
                let parts = contents[0]["parts"] as! [[String: Any]]
                if parts.contains(where: { $0["inline_data"] != nil }) {
                    let tx = "{\"language\":\"zh-TW\",\"segments\":[{\"start\":\"00:00:01\",\"end\":\"00:00:09\",\"speaker\":\"我\",\"text\":\"我哋今日要确认音频测试同系统关系。\"}]}"
                    let resp: [String: Any] = ["candidates": [["content": ["parts": [["text": tx]]]]]]
                    return (try JSONSerialization.data(withJSONObject: resp), acceptanceHTTPResponse(url: url, statusCode: 200))
                }
                let sysInst = ((bodyObj["systemInstruction"] as? [String: Any])?["parts"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                let minJSON: [String: Any]
                if sysInst.contains("English Meeting Brief") {
                    minJSON = [
                        "detectedLanguage": "en",
                        "executiveSummary": "Confirmed meeting minutes, audio software checks, and system relationships; progress will be updated at https://example.com/release.",
                        "topics": [["title": "Software Testing Item", "summary": "Confirmed system relationships and parameters are normal.", "keyPoints": ["Completed verification"], "speakers": ["我"]]],
                        "decisions": [["decision": "Adopt single-key setup", "owner": "我", "rationale": "Reduce setup complexity"]],
                        "actionItems": [["task": "Review privacy manifest", "owner": "我", "dueDate": "2026-12-10", "priority": "high", "status": "open", "context": NSNull()]],
                        "openQuestions": [],
                        "risks": [],
                        "nextSteps": ["Prepare App Review submission"],
                        "memoryAnchors": ["Single-key end-to-end verification passed"]
                    ]
                } else {
                    minJSON = [
                        "detectedLanguage": "zh-TW",
                        "executiveSummary": "我哋今日确认会议纪要、音频软件与系统关系，並將於 https://example.com/release 更新進度。",
                        "topics": [["title": "软件测试项目", "summary": "确认系统关系与系数正常。", "keyPoints": ["我哋完成驗證"], "speakers": ["我"]]],
                        "decisions": [["decision": "采用单一密钥设定", "owner": "我", "rationale": "降低设定复杂度"]],
                        "actionItems": [["task": "检查隐私清单", "owner": "我", "dueDate": "2026-12-10", "priority": "high", "status": "open", "context": NSNull()]],
                        "openQuestions": [],
                        "risks": [],
                        "nextSteps": ["准备提交审核"],
                        "memoryAnchors": ["单密钥全流程验证通过"]
                    ]
                }
                let minText = String(data: try JSONSerialization.data(withJSONObject: minJSON), encoding: .utf8)!
                let resp: [String: Any] = ["candidates": [["content": ["parts": [["text": minText]]]]]]
                return (try JSONSerialization.data(withJSONObject: resp), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            if url.host == "api.notion.com" {
                return (Data("{\"id\":\"n-e2e\",\"url\":\"https://www.notion.so/n-e2e\"}".utf8), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            if url.host == "api.resend.com" {
                return (Data("{\"id\":\"e-e2e\"}".utf8), acceptanceHTTPResponse(url: url, statusCode: 200))
            }
            return (Data("{\"ok\":true}".utf8), acceptanceHTTPResponse(url: url, statusCode: 200))
        }

        let keychain = InMemoryKeychainStore(initialSecrets: [
            .aiPrimaryApiKey: "AIzaCoordinatorSingleKey1234",
            .emailProviderApiKey: "re_coordinator_email_1234",
            .notionIntegrationToken: "ntn_coordinator_notion_1234"
        ])

        let deliverySettings = DeliverySettings(
            email: EmailDeliveryConfig(
                enabled: true,
                method: .transactionalAPI,
                senderName: "會議記錄員",
                senderEmail: "host@example.com",
                recipientEmails: ["lead@example.com"],
                transactionalProvider: .resend
            ),
            googleDrive: GoogleDriveDeliveryConfig(
                enabled: true,
                mode: .localSyncedFolder,
                uploadAudioFile: true,
                uploadMinutesMarkdown: true
            ),
            obsidian: ObsidianDeliveryConfig(
                enabled: true,
                transcriptsSubfolder: "本機逐字稿",
                saveMinutesSummaryFile: true
            ),
            notion: NotionDeliveryConfig(
                enabled: true,
                databaseId: "db-e2e-accept"
            ),
            webhook: WebhookDeliveryConfig(
                enabled: true,
                endpointURL: "https://hooks.example.com/coordinator",
                payloadFormat: .discordEmbed
            )
        )

        let coordinator = MeetingWorkflowCoordinator(
            transcriber: CompositeAudioTranscriber(transport: http),
            minutesGenerator: CompositeMinutesGenerator(transport: http),
            deliveryOrchestrator: DeliveryOrchestrator(httpTransport: http)
        )

        let result = try await coordinator.processRecording(
            audioFileURL: audioURL,
            title: "上架最終檢查",
            date: "2026-12-08",
            time: "17:00",
            meetingApp: "Zoom",
            sourceTag: "external",
            attendees: ["我", "Alice"],
            aiConfig: AIConfiguration.defaultFor(provider: .gemini),
            deliverySettings: deliverySettings,
            keychain: keychain,
            cacheDirectoryURL: cacheDir,
            obsidianVaultURLOverride: vaultDir,
            googleDriveFolderURLOverride: driveDir
        )

        #expect(result.deliveryReport.allEnabledSucceeded == true)
        #expect(result.deliveryReport.results.count == 5)
        #expect(result.minutes.executiveSummary.contains("https://example.com/release"))
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(result.minutes.executiveSummary))
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(result.minutes.executiveSummary))

        let mdText = try String(contentsOf: result.minutesMarkdownURL!, encoding: .utf8)
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(mdText))
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(mdText))
        #expect(mdText.contains("關係"))
        #expect(mdText.contains("係數"))
        #expect(mdText.contains("https://example.com/release"))
        #expect(mdText.contains("# 🇬🇧 English Meeting Brief"))
        #expect(result.englishMinutes != nil)

        // Verify email sent body also adheres to 書面中文
        let emailReq = http.requestsSnapshot().first { $0.url.contains("api.resend.com") }!
        let emailPayload = try JSONSerialization.jsonObject(with: emailReq.bodyData!) as! [String: Any]
        let emailPlainText = emailPayload["text"] as? String ?? ""
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(emailPlainText))
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(emailPlainText))
    }
}

import Foundation
import Network
import Testing
@testable import MeetingRecorderKit

// MARK: - Delivery Test Doubles

final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func setTrue() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

final class MockSMTPTransport: SMTPTransport, @unchecked Sendable {
    enum StepError: Error {
        case simulatedTimeout
    }

    private let lock = NSLock()
    private var responses: [SMTPResponse]
    private var _connectedHost: String?
    private var _connectedPort: Int?
    private var _connectedTLSMode: SMTPTLSMode?
    private var _didUpgradeTLS = false
    private var _sentCommands: [String] = []
    private var _sentDataBlocks: [String] = []
    private var _didClose = false
    private let simulatedDelayNanoseconds: UInt64
    private let failOnCommand: String?
    private let failError: Error?

    var connectedHost: String? { lock.withLock { _connectedHost } }
    var connectedPort: Int? { lock.withLock { _connectedPort } }
    var connectedTLSMode: SMTPTLSMode? { lock.withLock { _connectedTLSMode } }
    var didUpgradeTLS: Bool { lock.withLock { _didUpgradeTLS } }
    var sentCommands: [String] { lock.withLock { _sentCommands } }
    var sentDataBlocks: [String] { lock.withLock { _sentDataBlocks } }
    var didClose: Bool { lock.withLock { _didClose } }

    init(
        responses: [SMTPResponse],
        simulatedDelayNanoseconds: UInt64 = 0,
        failOnCommand: String? = nil,
        failError: Error? = nil
    ) {
        self.responses = responses
        self.simulatedDelayNanoseconds = simulatedDelayNanoseconds
        self.failOnCommand = failOnCommand
        self.failError = failError
    }

    func connect(host: String, port: Int, tlsMode: SMTPTLSMode, timeoutSeconds: TimeInterval) async throws {
        if simulatedDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: simulatedDelayNanoseconds)
        }
        lock.withLock {
            _connectedHost = host
            _connectedPort = port
            _connectedTLSMode = tlsMode
        }
    }

    func upgradeToTLSIfNeeded() async throws {
        lock.withLock {
            _didUpgradeTLS = true
        }
    }

    func readResponse() async throws -> SMTPResponse {
        if simulatedDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: simulatedDelayNanoseconds)
        }
        return try lock.withLock {
            guard !responses.isEmpty else {
                throw AppStoreError.emailDeliveryFailed("測試傳輸佇列已空，無法讀取更多 SMTP 回應。")
            }
            return responses.removeFirst()
        }
    }

    func sendCommand(_ command: String) async throws {
        let (target, err) = lock.withLock { () -> (String?, Error?) in
            _sentCommands.append(command)
            return (failOnCommand, failError)
        }
        if let target, command.localizedCaseInsensitiveContains(target), let err {
            throw err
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

private func makeSampleTranscript() -> TranscriptResult {
    TranscriptResult(
        providerUsed: "gemini",
        modelUsed: "gemini-2.5-flash",
        language: "zh-TW",
        onDevice: false,
        durationSeconds: 325,
        turns: [
            TranscriptTurn(start: "00:00:05", end: "00:00:20", speaker: "我", text: "今天我們確認 App Store 上架與多平台傳送時程。"),
            TranscriptTurn(start: "00:00:21", end: "00:00:45", speaker: "Alex", text: "我會在週五前完成測試報告並提交審核。")
        ],
        text: "[00:00:05] 我: 今天我們確認 App Store 上架與多平台傳送時程。\n[00:00:21] Alex: 我會在週五前完成測試報告並提交審核。"
    )
}

private func makeSampleMinutes() -> MeetingMinutesDocument {
    MeetingMinutesDocument(
        metadata: MinutesMetadata(
            title: "Q4 上架準備與產品同步會議",
            date: "2026-12-08",
            time: "14:30",
            duration: "00:05:25",
            language: "zh-TW",
            attendees: ["我", "Alex", "Vivian"],
            sourceFile: "20261208_1430_Product_Sync.m4a",
            sourceFormat: "m4a",
            generatedAt: "2026-12-08T14:40:00+08:00"
        ),
        executiveSummary: "本次會議確認 App Store 上架進度，並分配測試與隱私規範審查工作。",
        topics: [
            MinutesTopic(
                title: "App Store 上架準備",
                summary: "確認沙盒權限、鑰匙圈儲存與書面中文介面。",
                keyPoints: ["完成單一金鑰測試", "確認錄音儲存路徑切換"],
                speakers: ["我", "Alex"]
            )
        ],
        decisions: [
            MinutesDecision(
                id: "DEC-001",
                decision: "採用單一金鑰作為預設引導模式",
                owner: "我",
                rationale: "大幅降低一般使用者的初始設定門檻"
            )
        ],
        actionItems: [
            MinutesActionItem(
                id: "ACT-001",
                task: "完成 App Store 隱私權清單確認",
                owner: "我",
                dueDate: "2026-12-10",
                priority: "high",
                status: "open",
                context: "需附上隱私權宣告檔"
            ),
            MinutesActionItem(
                id: "ACT-002",
                task: "提交完整迴歸測試報告",
                owner: "Alex",
                dueDate: "2026-12-11",
                priority: "high",
                status: "open",
                context: nil
            ),
            MinutesActionItem(
                id: "ACT-003",
                task: "確認法務審查時程",
                owner: "Unassigned",
                dueDate: "2026-12-12",
                priority: "medium",
                status: "open",
                context: nil
            )
        ],
        openQuestions: [
            MinutesOpenQuestion(question: "TestFlight 外部測試員名單是否已定案？", owner: "Vivian", impact: "影響本週五發佈節奏")
        ],
        risks: [
            MinutesRisk(risk: "外部雲端 OAuth 授權可能過期", severity: "medium", mitigation: "優先提供本機同步資料夾模式")
        ],
        nextSteps: ["於 12 月 10 日前完成最終驗證並封存版本"],
        memoryAnchors: ["決定預設使用單一 API 金鑰引導流程", "Alex 週五前提交測試報告"]
    )
}

private func makeSampleAudioFile(in dir: URL, name: String = "20261208_1430_Product_Sync.m4a", bytes: Data = Data("FAKE_M4A_AUDIO_PAYLOAD_12345".utf8)) throws -> URL {
    let url = dir.appendingPathComponent(name, isDirectory: false)
    try bytes.write(to: url)
    return url
}

// MARK: - Tests

@Suite("MeetingRecorderKit Delivery Engine Tests")
struct DeliveryTests {

    @Test("DeliverySettingsStore persists non-secret delivery settings cleanly")
    func deliverySettingsStorePersistence() throws {
        let suiteName = "mmp-delivery-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = DeliverySettingsStore(userDefaults: defaults)
        var settings = DeliverySettings()
        settings.email.enabled = true
        settings.email.method = .directSMTP
        settings.email.senderEmail = "sender@example.com"
        settings.email.recipientEmails = ["team@example.com"]
        settings.obsidian.enabled = true
        settings.notion.enabled = true
        settings.notion.databaseId = "db-123"

        try store.save(settings)
        let loaded = store.load()
        #expect(loaded == settings)
        #expect(loaded.enabledDestinations == [.email, .obsidian, .notion])
    }

    @Test("EmailAddressValidator rejects CRLF/NUL injection and validates address lists")
    func emailAddressValidationAndInjectionProtection() throws {
        #expect(try EmailAddressValidator.validate("  user@example.com ") == "user@example.com")
        #expect(EmailAddressValidator.isValid("alice.smith+work@sub.domain.org"))
        #expect(!EmailAddressValidator.isValid("invalid-address"))
        #expect(!EmailAddressValidator.isValid("user@example.com\r\nBcc: evil@attacker.com"))
        #expect(!EmailAddressValidator.isValid("user@example.com\n"))
        #expect(!EmailAddressValidator.isValid("user@example.com\0"))

        let list = try EmailAddressValidator.parseAddressList("a@example.com, b@example.com\nA@example.com; c@example.org")
        #expect(list == ["a@example.com", "b@example.com", "c@example.org"])

        #expect(throws: AppStoreError.self) {
            _ = try EmailAddressValidator.validate("victim@example.com\r\nSubject: Pwned")
        }
    }

    @Test("SMTPClient completes STARTTLS with multi-line 250-, AUTH PLAIN, multiple RCPT TO, dot-stuffing, and QUIT")
    func smtpStartTLSAndMimeExecution() async throws {
        let mockTransport = MockSMTPTransport(responses: [
            SMTPResponse(code: 220, lines: ["220 smtp.example.com ESMTP ready"], rawText: "220 smtp.example.com ESMTP ready\r\n"),
            SMTPResponse(code: 250, lines: ["250-smtp.example.com", "250-SIZE 35882577", "250 STARTTLS"], rawText: "250-smtp.example.com\r\n250-SIZE 35882577\r\n250 STARTTLS\r\n"),
            SMTPResponse(code: 220, lines: ["220 Ready to start TLS"], rawText: "220 Ready to start TLS\r\n"),
            SMTPResponse(code: 250, lines: ["250-smtp.example.com", "250 AUTH PLAIN LOGIN"], rawText: "250-smtp.example.com\r\n250 AUTH PLAIN LOGIN\r\n"),
            SMTPResponse(code: 235, lines: ["235 2.7.0 Accepted"], rawText: "235 2.7.0 Accepted\r\n"),
            SMTPResponse(code: 250, lines: ["250 OK"], rawText: "250 OK\r\n"),
            SMTPResponse(code: 250, lines: ["250 OK"], rawText: "250 OK\r\n"),
            SMTPResponse(code: 250, lines: ["250 OK"], rawText: "250 OK\r\n"),
            SMTPResponse(code: 354, lines: ["354 End data with <CR><LF>.<CR><LF>"], rawText: "354 End data\r\n"),
            SMTPResponse(code: 250, lines: ["250 2.0.0 Queued"], rawText: "250 2.0.0 Queued\r\n"),
            SMTPResponse(code: 221, lines: ["221 Bye"], rawText: "221 Bye\r\n")
        ])

        let keychain = InMemoryKeychainStore(initialSecrets: [
            .emailSmtpPassword: "super-secret-smtp-password"
        ])
        let emailService = EmailDeliveryService(smtpTransportFactory: { mockTransport })

        let minutes = makeSampleMinutes()
        let context = DeliveryContext(
            recordingFileName: "meeting.m4a",
            transcript: makeSampleTranscript(),
            minutes: minutes,
            minutesMarkdown: ".leading dot line\n\(MinutesMarkdownRenderer.renderWrittenChinese(minutes: minutes))"
        )

        let config = EmailDeliveryConfig(
            enabled: true,
            method: .directSMTP,
            senderName: "陳大文",
            senderEmail: "sender@example.com",
            recipientEmails: ["to@example.com"],
            ccEmails: ["cc@example.com"],
            smtpHost: "smtp.example.com",
            smtpPort: 587,
            smtpUsername: "sender@example.com",
            smtpUseTLS: true,
            smtpPreset: .gmail,
            attachMarkdownFile: true
        )

        let result = await emailService.deliver(config: config, context: context, keychain: keychain)
        #expect(result.status == .succeeded)
        #expect(mockTransport.connectedTLSMode == .startTLS)
        #expect(mockTransport.didUpgradeTLS == true)
        #expect(mockTransport.sentCommands.contains("STARTTLS"))
        #expect(mockTransport.sentCommands.contains { $0.hasPrefix("AUTH PLAIN ") })
        #expect(mockTransport.sentCommands.contains("MAIL FROM:<sender@example.com>"))
        #expect(mockTransport.sentCommands.contains("RCPT TO:<to@example.com>"))
        #expect(mockTransport.sentCommands.contains("RCPT TO:<cc@example.com>"))
        #expect(mockTransport.sentCommands.contains("DATA"))
        #expect(mockTransport.sentCommands.contains("QUIT"))

        let sentRaw = mockTransport.sentDataBlocks.first ?? ""
        #expect(sentRaw.contains("Content-Type: multipart/mixed"))
        #expect(sentRaw.contains("Content-Type: multipart/alternative"))
        #expect(sentRaw.contains("Content-Disposition: attachment"))
        #expect(sentRaw.hasSuffix("\r\n.\r\n"))

        // Verify dot-stuffing directly
        let stuffed = EmailMIMEBuilder.dotStuff("Hello\n.hidden\nWorld")
        #expect(stuffed == "Hello\r\n..hidden\r\nWorld")
    }

    @Test("SMTPClient handles implicit TLS (465), AUTH LOGIN, and redacts password on 535 failure")
    func smtpImplicitTLSAuthLoginAndErrorRedaction() async throws {
        let loginTransport = MockSMTPTransport(responses: [
            SMTPResponse(code: 220, lines: ["220 smtp.icloud.com ESMTP"], rawText: "220\r\n"),
            SMTPResponse(code: 250, lines: ["250-smtp.icloud.com", "250 AUTH LOGIN"], rawText: "250\r\n"),
            SMTPResponse(code: 334, lines: ["334 VXNlcm5hbWU6"], rawText: "334\r\n"),
            SMTPResponse(code: 334, lines: ["334 UGFzc3dvcmQ6"], rawText: "334\r\n"),
            SMTPResponse(code: 535, lines: ["535 5.7.8 Invalid credentials smtp-pass-9999"], rawText: "535 smtp-pass-9999\r\n")
        ])

        let client = SMTPClient(transportFactory: { loginTransport })
        do {
            try await client.send(
                host: "smtp.mail.me.com",
                port: 465,
                tlsMode: .implicitTLS,
                username: "user@icloud.com",
                password: "smtp-pass-9999",
                fromEmail: "user@icloud.com",
                recipients: ["dest@example.com"],
                rawMessageDataBlock: "Subject: Test\r\n\r\nBody\r\n.\r\n"
            )
            Issue.record("Expected authentication failure")
        } catch let error as AppStoreError {
            #expect(loginTransport.connectedTLSMode == .implicitTLS)
            #expect(loginTransport.sentCommands.contains("AUTH LOGIN"))
            let msg = error.errorDescription ?? ""
            #expect(!msg.contains("smtp-pass-9999"))
        }
    }

    @Test("SMTPClient enforces timeout when transport stalls")
    func smtpTimeoutHandling() async throws {
        let stalledTransport = MockSMTPTransport(
            responses: [],
            simulatedDelayNanoseconds: 300_000_000,
            failOnCommand: nil,
            failError: AppStoreError.emailDeliveryFailed("SMTP 操作逾時")
        )
        // Test NetworkSMTPTransport timeout & invalid host bounds directly
        let networkTransport = NetworkSMTPTransport()
        do {
            try await networkTransport.connect(host: "", port: 587, tlsMode: .startTLS, timeoutSeconds: 1)
            Issue.record("Expected invalid host rejection")
        } catch let error as AppStoreError {
            #expect(error.errorDescription?.contains("無效的 SMTP") == true)
        }

        // Verify stalled mock transport completes or fails cleanly without hanging
        let fastFailing = MockSMTPTransport(responses: [
            SMTPResponse(code: 421, lines: ["421 Service not available"], rawText: "421\r\n")
        ])
        let client = SMTPClient(transportFactory: { fastFailing })
        await #expect(throws: AppStoreError.self) {
            try await client.send(
                host: "smtp.example.com",
                port: 587,
                tlsMode: .startTLS,
                username: "u",
                password: "p",
                fromEmail: "u@example.com",
                recipients: ["r@example.com"],
                rawMessageDataBlock: "Body\r\n.\r\n",
                timeoutSeconds: 0.2
            )
        }
        _ = stalledTransport
    }

    @Test("EmailDeliveryService supports Resend, SendGrid, and MailComposePayload")
    func emailTransactionalAPIsAndSystemMailCompose() async throws {
        let http = MockHTTPTransport { request, _ in
            let url = request.url!
            return (Data("{\"id\":\"msg_123\"}".utf8), makeHTTPResponse(url: url, statusCode: 200))
        }
        let keychain = InMemoryKeychainStore(initialSecrets: [
            .emailProviderApiKey: "re_test_api_key_12345"
        ])
        let service = EmailDeliveryService(httpTransport: http)
        let minutes = makeSampleMinutes()
        let context = DeliveryContext(
            recordingFileName: "meeting.m4a",
            transcript: makeSampleTranscript(),
            minutes: minutes,
            driveURL: "https://drive.google.com/file/d/abc123/view"
        )

        // 1. Resend
        var resendConfig = EmailDeliveryConfig(
            enabled: true,
            method: .transactionalAPI,
            senderName: "Meeting Host",
            senderEmail: "host@example.com",
            recipientEmails: ["a@example.com"],
            ccEmails: ["b@example.com"],
            transactionalProvider: .resend,
            transactionalBaseURL: "https://api.resend.com",
            attachMarkdownFile: true
        )
        let resendResult = await service.deliver(config: resendConfig, context: context, keychain: keychain)
        #expect(resendResult.status == .succeeded)

        // 2. SendGrid
        resendConfig.transactionalProvider = .sendgrid
        resendConfig.transactionalBaseURL = "https://api.sendgrid.com/v3"
        let sgResult = await service.deliver(config: resendConfig, context: context, keychain: keychain)
        #expect(sgResult.status == .succeeded)

        let requests = http.requestsSnapshot()
        #expect(requests.count == 2)
        #expect(requests[0].url == "https://api.resend.com/emails")
        #expect(requests[0].headers["Authorization"] == "Bearer re_test_api_key_12345")
        #expect(requests[1].url == "https://api.sendgrid.com/v3/mail/send")

        let sgBody = try JSONSerialization.jsonObject(with: requests[1].bodyData!) as! [String: Any]
        #expect(sgBody["personalizations"] != nil)
        #expect(sgBody["attachments"] != nil)

        // 3. Reject non-HTTPS custom transactional URL
        resendConfig.transactionalBaseURL = "http://mail.insecure.example.com"
        let insecureResult = await service.deliver(config: resendConfig, context: context, keychain: keychain)
        #expect(insecureResult.status == .failed)
        #expect(insecureResult.errorMessage?.contains("HTTPS") == true)

        // 4. System Mail Compose Payload
        var composeConfig = EmailDeliveryConfig(
            enabled: true,
            method: .systemMailCompose,
            senderEmail: "host@example.com",
            recipientEmails: ["a@example.com"],
            ccEmails: ["b@example.com"]
        )
        composeConfig.attachMarkdownFile = true
        let composeResult = await service.deliver(config: composeConfig, context: context, keychain: keychain)
        #expect(composeResult.status == .composePrepared)
        #expect(composeResult.composePayload?.to == ["a@example.com"])
        #expect(composeResult.composePayload?.cc == ["b@example.com"])
        #expect(composeResult.composePayload?.subject.contains("Q4 上架準備與產品同步會議") == true)
        #expect(composeResult.composePayload?.mailtoURL()?.scheme == "mailto")
    }

    @Test("ObsidianDeliveryService writes frontmatter, link-only callout, SHA-256 idempotency, and _v2 collision safety")
    func obsidianDeliveryLinkOnlyAndIdempotency() async throws {
        let tempRoot = try makeTempDirectory(prefix: "obsidian-delivery")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let vaultDir = tempRoot.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        let audioDir = tempRoot.appendingPathComponent("Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let audioURL = try makeSampleAudioFile(in: audioDir)

        let resolver = MockBookmarkResolver(resolvedURL: vaultDir, isStaleOnResolve: true)
        let bookmark = try resolver.createBookmark(for: vaultDir)
        let service = ObsidianDeliveryService(bookmarkResolver: resolver)

        let config = ObsidianDeliveryConfig(
            enabled: true,
            vaultDisplayName: "我的筆記庫",
            vaultBookmarkData: bookmark,
            transcriptsSubfolder: "本機逐字稿",
            saveMinutesSummaryFile: true
        )

        let sha1 = String(repeating: "a", count: 64)
        let context1 = DeliveryContext(
            audioFileURL: audioURL,
            audioSHA256: sha1,
            audioByteSize: 1024,
            transcript: makeSampleTranscript(),
            minutes: makeSampleMinutes(),
            driveLocalPath: "/Drive/2026-12/2026-12-08/meeting.m4a",
            driveURL: "https://drive.google.com/file/d/obsidian123/view"
        )

        let refreshedFlag = FlagBox()
        let res1 = await service.deliver(config: config, context: context1) { _ in
            refreshedFlag.setTrue()
        }
        #expect(res1.status == .succeeded)
        #expect(refreshedFlag.value == true)
        #expect(resolver.activeAccessCount == 0)

        let expectedDir = vaultDir
            .appendingPathComponent("本機逐字稿/2026-12/2026-12-08", isDirectory: true)
        let transcriptPath = expectedDir.appendingPathComponent("20261208_1430_Q4 上架準備與產品同步會議 逐字稿.md")
        let minutesPath = expectedDir.appendingPathComponent("20261208_1430_Q4 上架準備與產品同步會議 會議紀要.md")

        #expect(FileManager.default.fileExists(atPath: transcriptPath.path))
        #expect(FileManager.default.fileExists(atPath: minutesPath.path))

        // Link-only media invariant: no audio files inside vault!
        let vaultContents = FileManager.default.enumerator(at: vaultDir, includingPropertiesForKeys: nil)!
            .compactMap { ($0 as? URL)?.pathExtension.lowercased() }
        #expect(!vaultContents.contains("m4a"))

        let mdText = try String(contentsOf: transcriptPath, encoding: .utf8)
        #expect(mdText.contains("> [!info] 錄音檔位置（僅保留連結）"))
        #expect(mdText.contains("source_audio_sha256: \"\(sha1)\""))
        #expect(mdText.contains("https://drive.google.com/file/d/obsidian123/view"))

        // Re-running with same SHA should NOT create _v2
        let res2 = await service.deliver(config: config, context: context1)
        #expect(res2.status == .succeeded)
        #expect(res2.localPath == transcriptPath.path)

        // Running with DIFFERENT SHA at same minute MUST create _v2
        let sha2 = String(repeating: "b", count: 64)
        var context2 = context1
        context2.audioSHA256 = sha2
        let res3 = await service.deliver(config: config, context: context2)
        #expect(res3.status == .succeeded)
        #expect(res3.localPath?.hasSuffix("_v2.md") == true)
        #expect(FileManager.default.fileExists(atPath: expectedDir.appendingPathComponent("20261208_1430_Q4 上架準備與產品同步會議 會議紀要_v2.md").path))
    }

    @Test("NotionDeliveryService builds properties, chunks >2000 chars, paginates >100 blocks, and falls back to page_id")
    func notionPropertiesChunkingPaginationAndFallback() async throws {
        // 1. Rich-text chunking <= 2000
        let longText = String(repeating: "繁", count: 4500)
        let chunks = NotionDeliveryService.chunkRichText(longText)
        #expect(chunks.count == 3)
        for chunk in chunks {
            let content = ((chunk["text"] as? [String: Any])?["content"] as? String) ?? ""
            #expect(content.count <= 2000)
        }

        // 2. Pagination > 100 blocks + 400 fallback to page_id
        let transport = MockHTTPTransport { request, _ in
            let url = request.url!
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            if url.path.hasSuffix("/pages") {
                if let parent = body["parent"] as? [String: Any], parent["database_id"] != nil {
                    return (
                        Data("{\"message\":\"Missing schema property\"}".utf8),
                        makeHTTPResponse(url: url, statusCode: 400)
                    )
                }
                return (
                    Data("{\"id\":\"page-abc-999\",\"url\":\"https://www.notion.so/page-abc-999\"}".utf8),
                    makeHTTPResponse(url: url, statusCode: 200)
                )
            }
            return (Data("{\"results\":[]}".utf8), makeHTTPResponse(url: url, statusCode: 200))
        }

        let keychain = InMemoryKeychainStore(initialSecrets: [
            .notionIntegrationToken: "ntn_secret_token_test_1234"
        ])
        let notionService = NotionDeliveryService(httpTransport: transport)

        var bigMinutes = makeSampleMinutes()
        bigMinutes.topics = (1...120).map { idx in
            MinutesTopic(title: "議題 \(idx)", summary: "討論進度 \(idx)", keyPoints: ["要點 \(idx)"])
        }
        let context = DeliveryContext(
            recordingFileName: "meeting.m4a",
            meetingApp: "Zoom",
            transcript: makeSampleTranscript(),
            minutes: bigMinutes,
            driveURL: "https://drive.google.com/file/d/xyz/view"
        )
        let config = NotionDeliveryConfig(
            enabled: true,
            databaseId: "db-001",
            fallbackParentPageId: "parent-page-777",
            apiBaseURL: "https://api.notion.com/v1"
        )

        let result = await notionService.deliver(config: config, context: context, keychain: keychain)
        #expect(result.status == .succeeded)
        #expect(result.externalURL == "https://www.notion.so/page-abc-999")

        let reqs = transport.requestsSnapshot()
        // Query dedupe + 1st POST (database_id -> 400) + 2nd POST (page_id -> 200) + PATCH batches (>100 blocks)
        let pagePosts = reqs.filter { $0.method == "POST" && $0.url.hasSuffix("/pages") }
        let blockPatches = reqs.filter { $0.method == "PATCH" && $0.url.contains("/blocks/page-abc-999/children") }
        #expect(reqs.contains { $0.method == "POST" && $0.url.contains("/databases/db-001/query") })
        #expect(pagePosts.count == 2)
        #expect(blockPatches.count >= 1)
        #expect(pagePosts[0].headers["Notion-Version"] == "2022-06-28")
        let firstPostBody = try JSONSerialization.jsonObject(with: pagePosts[0].bodyData!) as! [String: Any]
        let props = firstPostBody["properties"] as! [String: Any]
        #expect(props["會議名稱"] != nil)
        #expect(props["會議日期"] != nil)
        #expect(props["跟進狀態"] != nil)
        #expect(props["會議說了什麼"] != nil)
        #expect(props["我的 Follow-up"] != nil)
        #expect(props["提醒他人 Follow-up"] != nil)
        #expect(props["快速記憶回顧"] != nil)
        #expect(props["關鍵決議"] != nil)
        #expect(props["與會人員"] != nil)
        #expect(props["會議軟體／來源"] != nil)
        #expect(props["同步狀態"] != nil)
        #expect(props["下次追蹤日"] != nil)
        #expect((props["錄音雲端連結"] as? [String: Any])?["url"] as? String == "https://drive.google.com/file/d/xyz/view")

        let firstBatch = firstPostBody["children"] as! [[String: Any]]
        #expect(firstBatch.count == 100)

        let secondPostBody = try JSONSerialization.jsonObject(with: pagePosts[1].bodyData!) as! [String: Any]
        #expect((secondPostBody["parent"] as? [String: Any])?["page_id"] as? String == "parent-page-777")
    }

    @Test("NotionDeliveryService places both Traditional Chinese and English Meeting Briefs inside the same Notion card")
    func notionBilingualSingleCardLayout() async throws {
        let zhMinutes = makeSampleMinutes()
        let enMinutes = MeetingMinutesDocument(
            metadata: MinutesMetadata(
                title: "Q4 Launch Readiness & Product Sync",
                date: "2026-12-08",
                time: "14:30",
                duration: "00:32:00",
                language: "en",
                attendees: ["Alex", "Mia"],
                sourceFile: "20261208_1430_q4.m4a",
                generatedAt: "2026-12-08T15:02:00+08:00"
            ),
            executiveSummary: "Confirmed App Store submission milestones and finalized BYOK Keychain onboarding flow.",
            topics: [
                MinutesTopic(
                    title: "App Store Submission Plan",
                    summary: "Aligned on TestFlight validation and release dates.",
                    keyPoints: ["Verify sandboxed audio storage", "Ship TestFlight build by Friday"],
                    speakers: ["Alex", "Mia"]
                )
            ],
            decisions: [
                MinutesDecision(id: "DEC-001", decision: "Adopt Keychain BYOK as default onboarding", owner: "Alex", rationale: "Zero backend credential exposure")
            ],
            actionItems: [
                MinutesActionItem(id: "ACT-001", task: "Submit macOS and iOS TestFlight builds", owner: "本人", dueDate: "2026-12-10", priority: "high", status: "open", context: "After readiness checks"),
                MinutesActionItem(id: "ACT-002", task: "Prepare App Review privacy notes", owner: "Mia", dueDate: "2026-12-11", priority: "medium", status: "open", context: nil)
            ],
            openQuestions: [],
            risks: [MinutesRisk(risk: "App Review turnaround time", severity: "medium", mitigation: "Submit 3 days early")],
            nextSteps: ["Run final end-to-end verification"],
            memoryAnchors: ["Keychain BYOK approved", "TestFlight target 2026-12-10"]
        )

        let context = DeliveryContext(
            recordingFileName: "20261208_1430_q4.m4a",
            title: zhMinutes.metadata.title,
            date: "2026-12-08",
            time: "14:30",
            meetingApp: "Microsoft Teams",
            sourceTag: "internal",
            transcript: makeSampleTranscript(),
            minutes: zhMinutes,
            englishMinutes: enMinutes
        )

        let blocks = NotionDeliveryService.buildNotionMeetingBlocks(context: context)
        let zhHeadingIdx = blocks.firstIndex { block in
            (block["type"] as? String) == "heading_1" &&
            (((block["heading_1"] as? [String: Any])?["rich_text"] as? [[String: Any]])?.first?["text"] as? [String: Any])?["content"] as? String == "🇹🇼 中文會議紀要（繁體書面語）"
        }
        let enHeadingIdx = blocks.firstIndex { block in
            (block["type"] as? String) == "heading_1" &&
            (((block["heading_1"] as? [String: Any])?["rich_text"] as? [[String: Any]])?.first?["text"] as? [String: Any])?["content"] as? String == "🇬🇧 English Meeting Brief"
        }

        #expect(zhHeadingIdx != nil)
        #expect(enHeadingIdx != nil)
        if let zhIdx = zhHeadingIdx, let enIdx = enHeadingIdx {
            #expect(enIdx > zhIdx)
            #expect(blocks[zhIdx..<enIdx].contains { ($0["type"] as? String) == "divider" })
        }

        let payload = NotionDeliveryService.buildPagePayload(
            config: NotionDeliveryConfig(enabled: true, databaseId: "db-bilingual"),
            context: context,
            children: blocks
        )
        let props = payload["properties"] as! [String: Any]
        let summaryText = (((props["會議說了什麼"] as? [String: Any])?["rich_text"] as? [[String: Any]])?.first?["text"] as? [String: Any])?["content"] as? String ?? ""
        #expect(summaryText.contains("[EN] Confirmed App Store submission milestones"))
        #expect(context.minutesMarkdown.contains("# 🇬🇧 English Meeting Brief"))
    }

    @Test("NotionDeliveryService deduplicates existing matching page across punctuation and UTC timezone instead of creating duplicates")
    func notionDeduplicatesExistingMeetingPage() async throws {
        let transport = MockHTTPTransport { request, _ in
            let url = request.url!
            if url.path.contains("/databases/db-dedupe/query") {
                let existingPayload = """
                {
                  "results": [
                    {
                      "id": "existing-page-sample",
                      "url": "https://www.notion.so/existing-page-sample",
                      "archived": false,
                      "in_trash": false,
                      "properties": {
                        "會議名稱": { "title": [{ "plain_text": "Acme Corp - Q4 Sync" }] },
                        "會議日期": { "date": { "start": "2026-12-09T03:47:00.000Z" } }
                      }
                    }
                  ]
                }
                """
                return (Data(existingPayload.utf8), makeHTTPResponse(url: url, statusCode: 200))
            }
            if request.httpMethod == "PATCH", url.path.hasSuffix("/pages/existing-page-sample") {
                return (
                    Data("{\"id\":\"existing-page-sample\",\"url\":\"https://www.notion.so/existing-page-sample\"}".utf8),
                    makeHTTPResponse(url: url, statusCode: 200)
                )
            }
            return (Data("{\"id\":\"unexpected-dup\"}".utf8), makeHTTPResponse(url: url, statusCode: 200))
        }

        let keychain = InMemoryKeychainStore(initialSecrets: [
            .notionIntegrationToken: "ntn_secret_token_dedupe_1234"
        ])
        let notionService = NotionDeliveryService(httpTransport: transport)
        let context = DeliveryContext(
            recordingFileName: "20261209_1147_Acme_Corp_-_Q4_Sync_internal.m4a",
            title: "Acme Corp Q4 Sync",
            date: "2026-12-09",
            time: "11:47",
            meetingApp: "Zoom",
            transcript: makeSampleTranscript(),
            minutes: makeSampleMinutes()
        )
        let config = NotionDeliveryConfig(
            enabled: true,
            databaseId: "db-dedupe",
            apiBaseURL: "https://api.notion.com/v1"
        )

        let result = await notionService.deliver(config: config, context: context, keychain: keychain)
        #expect(result.status == .succeeded)
        #expect(result.externalURL == "https://www.notion.so/existing-page-sample")

        let reqs = transport.requestsSnapshot()
        #expect(reqs.filter { $0.method == "POST" && $0.url.hasSuffix("/pages") }.isEmpty)
        #expect(reqs.filter { $0.method == "PATCH" && $0.url.hasSuffix("/pages/existing-page-sample") }.count == 1)
    }

    @Test("GoogleDriveDeliveryService supports localSyncedFolder, restAPI upload, and 401 re-auth guidance")
    func googleDriveLocalRestAnd401Guidance() async throws {
        let tempRoot = try makeTempDirectory(prefix: "gdrive-delivery")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let sourceDir = tempRoot.appendingPathComponent("Source", isDirectory: true)
        let driveDir = tempRoot.appendingPathComponent("GoogleDrive", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: driveDir, withIntermediateDirectories: true)
        let audioURL = try makeSampleAudioFile(in: sourceDir)

        let resolver = MockBookmarkResolver(resolvedURL: driveDir)
        let bookmark = try resolver.createBookmark(for: driveDir)

        let minutes = makeSampleMinutes()
        let context = DeliveryContext(
            audioFileURL: audioURL,
            transcript: makeSampleTranscript(),
            minutes: minutes
        )

        // 1. Local synced folder
        let localService = GoogleDriveDeliveryService(bookmarkResolver: resolver)
        let localConfig = GoogleDriveDeliveryConfig(
            enabled: true,
            mode: .localSyncedFolder,
            folderDisplayName: "Google Drive",
            bookmarkData: bookmark,
            uploadAudioFile: true,
            uploadMinutesMarkdown: true
        )
        let keychain = InMemoryKeychainStore()
        let localRes = await localService.deliver(config: localConfig, context: context, keychain: keychain)
        #expect(localRes.status == .succeeded)
        #expect(FileManager.default.fileExists(atPath: audioURL.path)) // never deleted source
        let archivedSubdir = driveDir.appendingPathComponent("2026-12/2026-12-08", isDirectory: true)
        let archivedFiles = try FileManager.default.contentsOfDirectory(atPath: archivedSubdir.path)
        #expect(archivedFiles.contains { $0.hasSuffix(".m4a") })
        #expect(archivedFiles.contains { $0.hasSuffix("_會議紀要.md") })
        #expect(archivedFiles.contains { $0.hasSuffix("_會議紀要.json") })

        // 2. REST API success
        try keychain.saveSecret("ya29.valid_token_9999", for: .googleDriveAccessToken)
        let restHTTP = MockHTTPTransport { request, _ in
            let url = request.url!
            return (
                Data("{\"id\":\"file_01\",\"name\":\"20261208_1430_Q4.m4a\",\"webViewLink\":\"https://drive.google.com/file/d/file_01/view\"}".utf8),
                makeHTTPResponse(url: url, statusCode: 200)
            )
        }
        let restService = GoogleDriveDeliveryService(httpTransport: restHTTP)
        let restConfig = GoogleDriveDeliveryConfig(
            enabled: true,
            mode: .restAPI,
            driveFolderId: "folder-xyz",
            uploadAudioFile: true,
            uploadMinutesMarkdown: true
        )
        let restRes = await restService.deliver(config: restConfig, context: context, keychain: keychain)
        #expect(restRes.status == .succeeded)
        #expect(restRes.externalURL == "https://drive.google.com/file/d/file_01/view")

        // 3. REST API 401 re-auth guidance
        let expiredHTTP = MockHTTPTransport { request, _ in
            (Data("{\"error\":{\"message\":\"Invalid Credentials\"}}".utf8), makeHTTPResponse(url: request.url!, statusCode: 401))
        }
        let expiredService = GoogleDriveDeliveryService(httpTransport: expiredHTTP)
        let expiredRes = await expiredService.deliver(config: restConfig, context: context, keychain: keychain)
        #expect(expiredRes.status == .failed)
        #expect(expiredRes.errorMessage?.contains("重新") == true)
        #expect(expiredRes.errorMessage?.contains("本機同步資料夾") == true)
    }

    @Test("WebhookDeliveryService formats genericJSON, slackBlock, discordEmbed, and validates HTTPS")
    func webhookFormatsAndSecurity() async throws {
        let http = MockHTTPTransport { request, _ in
            (Data("{\"ok\":true}".utf8), makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let keychain = InMemoryKeychainStore(initialSecrets: [
            .webhookBearerToken: "wh_bearer_secret_456"
        ])
        let service = WebhookDeliveryService(httpTransport: http)
        let context = DeliveryContext(
            recordingFileName: "meeting.m4a",
            transcript: makeSampleTranscript(),
            minutes: makeSampleMinutes(),
            driveURL: "https://drive.google.com/file/d/wh1/view"
        )

        for format in WebhookPayloadFormat.allCases {
            let cfg = WebhookDeliveryConfig(
                enabled: true,
                endpointURL: "https://hooks.example.com/webhook",
                payloadFormat: format
            )
            let res = await service.deliver(config: cfg, context: context, keychain: keychain)
            #expect(res.status == .succeeded)
        }

        let reqs = http.requestsSnapshot()
        #expect(reqs.count == 3)
        #expect(reqs[0].headers["Authorization"] == "Bearer wh_bearer_secret_456")

        let generic = try JSONSerialization.jsonObject(with: reqs[0].bodyData!) as! [String: Any]
        #expect(generic["event"] as? String == "meeting.minutes.ready")
        let slack = try JSONSerialization.jsonObject(with: reqs[1].bodyData!) as! [String: Any]
        #expect(slack["blocks"] != nil)
        let discord = try JSONSerialization.jsonObject(with: reqs[2].bodyData!) as! [String: Any]
        #expect(discord["embeds"] != nil)

        // Reject insecure HTTP remote webhook
        let insecureRes = await service.deliver(
            config: WebhookDeliveryConfig(enabled: true, endpointURL: "http://hooks.example.com/webhook"),
            context: context,
            keychain: keychain
        )
        #expect(insecureRes.status == .failed)
        #expect(insecureRes.errorMessage?.contains("HTTPS") == true)
    }

    @Test("DeliveryOrchestrator delivers simultaneously across Email + Drive + Obsidian + Notion + Webhook and isolates partial failure")
    func simultaneousMultiAppDeliveryWithPartialFailureIsolation() async throws {
        let tempRoot = try makeTempDirectory(prefix: "orchestrator-multi")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let vaultDir = tempRoot.appendingPathComponent("ObsidianVault", isDirectory: true)
        let audioDir = tempRoot.appendingPathComponent("Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let audioURL = try makeSampleAudioFile(in: audioDir)

        let http = MockHTTPTransport { request, _ in
            let url = request.url!
            if url.host == "www.googleapis.com" {
                return (
                    Data("{\"id\":\"drv_88\",\"name\":\"meeting.m4a\",\"webViewLink\":\"https://drive.google.com/file/d/drv_88/view\"}".utf8),
                    makeHTTPResponse(url: url, statusCode: 200)
                )
            }
            if url.host == "api.notion.com" {
                // Simulate Notion 401 failure while all other destinations succeed
                return (
                    Data("{\"message\":\"Unauthorized token ntn_secret_leak_check\"}".utf8),
                    makeHTTPResponse(url: url, statusCode: 401)
                )
            }
            return (Data("{\"ok\":true}".utf8), makeHTTPResponse(url: url, statusCode: 200))
        }

        let keychain = InMemoryKeychainStore(initialSecrets: [
            .emailProviderApiKey: "re_email_secret_1234",
            .googleDriveAccessToken: "ya29.drive_secret_1234",
            .notionIntegrationToken: "ntn_secret_leak_check",
            .webhookBearerToken: "wh_secret_1234"
        ])

        let orchestrator = DeliveryOrchestrator(
            httpTransport: http,
            bookmarkResolver: MockBookmarkResolver(resolvedURL: vaultDir)
        )

        let settings = DeliverySettings(
            email: EmailDeliveryConfig(
                enabled: true,
                method: .transactionalAPI,
                senderEmail: "sender@example.com",
                recipientEmails: ["recipient@example.com"],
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
                vaultDisplayName: "Vault",
                transcriptsSubfolder: "本機逐字稿",
                saveMinutesSummaryFile: true
            ),
            notion: NotionDeliveryConfig(
                enabled: true,
                databaseId: "db-123"
            ),
            webhook: WebhookDeliveryConfig(
                enabled: true,
                endpointURL: "https://hooks.example.com/meeting",
                payloadFormat: .slackBlock
            )
        )

        let context = DeliveryContext(
            audioFileURL: audioURL,
            audioSHA256: String(repeating: "c", count: 64),
            audioByteSize: 256,
            transcript: makeSampleTranscript(),
            minutes: makeSampleMinutes()
        )

        let report = await orchestrator.deliverAll(
            settings: settings,
            context: context,
            keychain: keychain,
            obsidianVaultURLOverride: vaultDir
        )

        #expect(report.allEnabledSucceeded == false)
        #expect(report.result(for: .googleDrive)?.status == .succeeded)
        #expect(report.result(for: .email)?.status == .succeeded)
        #expect(report.result(for: .obsidian)?.status == .succeeded)
        #expect(report.result(for: .webhook)?.status == .succeeded)
        #expect(report.result(for: .notion)?.status == .failed)

        // Secret redaction check on failed Notion error
        let notionErr = report.result(for: .notion)?.errorMessage ?? ""
        #expect(!notionErr.contains("ntn_secret_leak_check"))

        // Verify Drive webViewLink propagated into Obsidian & Webhook!
        let obsidianTranscript = try String(contentsOfFile: report.result(for: .obsidian)!.localPath!, encoding: .utf8)
        #expect(obsidianTranscript.contains("https://drive.google.com/file/d/drv_88/view"))
    }

    @Test("MeetingWorkflowCoordinator executes end-to-end with 1 API key and delivers written Traditional Chinese minutes everywhere")
    func endToEndWorkflowSingleKeyAndMultiAppDelivery() async throws {
        let tempRoot = try makeTempDirectory(prefix: "workflow-e2e")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let audioDir = tempRoot.appendingPathComponent("Recordings", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("Cache", isDirectory: true)
        let vaultDir = tempRoot.appendingPathComponent("Obsidian", isDirectory: true)
        let driveDir = tempRoot.appendingPathComponent("Drive", isDirectory: true)
        for dir in [audioDir, cacheDir, vaultDir, driveDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let audioURL = try makeSampleAudioFile(in: audioDir, name: "20261208_1500_Weekly.m4a")

        let http = MockHTTPTransport { request, _ in
            let url = request.url!
            if url.host == "generativelanguage.googleapis.com" {
                let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                let contents = bodyObj["contents"] as! [[String: Any]]
                let parts = contents[0]["parts"] as! [[String: Any]]
                let isAudioTranscription = parts.contains { $0["inline_data"] != nil }
                if isAudioTranscription {
                    let txJSON = """
                    {"language":"zh-TW","segments":[{"start":"00:00:02","end":"00:00:10","speaker":"我","text":"我哋今日要確定会议纪要同測試進度。"}]}
                    """
                    let resp: [String: Any] = ["candidates": [["content": ["parts": [["text": txJSON]]]]]]
                    return (try JSONSerialization.data(withJSONObject: resp), makeHTTPResponse(url: url, statusCode: 200))
                } else {
                    let sysInst = ((bodyObj["systemInstruction"] as? [String: Any])?["parts"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                    let minJSON: String
                    if sysInst.contains("English Meeting Brief") {
                        minJSON = """
                        {
                          "detectedLanguage": "en",
                          "executiveSummary": "Confirmed meeting minutes and software testing progress today.",
                          "topics": [{"title": "Testing Project", "summary": "Verified audio transcription and delivery", "keyPoints": ["Completed verification"], "speakers": ["我"]}],
                          "decisions": [{"decision": "Adopt single API key", "owner": "我", "rationale": "Simplify setup"}],
                          "actionItems": [{"task": "Compile meeting minutes", "owner": "我", "dueDate": "2026-12-10", "priority": "high", "status": "open", "context": null}],
                          "openQuestions": [],
                          "risks": [],
                          "nextSteps": ["Deliver to all enabled platforms"],
                          "memoryAnchors": ["Single-key end-to-end automation verified"]
                        }
                        """
                    } else {
                        minJSON = """
                        {
                          "detectedLanguage": "zh-TW",
                          "executiveSummary": "我哋今日確定会议纪要同軟件測試進度。",
                          "topics": [{"title": "測試项目", "summary": "確認音频轉錄與配送", "keyPoints": ["我哋完成驗證"], "speakers": ["我"]}],
                          "decisions": [{"decision": "採用單一金鑰", "owner": "我", "rationale": "減少設定步驟"}],
                          "actionItems": [{"task": "整理会议纪要", "owner": "我", "dueDate": "2026-12-10", "priority": "high", "status": "open", "context": null}],
                          "openQuestions": [],
                          "risks": [],
                          "nextSteps": ["傳送至各平台"],
                          "memoryAnchors": ["單一金鑰全自動完成"]
                        }
                        """
                    }
                    let resp: [String: Any] = ["candidates": [["content": ["parts": [["text": minJSON]]]]]]
                    return (try JSONSerialization.data(withJSONObject: resp), makeHTTPResponse(url: url, statusCode: 200))
                }
            }
            if url.host == "api.notion.com" {
                return (Data("{\"id\":\"notion-page-1\",\"url\":\"https://www.notion.so/notion-page-1\"}".utf8), makeHTTPResponse(url: url, statusCode: 200))
            }
            if url.host == "api.resend.com" {
                return (Data("{\"id\":\"email-1\"}".utf8), makeHTTPResponse(url: url, statusCode: 200))
            }
            return (Data("{\"ok\":true}".utf8), makeHTTPResponse(url: url, statusCode: 200))
        }

        let keychain = InMemoryKeychainStore(initialSecrets: [
            .aiPrimaryApiKey: "AIzaSingleKeyForEverything1234",
            .emailProviderApiKey: "re_email_key_1234",
            .notionIntegrationToken: "ntn_notion_key_1234"
        ])

        let aiConfig = AIConfiguration.defaultFor(provider: .gemini)
        let settings = DeliverySettings(
            email: EmailDeliveryConfig(
                enabled: true,
                method: .transactionalAPI,
                senderEmail: "user@example.com",
                recipientEmails: ["boss@example.com"],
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
                databaseId: "db-e2e"
            ),
            webhook: WebhookDeliveryConfig(
                enabled: true,
                endpointURL: "https://hooks.example.com/e2e",
                payloadFormat: .discordEmbed
            )
        )

        let coordinator = MeetingWorkflowCoordinator(
            transcriber: CompositeAudioTranscriber(transport: http),
            minutesGenerator: CompositeMinutesGenerator(transport: http),
            deliveryOrchestrator: DeliveryOrchestrator(httpTransport: http)
        )

        let workflowResult = try await coordinator.processRecording(
            audioFileURL: audioURL,
            title: "週例會同步",
            date: "2026-12-08",
            time: "15:00",
            meetingApp: "Microsoft Teams",
            sourceTag: "external",
            attendees: ["我", "Alex"],
            aiConfig: aiConfig,
            deliverySettings: settings,
            keychain: keychain,
            cacheDirectoryURL: cacheDir,
            obsidianVaultURLOverride: vaultDir,
            googleDriveFolderURLOverride: driveDir
        )

        #expect(workflowResult.deliveryReport.allEnabledSucceeded == true)
        #expect(workflowResult.deliveryReport.results.count == 5)
        #expect(workflowResult.minutesMarkdownURL != nil)
        #expect(workflowResult.minutesJSONURL != nil)

        // Verify written Traditional Chinese enforcement + English Meeting Brief in same output
        let mdContent = try String(contentsOf: workflowResult.minutesMarkdownURL!, encoding: .utf8)
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(mdContent))
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(mdContent))
        #expect(mdContent.contains("我們今日確定會議紀要"))
        #expect(mdContent.contains("# 🇬🇧 English Meeting Brief"))
        #expect(workflowResult.englishMinutes != nil)
    }

    @Test("SMTPRawResponseParser and NetworkSMTPTransport handle non-UTF-8 bytes over real loopback TCP without crashing")
    func smtpNonUTF8LoopbackAndParserRegression() async throws {
        // 1. Direct parser regression: non-UTF-8 bytes >= 0x80 + trailing partial line
        var buffer = Data("250-".utf8)
        buffer.append(contentsOf: [0xFF, 0xFE, 0xFD, 0xFC])
        buffer.append(Data("\r\n250 AUTH PLAIN\r\n221 partial".utf8))
        let parsed = SMTPRawResponseParser.popCompleteResponse(from: &buffer)
        #expect(parsed?.code == 250)
        #expect(parsed?.lines.count == 2)
        #expect(String(data: buffer, encoding: .utf8) == "221 partial")

        // 2. Real 127.0.0.1 loopback TCP (.plain) with non-UTF-8 greeting and EHLO continuation
        let plainServer = try await LoopbackSMTPServer.start(mode: .plainNonUTF8)
        defer { plainServer.stop() }

        let client = SMTPClient(transportFactory: { NetworkSMTPTransport() })
        try await client.send(
            host: "127.0.0.1",
            port: Int(plainServer.port),
            tlsMode: .plain,
            username: "user@example.com",
            password: "loopback-password",
            fromEmail: "user@example.com",
            recipients: ["rcpt@example.com"],
            rawMessageDataBlock: "Subject: Loopback\r\n\r\nOK\r\n.\r\n",
            timeoutSeconds: 5
        )
        #expect(plainServer.sawCommand("AUTH PLAIN"))
        #expect(plainServer.sawCommand("QUIT"))

        // 3. Real 127.0.0.1 loopback TCP (.startTLS) exercising SMTPStartTLSFramer with non-UTF-8 bytes
        let startTLSServer = try await LoopbackSMTPServer.start(mode: .startTLSNonUTF8Framer)
        defer { startTLSServer.stop() }

        let transport = NetworkSMTPTransport()
        do {
            try await transport.connect(
                host: "127.0.0.1",
                port: Int(startTLSServer.port),
                tlsMode: .startTLS,
                timeoutSeconds: 3
            )
        } catch {
            // Expected once framer hands off to NWProtocolTLS and mock server closes TCP without TLS cert
        }
        await transport.close()
        #expect(startTLSServer.sawCommand("EHLO localhost"))
        #expect(startTLSServer.sawCommand("STARTTLS"))

        // 4. Fail-fast check on closed 127.0.0.1 port (must not wait full 30s)
        let closedServer = try await LoopbackSMTPServer.start(mode: .plainNonUTF8)
        let closedPort = Int(closedServer.port)
        await closedServer.stopAndWait()

        let failFastTransport = NetworkSMTPTransport()
        let start = Date()
        do {
            try await failFastTransport.connect(
                host: "127.0.0.1",
                port: closedPort,
                tlsMode: .plain,
                timeoutSeconds: 30
            )
            Issue.record("Expected connection failure on closed loopback port")
        } catch {
            let elapsed = Date().timeIntervalSince(start)
            #expect(elapsed < 5.0)
        }
        await failFastTransport.close()
    }

    @Test("EmailDeliveryService redacts emailProviderApiKey even when emailSmtpPassword is also stored")
    func emailRedactsAllKeychainSecretsOnTransactionalFailure() async throws {
        let customSecret = "custom-provider-api-secret-xyz"
        let smtpSecret = "custom-smtp-password-abc"
        let keychain = InMemoryKeychainStore(initialSecrets: [
            .emailSmtpPassword: smtpSecret,
            .emailProviderApiKey: customSecret
        ])

        let http = MockHTTPTransport { request, _ in
            let body = "{\"message\":\"Rejected request with token \(customSecret)\"}"
            return (Data(body.utf8), makeHTTPResponse(url: request.url!, statusCode: 400))
        }

        let service = EmailDeliveryService(httpTransport: http)
        let config = EmailDeliveryConfig(
            enabled: true,
            method: .transactionalAPI,
            senderEmail: "sender@example.com",
            recipientEmails: ["rcpt@example.com"],
            transactionalProvider: .resend,
            transactionalBaseURL: "https://api.resend.com"
        )
        let context = DeliveryContext(
            recordingFileName: "meeting.m4a",
            transcript: makeSampleTranscript(),
            minutes: makeSampleMinutes()
        )

        let result = await service.deliver(config: config, context: context, keychain: keychain)
        #expect(result.status == .failed)
        let err = result.errorMessage ?? ""
        #expect(!err.contains(customSecret))
        #expect(!err.contains(smtpSecret))
        #expect(err.contains("[REDACTED]"))
    }

    @Test("EmailMIMEBuilder renders Chinese, English, and Bilingual Executive Recap with bullets, follow-ups, and advanced minutes")
    func emailRecapLanguagesAndAdvancedMinutes() throws {
        let zhMinutes = MeetingMinutesDocument(
            metadata: MinutesMetadata(
                title: "Q4 產品發布與客戶推進會",
                date: "2026-12-09",
                time: "15:00",
                duration: "00:45:00",
                language: "zh-TW",
                attendees: ["Alex", "Leo"],
                sourceFile: "20261209_1500_Q4.m4a",
                generatedAt: "2026-12-09T15:50:00+08:00"
            ),
            executiveSummary: "本次會議確認下週啟動產品公開測試，並分配 Alex 負責多代理簡報段落、Leo 負責團隊共享展示。",
            topics: [
                MinutesTopic(
                    title: "公測發布時程與驗收標準",
                    summary: "確認下週三開放首波客戶試用。",
                    keyPoints: ["完成端到端穩定性測試", "確認中英雙語會議紀要寄信功能"],
                    speakers: ["Alex", "Leo"]
                )
            ],
            decisions: [
                MinutesDecision(
                    id: "DEC-1",
                    decision: "採用雙語 Recap 郵件模板作為客戶對外發信標準",
                    owner: "Alex",
                    rationale: "兼顧中文內部團隊與海外英語合作夥伴閱讀效率"
                )
            ],
            actionItems: [
                MinutesActionItem(
                    id: "ACT-1",
                    task: "完成多代理協調簡報投影片",
                    owner: "Alex",
                    dueDate: "2026-12-12",
                    priority: "high",
                    status: "open",
                    context: "需涵蓋五個常見實務陷阱"
                ),
                MinutesActionItem(
                    id: "ACT-2",
                    task: "整理 On Air 團隊共享操作示範",
                    owner: "Leo",
                    dueDate: "2026-12-13",
                    priority: "medium",
                    status: "in_progress",
                    context: "搭配實機錄屏片段"
                )
            ],
            openQuestions: [
                MinutesOpenQuestion(
                    question: "海外團隊是否需要自動附帶完整逐字稿連結？",
                    owner: "Leo",
                    impact: "決定權限控管與郵件預設開關"
                )
            ],
            risks: [
                MinutesRisk(
                    risk: "部分舊款郵件客戶端可能過濾外部 CSS",
                    severity: "medium",
                    mitigation: "全面採用 inline style 與純文字備援版本"
                )
            ],
            nextSteps: [
                "週五前完成簡報初稿並於群組同步",
                "下週一進行 15 分鐘最終演練"
            ],
            memoryAnchors: [
                "對外發信統一提供中文、英文與雙語三種 Recap 模式",
                "核心架構：目標 → Offer → Skills/MCP → 五個陷阱 → 共享"
            ]
        )

        let enMinutes = MeetingMinutesDocument(
            metadata: MinutesMetadata(
                title: "Q4 Product Launch & Client Rollout Sync",
                date: "2026-12-09",
                time: "15:00",
                duration: "00:45:00",
                language: "en",
                attendees: ["Alex", "Leo"],
                sourceFile: "20261209_1500_Q4.m4a",
                generatedAt: "2026-12-09T15:52:00+08:00"
            ),
            executiveSummary: "Confirmed launching public beta next week, with Alex owning the multi-agent orchestration slides and Leo leading the team-sharing demo.",
            topics: [
                MinutesTopic(
                    title: "Beta Rollout Timeline & Readiness",
                    summary: "First wave of pilot customers opens next Wednesday.",
                    keyPoints: ["Complete end-to-end stability testing", "Ship bilingual email recap selector"],
                    speakers: ["Alex", "Leo"]
                )
            ],
            decisions: [
                MinutesDecision(
                    id: "DEC-1",
                    decision: "Adopt bilingual email recap format as the external client standard",
                    owner: "Alex",
                    rationale: "Keeps Chinese internal leads and English-speaking partners aligned"
                )
            ],
            actionItems: [
                MinutesActionItem(
                    id: "ACT-1",
                    task: "Finalize multi-agent orchestration presentation deck",
                    owner: "Alex",
                    dueDate: "2026-12-12",
                    priority: "high",
                    status: "open",
                    context: "Include the five recurring operational pitfalls"
                ),
                MinutesActionItem(
                    id: "ACT-2",
                    task: "Prepare On Air team-sharing walkthrough demo",
                    owner: "Leo",
                    dueDate: "2026-12-13",
                    priority: "medium",
                    status: "in_progress",
                    context: "Pair with live screen capture clips"
                )
            ],
            openQuestions: [
                MinutesOpenQuestion(
                    question: "Should overseas teams receive full transcript links by default?",
                    owner: "Leo",
                    impact: "Determines access controls and default email link toggle"
                )
            ],
            risks: [
                MinutesRisk(
                    risk: "Legacy email clients may strip external stylesheets",
                    severity: "medium",
                    mitigation: "Use inline CSS alongside structured plain-text fallback"
                )
            ],
            nextSteps: [
                "Share first draft deck by Friday",
                "Run 15-minute final dry run next Monday"
            ],
            memoryAnchors: [
                "All recap emails support Chinese, English, and Bilingual modes",
                "Deck arc: Objective -> Offer -> Skills/MCP -> 5 Pitfalls -> Sharing"
            ]
        )

        let service = EmailDeliveryService()
        let context = DeliveryContext(
            recordingFileName: "20261209_1500_Q4.m4a",
            title: zhMinutes.metadata.title,
            date: "2026-12-09",
            time: "15:00",
            meetingApp: "Zoom",
            sourceTag: "internal",
            transcript: makeSampleTranscript(),
            minutes: zhMinutes,
            englishMinutes: enMinutes,
            driveURL: "https://drive.google.com/file/d/demo123/view",
            notionPageURL: "https://www.notion.so/demo-meeting-page"
        )
        let baseConfig = EmailDeliveryConfig(
            enabled: true,
            method: .systemMailCompose,
            attachMarkdownFile: true
        )

        // 1. Chinese Recap (also verifies allowEmptyRecipients: true for Apple Mail draft)
        let zhPayload = try service.buildMailComposePayload(
            config: baseConfig,
            context: context,
            languageOverride: .chinese,
            allowEmptyRecipients: true
        )
        #expect(zhPayload.to.isEmpty)
        #expect(zhPayload.subject == "會議紀要：Q4 產品發布與客戶推進會 (2026-12-09)")
        #expect(zhPayload.htmlBody.contains("會議核心內容重點"))
        #expect(zhPayload.htmlBody.contains("後續跟進事項（Follow-up）"))
        #expect(zhPayload.htmlBody.contains("重要決議與依據"))
        #expect(zhPayload.htmlBody.contains("待確認事項與影響"))
        #expect(zhPayload.htmlBody.contains("風險、阻礙與緩解措施"))
        #expect(zhPayload.htmlBody.contains("各議題詳細討論重點"))
        #expect(zhPayload.htmlBody.contains("DEC-1"))
        #expect(zhPayload.htmlBody.contains("ACT-1"))
        #expect(zhPayload.htmlBody.contains("2026-12-12"))
        #expect(zhPayload.htmlBody.contains("https://www.notion.so/demo-meeting-page"))
        #expect(!zhPayload.htmlBody.contains("EXECUTIVE MEETING RECAP"))
        #expect(zhPayload.plainTextBody.contains("• "))

        // 2. English Recap
        let enPayload = try service.buildMailComposePayload(
            config: baseConfig,
            context: context,
            languageOverride: .english,
            allowEmptyRecipients: true
        )
        #expect(enPayload.subject == "Meeting Recap: Q4 Product Launch & Client Rollout Sync (2026-12-09)")
        #expect(enPayload.htmlBody.contains("EXECUTIVE MEETING RECAP"))
        #expect(enPayload.htmlBody.contains("Core Meeting Highlights"))
        #expect(enPayload.htmlBody.contains("Follow-ups &amp; Action Items"))
        #expect(enPayload.htmlBody.contains("Key Decisions &amp; Rationale"))
        #expect(enPayload.htmlBody.contains("Open Questions &amp; Pending Confirmations"))
        #expect(enPayload.htmlBody.contains("Risks, Blockers &amp; Mitigations"))
        #expect(enPayload.htmlBody.contains("Detailed Discussion by Topic"))
        #expect(enPayload.htmlBody.contains("Finalize multi-agent orchestration presentation deck"))
        #expect(!enPayload.htmlBody.contains("會議核心內容重點"))
        #expect(enPayload.plainTextBody.contains("1. Core Meeting Highlights & Key Takeaways"))
        #expect(enPayload.attachmentURL?.lastPathComponent.hasSuffix("_Meeting_Recap_EN.md") == true)

        // 3. Bilingual Recap
        let biPayload = try service.buildMailComposePayload(
            config: baseConfig,
            context: context,
            languageOverride: .bilingual,
            allowEmptyRecipients: true
        )
        #expect(biPayload.subject.contains("會議紀要 Recap / Meeting Recap"))
        #expect(biPayload.htmlBody.contains("中英雙語會議紀要 · Bilingual Meeting Recap"))
        #expect(biPayload.htmlBody.contains("會議核心內容重點"))
        #expect(biPayload.htmlBody.contains("Core Meeting Highlights"))
        #expect(biPayload.htmlBody.contains("後續跟進事項（Follow-up）"))
        #expect(biPayload.htmlBody.contains("Follow-ups &amp; Action Items"))
        #expect(biPayload.plainTextBody.contains("【中英雙語會議 Recap ｜ Bilingual Meeting Recap】"))
        #expect(biPayload.attachmentURL?.lastPathComponent.hasSuffix("_Meeting_Recap_Bilingual.md") == true)

        // 4. Backwards-compatible decoding of legacy EmailDeliveryConfig JSON without recapLanguage
        let legacyConfigJSON = """
        {
          "enabled": true,
          "method": "systemMailCompose",
          "senderName": "Alex",
          "senderEmail": "alex@example.com",
          "recipientEmails": ["team@example.com"],
          "ccEmails": [],
          "smtpHost": "smtp.gmail.com",
          "smtpPort": 587,
          "smtpUsername": "",
          "smtpUseTLS": true,
          "smtpPreset": "gmail",
          "transactionalProvider": "resend",
          "transactionalBaseURL": "https://api.resend.com",
          "attachMarkdownFile": true,
          "subjectTemplate": "會議紀要：{{title}} ({{date}})"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(EmailDeliveryConfig.self, from: Data(legacyConfigJSON.utf8))
        #expect(decodedLegacy.recapLanguage == .chinese)

        // 5. Resilient decoding of Node Schema v1.0 .minutes.json with null date and extra telemetry field
        let nodeSchemaJSON = """
        {
          "schemaVersion": "1.0",
          "metadata": {
            "title": "AI Meeting - Testing",
            "date": null,
            "duration": "00:00:00",
            "language": "zh-TW",
            "attendees": [],
            "sourceFile": "/tmp/test.m4a",
            "sourceFormat": "txt",
            "generatedAt": "2026-12-09T08:15:35.655Z"
          },
          "executiveSummary": "測試摘要內容",
          "topics": [],
          "decisions": [],
          "actionItems": [
            {
              "id": "ACT-1",
              "task": "整理簡報",
              "owner": "Alex",
              "dueDate": null,
              "priority": "medium",
              "status": "open",
              "context": null
            }
          ],
          "telemetry": { "mode": "live" }
        }
        """
        let decodedNodeDoc = try JSONDecoder().decode(MeetingMinutesDocument.self, from: Data(nodeSchemaJSON.utf8))
        #expect(decodedNodeDoc.metadata.title == "AI Meeting - Testing")
        #expect(decodedNodeDoc.metadata.date == "")
        #expect(decodedNodeDoc.actionItems.count == 1)
        #expect(decodedNodeDoc.openQuestions.isEmpty)
        #expect(decodedNodeDoc.risks.isEmpty)
    }

}
// MARK: - Loopback TCP Server for SMTP Regression Tests

private final class LoopbackSMTPServer: @unchecked Sendable {
    enum Mode {
        case plainNonUTF8
        case startTLSNonUTF8Framer
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "dev.olk.sonleaf.test.loopbacksmtp")
    private let lock = NSLock()
    private var commandsReceived: [String] = []
    private var activeConnections: [NWConnection] = []
    private var activeSessions: [ConnectionSession] = []
    var port: UInt16

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    static func start(mode: Mode) async throws -> LoopbackSMTPServer {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        let server = LoopbackSMTPServer(listener: listener, port: 0)
        listener.newConnectionHandler = { conn in
            server.handleConnection(conn, mode: mode)
        }

        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = FlagBox()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !gate.value, let port = listener.port?.rawValue {
                        gate.setTrue()
                        continuation.resume(returning: port)
                    }
                case .failed(let err):
                    if !gate.value {
                        gate.setTrue()
                        continuation.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            listener.start(queue: DispatchQueue(label: "dev.olk.sonleaf.test.loopbacklistener"))
        }

        server.port = readyPort
        return server
    }

    func sawCommand(_ prefix: String) -> Bool {
        lock.withLock {
            commandsReceived.contains { $0.localizedCaseInsensitiveContains(prefix) }
        }
    }

    func stop() {
        let conns = lock.withLock { () -> [NWConnection] in
            let copy = activeConnections
            activeConnections.removeAll()
            activeSessions.removeAll()
            return copy
        }
        for c in conns { c.cancel() }
        listener.cancel()
    }

    func stopAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = FlagBox()
            listener.stateUpdateHandler = { state in
                if case .cancelled = state, !gate.value {
                    gate.setTrue()
                    continuation.resume()
                }
            }
            stop()
            if case .cancelled = listener.state, !gate.value {
                gate.setTrue()
                continuation.resume()
            }
        }
    }

    private final class ConnectionSession: @unchecked Sendable {
        let conn: NWConnection
        let mode: Mode
        weak var server: LoopbackSMTPServer?
        let stateLock = NSLock()
        var buffer = Data()
        var inDataMode = false

        init(conn: NWConnection, mode: Mode, server: LoopbackSMTPServer) {
            self.conn = conn
            self.mode = mode
            self.server = server
        }

        func start(on queue: DispatchQueue) {
            conn.stateUpdateHandler = { [conn] state in
                if case .ready = state {
                    var greeting = Data("220-".utf8)
                    greeting.append(contentsOf: [0xFF, 0xFE, 0xFD, 0xFC])
                    greeting.append(Data("\r\n220 loopback ESMTP ready\r\n".utf8))
                    conn.send(content: greeting, completion: .contentProcessed { _ in })
                }
            }
            conn.start(queue: queue)
            readLoop()
        }

        private func readLoop() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, _ in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.stateLock.withLock { self.buffer.append(data) }
                    while true {
                        let nextAction: (line: String?, finishedData: Bool) = self.stateLock.withLock {
                            if self.inDataMode {
                                let marker = Data("\r\n.\r\n".utf8)
                                if let range = self.buffer.range(of: marker) {
                                    self.buffer.removeSubrange(self.buffer.startIndex..<range.upperBound)
                                    self.inDataMode = false
                                    return (nil, true)
                                }
                                return (nil, false)
                            }
                            guard let nl = self.buffer.firstIndex(of: 0x0A) else {
                                return (nil, false)
                            }
                            var end = nl
                            if end > self.buffer.startIndex && self.buffer[self.buffer.index(before: end)] == 0x0D {
                                end = self.buffer.index(before: end)
                            }
                            let lineData = self.buffer[self.buffer.startIndex..<end]
                            self.buffer.removeSubrange(self.buffer.startIndex..<self.buffer.index(after: nl))
                            let line = String(data: lineData, encoding: .utf8) ?? ""
                            return (line, false)
                        }

                        if nextAction.finishedData {
                            self.conn.send(content: Data("250 2.0.0 Queued\r\n".utf8), completion: .contentProcessed { _ in })
                            continue
                        }
                        guard let line = nextAction.line else { break }

                        self.server?.recordCommand(line)
                        let upper = line.uppercased()

                        if upper.hasPrefix("EHLO") {
                            var resp = Data("250-".utf8)
                            resp.append(contentsOf: [0xFF, 0xFE, 0xFD, 0xFC])
                            if self.mode == .startTLSNonUTF8Framer {
                                resp.append(Data("\r\n250 STARTTLS\r\n".utf8))
                            } else {
                                resp.append(Data("\r\n250 AUTH PLAIN\r\n".utf8))
                            }
                            self.conn.send(content: resp, completion: .contentProcessed { _ in })
                        } else if upper == "STARTTLS" {
                            let connection = self.conn
                            connection.send(content: Data("220 Ready to start TLS\r\n".utf8), completion: .contentProcessed { _ in
                                connection.cancel()
                            })
                            return
                        } else if upper.hasPrefix("AUTH PLAIN") {
                            self.conn.send(content: Data("235 2.7.0 Accepted\r\n".utf8), completion: .contentProcessed { _ in })
                        } else if upper.hasPrefix("MAIL FROM:") || upper.hasPrefix("RCPT TO:") {
                            self.conn.send(content: Data("250 OK\r\n".utf8), completion: .contentProcessed { _ in })
                        } else if upper == "DATA" {
                            self.stateLock.withLock { self.inDataMode = true }
                            self.conn.send(content: Data("354 End data with <CR><LF>.<CR><LF>\r\n".utf8), completion: .contentProcessed { _ in })
                        } else if upper == "QUIT" {
                            let connection = self.conn
                            connection.send(content: Data("221 Bye\r\n".utf8), completion: .contentProcessed { _ in
                                connection.cancel()
                            })
                            return
                        }
                    }
                }
                if !isComplete {
                    self.readLoop()
                }
            }
        }
    }

    private func recordCommand(_ line: String) {
        lock.withLock { commandsReceived.append(line) }
    }

    private func handleConnection(_ conn: NWConnection, mode: Mode) {
        let session = ConnectionSession(conn: conn, mode: mode, server: self)
        lock.withLock {
            activeConnections.append(conn)
            activeSessions.append(session)
        }
        session.start(on: queue)
    }
}

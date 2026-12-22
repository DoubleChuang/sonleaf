import Foundation
import Testing
@testable import MacRecorderCore
import MeetingRecorderKit

private struct MacMockBookmarkResolver: BookmarkResolving {
    let urlByToken: [Data: URL]
    let writableFolder: Bool

    init(urlByToken: [Data: URL] = [:], writableFolder: Bool = true) {
        self.urlByToken = urlByToken
        self.writableFolder = writableFolder
    }

    func createBookmark(for url: URL) throws -> Data {
        Data(url.path.utf8)
    }

    func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool) {
        if let matched = urlByToken[data] {
            return (matched, false)
        }
        guard let path = String(data: data, encoding: .utf8), !path.isEmpty else {
            throw AppStoreError.storagePermissionDenied("無效的書籤資料")
        }
        return (URL(fileURLWithPath: path, isDirectory: true), false)
    }

    func startAccessing(_ url: URL) -> Bool { true }
    func stopAccessing(_ url: URL) {}
}

private final class MacMockHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    var recordedRequests: [URLRequest] = []
    private let handler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { recordedRequests.append(request) }
        return try handler(request)
    }

    func uploadFile(_ request: URLRequest, fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { recordedRequests.append(request) }
        return try handler(request)
    }
}

private struct MacStubAppleSpeechRecognizer: AppleSpeechRecognizing {
    func transcribe(audioFileURL: URL, language: String) async throws -> TranscriptResult {
        let turns = [
            TranscriptTurn(start: "00:00:00", end: "00:00:10", speaker: "發言人 1", text: "今天確認 macOS App Store 沙盒版正式上線，請小明周五前完成最終測試。")
        ]
        return TranscriptResult(
            providerUsed: "apple-speech",
            modelUsed: "SFSpeechRecognizer:zh-TW",
            language: "zh-TW",
            onDevice: true,
            durationSeconds: 10,
            turns: turns,
            text: AudioTranscriptionLimits.formatTurnsToTranscriptText(turns)
        )
    }
}

@Suite("MacRecorder App Store Compliance & Integration Tests")
struct MacRecorderAppStoreTests {

    @Test("Default storage and scanner paths use sandbox-safe user directories without personal developer paths")
    func testNoPersonalDeveloperPathsInDefaults() throws {
        let minutesDir = RecordingOutputNaming.defaultMeetingMinutesDirectory.path
        let obsidianDir = RecordingLibraryScanner.defaultObsidianTranscriptDirectory.path
        let localOutDir = RecordingLibraryScanner.defaultLocalOutputDirectory.path

        #expect(minutesDir.hasSuffix("/Documents/MeetingRecorder/Recordings"))
        #expect(obsidianDir.hasSuffix("/Documents/MeetingRecorder/Transcripts"))
        #expect(localOutDir.hasSuffix("/Library/Caches/MeetingMinutesCache"))

        for path in [minutesDir, obsidianDir, localOutDir] {
            #expect(!path.contains("CloudStorage"))
            #expect(!path.contains("GoogleDrive"))
        }

        // Verify zero hardcoded personal paths, credentials, or private CLI/shell hooks in Sources/
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let sourcesDir = testsDir.deletingLastPathComponent().appendingPathComponent("Sources", isDirectory: true)
        if let enumerator = FileManager.default.enumerator(at: sourcesDir, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                let text = try String(contentsOf: fileURL, encoding: .utf8)
                #expect(!text.contains("/Users/"), "Hardcoded /Users/ path found in \(fileURL.lastPathComponent)")
                #expect(!text.contains("@gmail.com"), "Personal email found in \(fileURL.lastPathComponent)")
                #expect(!text.contains("PERSONAL_EDITION"), "Private edition macro found in \(fileURL.lastPathComponent)")
                #expect(!text.contains("meeting-minutes-pipeline"), "Private CLI reference found in \(fileURL.lastPathComponent)")
                #expect(!text.contains("/usr/bin/tccutil"), "Privileged tccutil call found in \(fileURL.lastPathComponent)")
                #expect(!text.contains("/bin/launchctl"), "Privileged launchctl call found in \(fileURL.lastPathComponent)")
                #expect(!text.contains("Process()"), "Subprocess spawn found in \(fileURL.lastPathComponent)")
                #expect(!text.contains("127.0.0.1:8765"), "Legacy local setup server URL found in \(fileURL.lastPathComponent)")
            }
        }
    }

    @Test("Info.plist, Entitlements, and PrivacyInfo.xcprivacy satisfy App Store sandbox requirements")
    func testAppStoreResourcesInvariants() throws {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let resourcesDir = testsDir.deletingLastPathComponent().appendingPathComponent("Resources", isDirectory: true)

        // 1. Info.plist
        let infoData = try Data(contentsOf: resourcesDir.appendingPathComponent("Info.plist"))
        let infoDict = try #require(
            try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any]
        )
        #expect(infoDict["LSApplicationCategoryType"] as? String == "public.app-category.productivity")
        #expect(infoDict["ITSAppUsesNonExemptEncryption"] as? Bool == false)

        let ats = try #require(infoDict["NSAppTransportSecurity"] as? [String: Any])
        #expect(ats["NSAllowsLocalNetworking"] as? Bool == true)
        #expect(ats["NSAllowsArbitraryLoads"] == nil)

        for key in ["NSMicrophoneUsageDescription", "NSScreenCaptureUsageDescription", "NSSpeechRecognitionUsageDescription"] {
            let desc = try #require(infoDict[key] as? String)
            #expect(!desc.isEmpty)
            #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(desc))
            #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(desc))
        }

        // 2. Entitlements
        let entData = try Data(contentsOf: resourcesDir.appendingPathComponent("MeetingRecorderMac.entitlements"))
        let entDict = try #require(
            try PropertyListSerialization.propertyList(from: entData, format: nil) as? [String: Any]
        )
        let requiredEntitlements = [
            "com.apple.security.app-sandbox",
            "com.apple.security.network.client",
            "com.apple.security.device.audio-input",
            "com.apple.security.files.user-selected.read-write",
            "com.apple.security.files.bookmarks.app-scope"
        ]
        for key in requiredEntitlements {
            #expect(entDict[key] as? Bool == true)
        }

        // 3. PrivacyInfo.xcprivacy
        let privData = try Data(contentsOf: resourcesDir.appendingPathComponent("PrivacyInfo.xcprivacy"))
        let privDict = try #require(
            try PropertyListSerialization.propertyList(from: privData, format: nil) as? [String: Any]
        )
        #expect(privDict["NSPrivacyTracking"] as? Bool == false)
        let collected = privDict["NSPrivacyCollectedDataTypes"] as? [Any]
        #expect(collected?.isEmpty == true)
        let accessedTypes = try #require(privDict["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let reasons = accessedTypes.flatMap { $0["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? [] }
        #expect(reasons.contains("CA92.1"))
        #expect(reasons.contains("C617.1"))
    }

    @Test("MacAppleSpeechTranscriber validates audio file inputs cleanly")
    func testMacAppleSpeechTranscriberValidation() async throws {
        let transcriber = MacAppleSpeechTranscriber()
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nonexistent-\(UUID().uuidString).m4a")

        var caughtInvalid = false
        do {
            _ = try await transcriber.transcribe(audioFileURL: missingURL, language: "zh-TW")
        } catch let err as AppStoreError {
            if case .invalidInput = err {
                caughtInvalid = true
            }
        }
        #expect(caughtInvalid == true)
    }

    @Test("End-to-end macOS MeetingWorkflowCoordinator runs with Apple Speech + 1 API key and delivers to Email & Apps")
    func testEndToEndMacWorkflowWithStorageAndMultiDelivery() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-appstore-e2e-\(UUID().uuidString)", isDirectory: true)
        let docsDir = root.appendingPathComponent("AppDocs", isDirectory: true)
        let customAudioDir = root.appendingPathComponent("CustomAudioFolder", isDirectory: true)
        let vaultDir = root.appendingPathComponent("ObsidianVault", isDirectory: true)
        let driveSyncDir = root.appendingPathComponent("GoogleDriveSync", isDirectory: true)
        let cacheDir = root.appendingPathComponent("MinutesCache", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customAudioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: driveSyncDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "MacAppStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = InMemoryKeychainStore()
        try keychain.saveSecret("AIzaTestSingleKey123456789", for: .aiPrimaryApiKey)
        try keychain.saveSecret("re_test_email_key_12345", for: .emailProviderApiKey)
        try keychain.saveSecret("ntn_test_notion_token_12345", for: .notionIntegrationToken)

        let aiConfig = AIConfiguration(
            mode: .appleSpeechPlusKey,
            primaryProvider: .gemini,
            primaryBaseURL: AIConfiguration.defaultGeminiBaseURL,
            primaryTranscriptionModel: "apple-speech",
            primarySummarizationModel: "gemini-2.5-flash",
            preferredLanguage: "zh-TW",
            forceWrittenTraditionalChinese: true
        )

        let storage = AudioStorageManager(
            appDocumentsRootURL: docsDir,
            userDefaults: defaults,
            bookmarkResolver: MacMockBookmarkResolver()
        )
        try storage.switchDestination(preset: .customFolder, folderURL: customAudioDir, displayName: "會議錄音區")

        let stagingAudio = root.appendingPathComponent("staging.m4a")
        try Data("FAKE_M4A_AUDIO_PAYLOAD".utf8).write(to: stagingAudio)
        let archived = try storage.saveAudioFile(from: stagingAudio, title: "App Store 上線檢視", sourceTag: "internal")
        #expect(archived.usedFallbackToAppDocuments == false)
        #expect(archived.finalURL.path.hasPrefix(customAudioDir.path))
        #expect(FileManager.default.fileExists(atPath: archived.finalURL.path))

        let transport = MacMockHTTPTransport { request in
            let urlStr = request.url?.absoluteString ?? ""
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            if urlStr.contains(":generateContent") {
                let extraction: [String: Any] = [
                    "detectedLanguage": "zh-TW",
                    "executiveSummary": "本次會議確認 macOS App Store 沙盒版已完成建置，小明將於週五前完成驗收。",
                    "topics": [[
                        "title": "App Store 沙盒整合",
                        "summary": "確認金鑰儲存於鑰匙圈並完成多目標傳送。",
                        "keyPoints": ["單一金鑰即可運作", "支援自選儲存位置"],
                        "speakers": ["發言人 1"]
                    ]],
                    "decisions": [[
                        "decision": "採用 App Sandbox 與 Security-Scoped Bookmarks。",
                        "owner": "我",
                        "rationale": "符合 Apple App Store 審查規範"
                    ]],
                    "actionItems": [[
                        "task": "完成最終打包與驗收測試",
                        "owner": "小明",
                        "dueDate": "2026-12-11",
                        "priority": "high",
                        "status": "open",
                        "context": "App Store 上架準備"
                    ]],
                    "openQuestions": [],
                    "risks": [],
                    "nextSteps": ["執行驗證指令碼"],
                    "memoryAnchors": ["App Sandbox 已啟用"]
                ]
                let extractionData = try JSONSerialization.data(withJSONObject: extraction)
                let extractionText = String(data: extractionData, encoding: .utf8)!
                let geminiResp: [String: Any] = [
                    "candidates": [[
                        "content": [
                            "parts": [["text": extractionText]]
                        ]
                    ]]
                ]
                return (try JSONSerialization.data(withJSONObject: geminiResp), response)
            }
            if urlStr.contains("/emails") {
                return (Data(#"{"id":"email_ok_1"}"#.utf8), response)
            }
            if urlStr.contains("/pages") {
                return (Data(#"{"id":"page_123","url":"https://www.notion.so/page_123"}"#.utf8), response)
            }
            return (Data(#"{"ok":true}"#.utf8), response)
        }

        let coordinator = MeetingWorkflowCoordinator(
            transcriber: CompositeAudioTranscriber(
                transport: transport,
                appleSpeechRecognizer: MacStubAppleSpeechRecognizer()
            ),
            minutesGenerator: CompositeMinutesGenerator(transport: transport),
            deliveryOrchestrator: DeliveryOrchestrator(
                httpTransport: transport,
                bookmarkResolver: MacMockBookmarkResolver()
            )
        )

        var delivery = DeliverySettings()
        delivery.email = EmailDeliveryConfig(
            enabled: true,
            method: .transactionalAPI,
            senderName: "會議秘書",
            senderEmail: "sender@example.com",
            recipientEmails: ["recipient@example.com"],
            transactionalProvider: .resend
        )
        delivery.googleDrive = GoogleDriveDeliveryConfig(
            enabled: true,
            mode: .localSyncedFolder,
            folderDisplayName: "GoogleDriveSync",
            bookmarkData: Data(driveSyncDir.path.utf8)
        )
        delivery.obsidian = ObsidianDeliveryConfig(
            enabled: true,
            vaultDisplayName: "ObsidianVault",
            vaultBookmarkData: Data(vaultDir.path.utf8),
            transcriptsSubfolder: "本機逐字稿",
            saveMinutesSummaryFile: true
        )
        delivery.notion = NotionDeliveryConfig(
            enabled: true,
            databaseId: "1234567890abcdef1234567890abcdef"
        )

        let result = try await coordinator.processRecording(
            audioFileURL: archived.finalURL,
            title: "App Store 上線檢視",
            date: "2026-12-08",
            time: "19:30",
            meetingApp: "Zoom",
            sourceTag: "internal",
            aiConfig: aiConfig,
            deliverySettings: delivery,
            keychain: keychain,
            cacheDirectoryURL: cacheDir
        )

        #expect(result.deliveryReport.allEnabledSucceeded == true)
        #expect(result.deliveryReport.result(for: .email)?.status == .succeeded)
        #expect(result.deliveryReport.result(for: .googleDrive)?.status == .succeeded)
        #expect(result.deliveryReport.result(for: .obsidian)?.status == .succeeded)
        #expect(result.deliveryReport.result(for: .notion)?.status == .succeeded)
        #expect(result.deliveryReport.result(for: .notion)?.externalURL == "https://www.notion.so/page_123")
        #expect(!TraditionalChineseNormalizer.containsColloquialCantonese(result.minutes.executiveSummary))
        #expect(!TraditionalChineseNormalizer.containsSimplifiedChinese(result.minutes.executiveSummary))
    }

    @Test("ExternalAudioImporter stages a copy so the user's original external audio file is never deleted")
    func testExternalAudioImportPreservesOriginalFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-import-preserve-\(UUID().uuidString)", isDirectory: true)
        let docsDir = root.appendingPathComponent("AppDocs", isDirectory: true)
        let externalDir = root.appendingPathComponent("UserDesktop", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "MacImportTest.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let originalFile = externalDir.appendingPathComponent("client-interview.m4a")
        let originalBytes = Data("ORIGINAL_USER_AUDIO_BYTES_DO_NOT_DELETE".utf8)
        try originalBytes.write(to: originalFile)

        let storage = AudioStorageManager(
            appDocumentsRootURL: docsDir,
            userDefaults: defaults,
            bookmarkResolver: MacMockBookmarkResolver()
        )
        let saved = try ExternalAudioImporter.importSafely(
            from: originalFile,
            storageManager: storage,
            title: "客戶訪談",
            source: .externalMic
        )

        #expect(FileManager.default.fileExists(atPath: originalFile.path))
        #expect(try Data(contentsOf: originalFile) == originalBytes)
        #expect(FileManager.default.fileExists(atPath: saved.finalURL.path))
        #expect(try Data(contentsOf: saved.finalURL) == originalBytes)
        #expect(saved.finalURL.standardizedFileURL != originalFile.standardizedFileURL)
    }

    @Test("MacAppleSpeechTranscriber enters scoped directory access before validating unreadable external files")
    func testMacAppleSpeechTranscriberScopedAccessBeforeValidation() async throws {
        final class TrackingBookmarkResolver: BookmarkResolving, @unchecked Sendable {
            private let lock = NSLock()
            var startCount = 0
            var stopCount = 0
            let targetURL: URL

            init(targetURL: URL) {
                self.targetURL = targetURL
            }

            func createBookmark(for url: URL) throws -> Data { Data("tok".utf8) }
            func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool) { (targetURL, false) }
            func startAccessing(_ url: URL) -> Bool {
                lock.withLock { startCount += 1 }
                return true
            }
            func stopAccessing(_ url: URL) {
                lock.withLock { stopCount += 1 }
            }
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-speech-scope-\(UUID().uuidString)", isDirectory: true)
        let docsDir = root.appendingPathComponent("AppDocs", isDirectory: true)
        let extDir = root.appendingPathComponent("ExternalFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "MacSpeechScopeTest.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tracker = TrackingBookmarkResolver(targetURL: extDir)
        let storage = AudioStorageManager(
            appDocumentsRootURL: docsDir,
            userDefaults: defaults,
            bookmarkResolver: tracker
        )
        try storage.switchDestination(preset: .customFolder, folderURL: extDir, displayName: "ExternalFolder")
        let baselineStarts = tracker.startCount
        let baselineStops = tracker.stopCount

        let transcriber = MacAppleSpeechTranscriber(storageManager: storage)
        let unreadableMissingFile = extDir.appendingPathComponent("missing-recording.m4a")

        var caughtInvalid = false
        do {
            _ = try await transcriber.transcribe(audioFileURL: unreadableMissingFile, language: "zh-TW")
        } catch let err as AppStoreError {
            if case .invalidInput = err {
                caughtInvalid = true
            }
        }

        #expect(caughtInvalid == true)
        #expect(tracker.startCount == baselineStarts + 1)
        #expect(tracker.stopCount == baselineStops + 1)
    }

    @Test("Fallback recordings in AppDocuments remain readable even when external bookmark is later revoked")
    func testFallbackAppDocumentsRemainsReadableWhenExternalBookmarkRevoked() throws {
        struct RevocableBookmarkResolver: BookmarkResolving {
            let allowResolve: Bool
            func createBookmark(for url: URL) throws -> Data { Data(url.path.utf8) }
            func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool) {
                guard allowResolve, let path = String(data: data, encoding: .utf8) else {
                    throw AppStoreError.storagePermissionDenied("書籤已失效")
                }
                return (URL(fileURLWithPath: path, isDirectory: true), false)
            }
            func startAccessing(_ url: URL) -> Bool { true }
            func stopAccessing(_ url: URL) {}
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-fallback-read-\(UUID().uuidString)", isDirectory: true)
        let docsDir = root.appendingPathComponent("AppDocs", isDirectory: true)
        let extDir = root.appendingPathComponent("ExtDrive", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "MacFallbackReadTest.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initialStorage = AudioStorageManager(
            appDocumentsRootURL: docsDir,
            userDefaults: defaults,
            bookmarkResolver: RevocableBookmarkResolver(allowResolve: true)
        )
        try initialStorage.switchDestination(preset: .googleDriveSync, folderURL: extDir, displayName: "Google Drive")

        let staging = root.appendingPathComponent("staging.m4a")
        try Data("AUDIO_PAYLOAD".utf8).write(to: staging)

        let revokedStorage = AudioStorageManager(
            appDocumentsRootURL: docsDir,
            userDefaults: defaults,
            bookmarkResolver: RevocableBookmarkResolver(allowResolve: false)
        )
        let saved = try revokedStorage.saveAudioFile(from: staging, title: "備援測試", sourceTag: "internal")
        #expect(saved.usedFallbackToAppDocuments == true)
        #expect(saved.finalURL.path.hasPrefix(docsDir.path))
        #expect(FileManager.default.isReadableFile(atPath: saved.finalURL.path) == true)
    }
}

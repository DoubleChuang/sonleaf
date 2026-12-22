import XCTest
@testable import MeetingRecorderCore
@testable import MeetingRecorderIOS
@testable import MeetingRecorderKit

@MainActor
final class RecorderViewModelTests: XCTestCase {
    private final class MockDriveExporter: DriveExporting {
        var linkedFolderDisplayName: String? = "Meeting Minutes"
        var hasLinkedFolder: Bool = true
        var exportedFiles: [String] = []

        func saveLinkedFolderBookmark(for folderURL: URL) throws {
            linkedFolderDisplayName = folderURL.lastPathComponent
            hasLinkedFolder = true
        }

        func clearLinkedFolderBookmark() {
            linkedFolderDisplayName = nil
            hasLinkedFolder = false
        }

        func exportRecording(_ item: RecordingItem) throws -> String {
            exportedFiles.append(item.fileName)
            return linkedFolderDisplayName ?? "Meeting Minutes"
        }
    }

    private final class MockExternalRecorder: ExternalAudioCapturing {
        var isRecording: Bool = false
        var currentElapsedTime: TimeInterval = 0
        var currentAudioLevel: Float = 0.5
        var permissionGranted: Bool = true

        func requestPermission() async -> Bool {
            permissionGranted
        }

        func startRecording(to outputURL: URL, config: AudioCaptureConfig) throws {
            try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0x00, 0x01, 0x02, 0x03]).write(to: outputURL)
            isRecording = true
        }

        func stopRecording() -> TimeInterval {
            isRecording = false
            return 12.0
        }
    }

    private struct PlainBookmarkResolver: BookmarkResolving {
        func createBookmark(for url: URL) throws -> Data {
            Data(url.path.utf8)
        }

        func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool) {
            let path = String(decoding: data, as: UTF8.self)
            return (URL(fileURLWithPath: path, isDirectory: true), false)
        }

        func startAccessing(_ url: URL) -> Bool { true }
        func stopAccessing(_ url: URL) {}
    }

    private final class StubHTTPTransport: HTTPTransport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url ?? URL(string: "https://example.com")!
            let urlString = url.absoluteString

            let bodyJSON: [String: Any]
            if urlString.contains(":generateContent") {
                let isTranscription = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
                    .flatMap { $0["contents"] as? [[String: Any]] }?
                    .first?["parts"] as? [[String: Any]]
                let hasInlineAudio = isTranscription?.contains(where: { $0["inline_data"] != nil }) ?? false

                let innerText: String
                if hasInlineAudio {
                    innerText = #"{"language":"zh-TW","segments":[{"start":"00:00:00","end":"00:00:12","speaker":"王經理","text":"今天確認正式上線時程。"}]}"#
                } else {
                    innerText = #"{"detectedLanguage":"zh-TW","executiveSummary":"已確認正式上線時程與負責人。","topics":[{"title":"上線排程","summary":"確認本週五部署。","keyPoints":["完成檢核"],"speakers":["王經理"]}],"decisions":[{"decision":"週五部署正式版本","owner":"王經理","rationale":"測試已通過"}],"actionItems":[{"task":"完成最終檢核","owner":"我","dueDate":"2026-12-11","priority":"high","status":"open","context":null}],"openQuestions":[],"risks":[],"nextSteps":["週五上午部署"],"memoryAnchors":["週五部署"]}"#
                }
                bodyJSON = [
                    "candidates": [
                        [
                            "content": [
                                "parts": [["text": innerText]]
                            ]
                        ]
                    ]
                ]
            } else if urlString.contains("api.notion.com") {
                bodyJSON = ["id": "page-123", "url": "https://www.notion.so/page-123"]
            } else {
                bodyJSON = ["ok": true]
            }

            let data = try JSONSerialization.data(withJSONObject: bodyJSON)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }

        func uploadFile(_ request: URLRequest, fileURL: URL) async throws -> (Data, HTTPURLResponse) {
            try await send(request)
        }
    }

    func testToggleAudioSourceUpdatesActiveMode() {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vm-toggle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let suiteName = "vm-toggle-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let vm = RecorderViewModel(
            appGroupStorage: AppGroupStorage(containerURL: tempRoot),
            driveExporter: MockDriveExporter(),
            externalRecorder: MockExternalRecorder(),
            localRecordingsDirectory: tempRoot.appendingPathComponent("Local", isDirectory: true),
            userDefaults: defaults,
            keychain: InMemoryKeychainStore(),
            bookmarkResolver: PlainBookmarkResolver()
        )

        XCTAssertEqual(vm.activeSourceMode, .externalMic)
        vm.toggleSourceMode()
        XCTAssertEqual(vm.activeSourceMode, .internalReplayKit)
        vm.selectSourceMode(.externalMic)
        XCTAssertEqual(vm.activeSourceMode, .externalMic)
    }

    func testForegroundScanFindsFinalizedAppGroupReplayKitRecordingAndAutoExports() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vm-foreground-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let suiteName = "vm-foreground-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storage = AppGroupStorage(containerURL: tempRoot)
        let dir = try storage.ensureRecordingsDirectory()
        let finalizedURL = dir.appendingPathComponent("20261208_1200_iPhone_ReplayKit_internal.m4a")
        try Data([0x11, 0x22, 0x33]).write(to: finalizedURL)

        storage.writeBroadcastStatus(
            BroadcastSessionStatus(
                isBroadcasting: false,
                lastFinalizedFileName: finalizedURL.lastPathComponent
            )
        )

        let mockExporter = MockDriveExporter()
        let vm = RecorderViewModel(
            appGroupStorage: storage,
            driveExporter: mockExporter,
            externalRecorder: MockExternalRecorder(),
            localRecordingsDirectory: tempRoot.appendingPathComponent("Local", isDirectory: true),
            userDefaults: defaults,
            keychain: InMemoryKeychainStore(),
            bookmarkResolver: PlainBookmarkResolver()
        )
        vm.autoExportEnabled = true
        vm.meetingTitle = "客戶產品檢討"
        XCTAssertEqual(storage.readPendingMetadata()?.title, "客戶產品檢討")

        vm.handleSceneBecameActive()

        XCTAssertEqual(vm.recordings.count, 1)
        XCTAssertEqual(vm.recordings.first?.sourceMode, .internalReplayKit)
        XCTAssertEqual(mockExporter.exportedFiles, ["20261208_1200_iPhone_ReplayKit_internal.m4a"])
        XCTAssertTrue(vm.recordings.first?.exportStatus.isExported == true)
    }

    func testStandaloneSingleKeyWorkflowArchivesAudioGeneratesMinutesAndPreparesMailCompose() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vm-standalone-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let suiteName = "vm-standalone-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let customStorageDir = tempRoot.appendingPathComponent("CustomAudio", isDirectory: true)
        let obsidianVaultDir = tempRoot.appendingPathComponent("ObsidianVault", isDirectory: true)
        let gdriveDir = tempRoot.appendingPathComponent("GoogleDrive", isDirectory: true)
        try FileManager.default.createDirectory(at: customStorageDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: obsidianVaultDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gdriveDir, withIntermediateDirectories: true)

        let keychain = InMemoryKeychainStore(initialSecrets: [
            .aiPrimaryApiKey: "AIzaSyTestStandaloneKey12345",
            .notionIntegrationToken: "ntn_test_token_123456"
        ])
        let stubHTTP = StubHTTPTransport()
        let resolver = PlainBookmarkResolver()
        let storageManager = AudioStorageManager(
            appDocumentsRootURL: tempRoot.appendingPathComponent("AppDocs", isDirectory: true),
            userDefaults: defaults,
            bookmarkResolver: resolver
        )
        let orchestrator = DeliveryOrchestrator(
            httpTransport: stubHTTP,
            bookmarkResolver: resolver
        )
        let coordinator = MeetingWorkflowCoordinator(
            transcriber: CompositeAudioTranscriber(transport: stubHTTP),
            minutesGenerator: CompositeMinutesGenerator(transport: stubHTTP),
            deliveryOrchestrator: orchestrator
        )

        let vm = RecorderViewModel(
            appGroupStorage: AppGroupStorage(containerURL: tempRoot.appendingPathComponent("AppGroup", isDirectory: true)),
            driveExporter: MockDriveExporter(),
            externalRecorder: MockExternalRecorder(),
            localRecordingsDirectory: tempRoot.appendingPathComponent("AppDocs", isDirectory: true),
            userDefaults: defaults,
            keychain: keychain,
            audioStorageManager: storageManager,
            bookmarkResolver: resolver,
            workflowCoordinator: coordinator,
            deliveryOrchestrator: orchestrator
        )

        vm.handlePickedStorageFolder(.success(customStorageDir), preset: .customFolder)
        XCTAssertEqual(vm.storageConfig.activePreset, .customFolder)

        vm.meetingTitle = "產品上線檢討"
        await vm.startExternalRecording()
        XCTAssertTrue(vm.isRecordingExternal)
        vm.stopExternalRecording()
        XCTAssertFalse(vm.isRecordingExternal)
        XCTAssertEqual(vm.recordings.count, 1)

        vm.handlePickedGoogleDriveSyncFolder(.success(gdriveDir))
        vm.handlePickedObsidianVaultFolder(.success(obsidianVaultDir))
        vm.deliverySettings.email.enabled = true
        vm.deliverySettings.email.method = .systemMailCompose
        vm.deliverySettings.email.senderEmail = "sender@example.com"
        XCTAssertTrue(vm.updateEmailRecipients(toText: "team@example.com", ccText: ""))
        vm.deliverySettings.notion.enabled = true
        vm.deliverySettings.notion.databaseId = "db-123"
        vm.saveDeliverySettings()

        let item = try XCTUnwrap(vm.recordings.first)
        await vm.processRecording(item)

        XCTAssertNil(vm.errorMessage)
        let result = try XCTUnwrap(vm.workflowResultsByFilePath[item.filePath])
        XCTAssertEqual(result.deliveryReport.result(for: .googleDrive)?.status, .succeeded)
        XCTAssertEqual(result.deliveryReport.result(for: .obsidian)?.status, .succeeded)
        XCTAssertEqual(result.deliveryReport.result(for: .notion)?.status, .succeeded)
        XCTAssertEqual(result.deliveryReport.result(for: .email)?.status, .composePrepared)
        XCTAssertNotNil(vm.activeMailComposePayload)
        XCTAssertEqual(vm.activeMailComposePayload?.to, ["team@example.com"])
    }

    func testMailComposeAvailabilityFallsBackCleanlyWhenCannotSendMail() {
        let payload = MailComposePayload(
            to: ["user@example.com"],
            cc: ["cc@example.com"],
            subject: "會議紀要：測試",
            plainTextBody: "會議重點摘要",
            htmlBody: "<p>會議重點摘要</p>"
        )

        let mailtoMode = MailComposeAvailability.resolvePresentationMode(
            for: payload,
            canSendMailOverride: false,
            canOpenMailtoOverride: true
        )
        if case .mailtoURL(let url) = mailtoMode {
            XCTAssertEqual(url.scheme, "mailto")
        } else {
            XCTFail("Expected mailtoURL fallback when canSendMail is false and mailto is supported")
        }

        let shareMode = MailComposeAvailability.resolvePresentationMode(
            for: payload,
            canSendMailOverride: false,
            canOpenMailtoOverride: false
        )
        XCTAssertEqual(shareMode, .activityShareSheet)
    }

    func testApplyAIProviderPresetPreservesAppleSpeechPlusKeyMode() {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vm-preset-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let suiteName = "vm-preset-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let vm = RecorderViewModel(
            appGroupStorage: AppGroupStorage(containerURL: tempRoot),
            driveExporter: MockDriveExporter(),
            externalRecorder: MockExternalRecorder(),
            localRecordingsDirectory: tempRoot.appendingPathComponent("Local", isDirectory: true),
            userDefaults: defaults,
            keychain: InMemoryKeychainStore(),
            bookmarkResolver: PlainBookmarkResolver()
        )

        vm.aiConfig.mode = .appleSpeechPlusKey
        vm.applyAIProviderPreset(.openAICompatible, openAIPreset: .groq)

        XCTAssertEqual(vm.aiConfig.mode, .appleSpeechPlusKey)
        XCTAssertEqual(vm.aiConfig.primaryProvider, .openAICompatible)
        XCTAssertEqual(vm.aiConfig.primaryBaseURL, OpenAICompatiblePreset.groq.rawValue)
        XCTAssertEqual(vm.aiConfig.primarySummarizationModel, OpenAICompatiblePreset.groq.defaultSummarizationModel)

        vm.aiConfig.primaryProvider = .gemini
        vm.syncDefaultsForPrimaryProviderChange(.gemini)
        XCTAssertEqual(vm.aiConfig.mode, .appleSpeechPlusKey)
        XCTAssertEqual(vm.aiConfig.primaryBaseURL, AIConfiguration.defaultGeminiBaseURL)
    }

    func testDeleteRecordingRemovesDiskFileAndListEntry() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vm-delete-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let suiteName = "vm-delete-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appDocs = tempRoot.appendingPathComponent("AppDocs", isDirectory: true)
        let resolver = PlainBookmarkResolver()
        let storageManager = AudioStorageManager(
            appDocumentsRootURL: appDocs,
            userDefaults: defaults,
            bookmarkResolver: resolver
        )

        let vm = RecorderViewModel(
            appGroupStorage: AppGroupStorage(containerURL: tempRoot.appendingPathComponent("AppGroup", isDirectory: true)),
            driveExporter: MockDriveExporter(),
            externalRecorder: MockExternalRecorder(),
            localRecordingsDirectory: appDocs,
            userDefaults: defaults,
            keychain: InMemoryKeychainStore(),
            audioStorageManager: storageManager,
            bookmarkResolver: resolver
        )

        vm.meetingTitle = "待刪除測試錄音"
        await vm.startExternalRecording()
        vm.stopExternalRecording()
        XCTAssertEqual(vm.recordings.count, 1)

        let item = try XCTUnwrap(vm.recordings.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.fileURL.path))

        let deleted = await vm.deleteRecording(item)
        XCTAssertTrue(deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.fileURL.path))
        XCTAssertTrue(vm.recordings.isEmpty)
    }

    func testRecoveryIgnoresTransientStitchedFilesAndAvoidsDuplicates() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vm-recover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let suiteName = "vm-recover-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appDocs = tempRoot.appendingPathComponent("AppDocs", isDirectory: true)
        let resolver = PlainBookmarkResolver()
        let storageManager = AudioStorageManager(
            appDocumentsRootURL: appDocs,
            userDefaults: defaults,
            bookmarkResolver: resolver
        )

        // Pre-place a transient stitched_*.m4a file in temp directory to ensure recovery never turns it into a duplicate recording
        let transientURL = FileManager.default.temporaryDirectory.appendingPathComponent("stitched_\(UUID().uuidString).m4a")
        try Data(repeating: 0x55, count: 4096).write(to: transientURL)
        defer { try? FileManager.default.removeItem(at: transientURL) }

        let vm = RecorderViewModel(
            appGroupStorage: AppGroupStorage(containerURL: tempRoot.appendingPathComponent("AppGroup", isDirectory: true)),
            driveExporter: MockDriveExporter(),
            externalRecorder: MockExternalRecorder(),
            localRecordingsDirectory: appDocs,
            userDefaults: defaults,
            keychain: InMemoryKeychainStore(),
            audioStorageManager: storageManager,
            bookmarkResolver: resolver
        )

        await vm.recoverUnfinalizedRecordingsAndInboxes()
        XCTAssertTrue(vm.recordings.isEmpty, "Transient stitched_*.m4a files must not be recovered as duplicate recordings")
    }
}

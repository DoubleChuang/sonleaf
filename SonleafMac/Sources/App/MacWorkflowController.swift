import MeetingRecorderCore
import Foundation
import AppKit
import CryptoKit
import MacRecorderCore
import MeetingRecorderKit

public struct RecordingWorkflowRecord: Codable, Equatable, Sendable {
    public let recordingFileName: String
    public var transcriptText: String
    public var minutesMarkdownPath: String?
    public var minutesJSONPath: String?
    public var englishMinutesJSONPath: String?
    public var visualBriefMarkdownPath: String?
    public var deliveryReport: DeliveryExecutionReport
    public var updatedAtISO8601: String

    public init(
        recordingFileName: String,
        transcriptText: String,
        minutesMarkdownPath: String?,
        minutesJSONPath: String?,
        englishMinutesJSONPath: String? = nil,
        visualBriefMarkdownPath: String? = nil,
        deliveryReport: DeliveryExecutionReport,
        updatedAtISO8601: String = DeliveryTimestamp.currentISO8601()
    ) {
        self.recordingFileName = recordingFileName
        self.transcriptText = transcriptText
        self.minutesMarkdownPath = minutesMarkdownPath
        self.minutesJSONPath = minutesJSONPath
        self.englishMinutesJSONPath = englishMinutesJSONPath
        self.visualBriefMarkdownPath = visualBriefMarkdownPath
        self.deliveryReport = deliveryReport
        self.updatedAtISO8601 = updatedAtISO8601
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.recordingFileName = try container.decode(String.self, forKey: .recordingFileName)
        self.transcriptText = try container.decodeIfPresent(String.self, forKey: .transcriptText) ?? ""
        self.minutesMarkdownPath = try container.decodeIfPresent(String.self, forKey: .minutesMarkdownPath)
        self.minutesJSONPath = try container.decodeIfPresent(String.self, forKey: .minutesJSONPath)
        self.englishMinutesJSONPath = try container.decodeIfPresent(String.self, forKey: .englishMinutesJSONPath)
        self.visualBriefMarkdownPath = try container.decodeIfPresent(String.self, forKey: .visualBriefMarkdownPath)
        self.deliveryReport = try container.decode(DeliveryExecutionReport.self, forKey: .deliveryReport)
        self.updatedAtISO8601 = try container.decodeIfPresent(String.self, forKey: .updatedAtISO8601) ?? DeliveryTimestamp.currentISO8601()
    }

    public var notionExternalURL: String? {
        deliveryReport.result(for: .notion)?.externalURL
    }

    public var driveExternalURL: String? {
        deliveryReport.result(for: .googleDrive)?.externalURL
    }

    public var obsidianLocalPath: String? {
        deliveryReport.result(for: .obsidian)?.localPath
    }
}

public struct ResolvedEmailMinutesData: Equatable, Sendable {
    public let chineseMinutes: MeetingMinutesDocument
    public let englishMinutes: MeetingMinutesDocument?
    public let minutesMarkdown: String
    public let minutesMarkdownURL: URL?
    public let minutesJSONURL: URL?
    public let englishMinutesJSONURL: URL?
    public let driveURL: String?
    public let notionPageURL: String?
}

@MainActor
public final class MacWorkflowController: ObservableObject {
    public let keychain: any KeychainStoring
    public let aiConfigStore: AIConfigurationStore
    public let audioStorageManager: AudioStorageManager
    public let deliverySettingsStore: DeliverySettingsStore

    @Published public var aiConfig: AIConfiguration
    @Published public var storageConfig: AudioStorageConfig
    @Published public var deliverySettings: DeliverySettings
    @Published public var storedCredentialAccounts: Set<CredentialAccount> = []
    @Published public var workflowRecordsByFileName: [String: RecordingWorkflowRecord] = [:]
    @Published public var hasCompletedOnboarding: Bool

    private let userDefaults: UserDefaults
    private let onboardingDefaultsKey = "dev.olk.sonleaf.hasCompletedOnboarding.v1"
    private let recordsFileURL: URL
    private let bookmarkResolver: any BookmarkResolving
    private let httpTransport: any HTTPTransport
    private let speechRecognizer: any AppleSpeechRecognizing

    @Published public var automaticProcessing: Bool {
        didSet { userDefaults.set(automaticProcessing, forKey: "sonleaf.automaticProcessing") }
    }

    public init(
        keychain: any KeychainStoring = AppleKeychainStore(service: "dev.olk.sonleaf.mac.credentials", useDataProtectionKeychain: false),
        userDefaults: UserDefaults = .standard,
        audioStorageManager: AudioStorageManager? = nil,
        recordsFileURL: URL? = nil,
        bookmarkResolver: any BookmarkResolving = DefaultBookmarkResolver(),
        httpTransport: any HTTPTransport = URLSessionHTTPTransport(),
        speechRecognizer: (any AppleSpeechRecognizing)? = nil
    ) {
        self.automaticProcessing = userDefaults.object(forKey: "sonleaf.automaticProcessing") as? Bool ?? false
        self.keychain = keychain
        self.userDefaults = userDefaults
        self.bookmarkResolver = bookmarkResolver
        self.httpTransport = httpTransport

        let aiStore = AIConfigurationStore(userDefaults: userDefaults)
        let defaultRoot = RecordingOutputNaming.defaultMeetingMinutesDirectory
        let storage = audioStorageManager ?? AudioStorageManager(
            appDocumentsRootURL: defaultRoot,
            userDefaults: userDefaults,
            bookmarkResolver: bookmarkResolver
        )
        let deliveryStore = DeliverySettingsStore(userDefaults: userDefaults, keychain: keychain)

        self.aiConfigStore = aiStore
        self.audioStorageManager = storage
        self.deliverySettingsStore = deliveryStore
        self.speechRecognizer = speechRecognizer ?? MacAppleSpeechTranscriber(storageManager: storage)

        self.aiConfig = aiStore.load()
        self.storageConfig = storage.loadConfig()
        self.deliverySettings = deliveryStore.load()
        self.hasCompletedOnboarding = userDefaults.bool(forKey: onboardingDefaultsKey)

        if let recordsFileURL {
            self.recordsFileURL = recordsFileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.recordsFileURL = appSupport
                .appendingPathComponent("Sonleaf", isDirectory: true)
                .appendingPathComponent("workflow-records.json", isDirectory: false)
        }

        loadPersistedRecords()
        refreshStoredCredentialAccounts()
    }

    // MARK: - Onboarding & Configuration Persistence

    public func markOnboardingCompleted(_ completed: Bool = true) {
        hasCompletedOnboarding = completed
        userDefaults.set(completed, forKey: onboardingDefaultsKey)
    }

    public func reloadAllConfigs() {
        aiConfig = aiConfigStore.load()
        storageConfig = audioStorageManager.loadConfig()
        deliverySettings = deliverySettingsStore.load()
        refreshStoredCredentialAccounts()
    }

    public func saveAIConfig(_ updated: AIConfiguration) throws {
        try aiConfigStore.save(updated)
        aiConfig = updated
    }

    public func saveDeliverySettings(_ updated: DeliverySettings) throws {
        try deliverySettingsStore.save(updated)
        deliverySettings = updated
    }

    public func refreshStoredCredentialAccounts() {
        let accounts = (try? keychain.allStoredAccounts()) ?? []
        storedCredentialAccounts = Set(accounts)
    }

    public func hasSecret(for account: CredentialAccount) -> Bool {
        if storedCredentialAccounts.contains(account) {
            return true
        }
        return ((try? keychain.loadSecret(for: account)) ?? "").isEmpty == false
    }

    public func maskedSecret(for account: CredentialAccount) -> String? {
        guard let value = try? keychain.loadSecret(for: account), !value.isEmpty else {
            return nil
        }
        return SecretRedactor.mask(value)
    }

    public func saveSecret(_ value: String, for account: CredentialAccount) throws {
        try keychain.saveSecret(value, for: account)
        refreshStoredCredentialAccounts()
    }

    public func deleteSecret(for account: CredentialAccount) throws {
        try keychain.deleteSecret(for: account)
        refreshStoredCredentialAccounts()
    }

    public var hasConfiguredAIReady: Bool {
        (try? AIConfigurationStore.resolveExecutionPlan(config: aiConfig, keychain: keychain)) != nil
    }

    public func testAIConnection() async throws -> String {
        let plan = try AIConfigurationStore.resolveExecutionPlan(config: aiConfig, keychain: keychain)
        let generator = CompositeMinutesGenerator(transport: httpTransport)
        return try await generator.testConnection(endpoint: plan.summarization)
    }

    // MARK: - Storage & Bookmark Folders

    @discardableResult
    public func switchAudioStorage(
        preset: AudioStoragePreset,
        folderURL: URL? = nil,
        displayName: String? = nil,
        archiveByDateSubfolders: Bool? = nil
    ) throws -> AudioStorageConfig {
        let updated = try audioStorageManager.switchDestination(
            preset: preset,
            folderURL: folderURL,
            displayName: displayName,
            archiveByDateSubfolders: archiveByDateSubfolders
        )
        storageConfig = updated
        return updated
    }

    public func setArchiveByDateSubfolders(_ enabled: Bool) throws {
        var updated = audioStorageManager.loadConfig()
        updated.archiveByDateSubfolders = enabled
        try audioStorageManager.saveConfig(updated)
        storageConfig = updated
    }

    public func setObsidianVaultFolder(_ folderURL: URL) throws {
        let didStart = bookmarkResolver.startAccessing(folderURL)
        defer {
            if didStart {
                bookmarkResolver.stopAccessing(folderURL)
            }
        }
        let bookmark = try bookmarkResolver.createBookmark(for: folderURL)
        var updated = deliverySettings
        updated.obsidian.vaultBookmarkData = bookmark
        updated.obsidian.vaultDisplayName = folderURL.lastPathComponent
        updated.obsidian.enabled = true
        try saveDeliverySettings(updated)
    }

    public func setGoogleDriveDeliveryFolder(_ folderURL: URL) throws {
        let didStart = bookmarkResolver.startAccessing(folderURL)
        defer {
            if didStart {
                bookmarkResolver.stopAccessing(folderURL)
            }
        }
        let bookmark = try bookmarkResolver.createBookmark(for: folderURL)
        var updated = deliverySettings
        updated.googleDrive.bookmarkData = bookmark
        updated.googleDrive.folderDisplayName = folderURL.lastPathComponent
        updated.googleDrive.mode = .localSyncedFolder
        updated.googleDrive.enabled = true
        try saveDeliverySettings(updated)
    }

    public func saveRecordedAudio(
        from stagingURL: URL,
        title: String,
        source: AudioSourceMode,
        date: Date
    ) throws -> SavedAudioArchiveResult {
        try audioStorageManager.saveAudioFile(
            from: stagingURL,
            title: title,
            sourceTag: source.sourceTag,
            date: date
        )
    }

    /// Saves companion screen artifacts (`_slides/` and `_screen.mp4`) FIRST, and moves `.m4a` LAST
    /// into the exact same archive folder so background Drive watchers always observe complete screen slides.
    public func saveRecordedAudioWithOptionalScreen(
        from stagingAudioURL: URL,
        screenResult: ScreenCaptureResult?,
        title: String,
        source: AudioSourceMode,
        date: Date
    ) async throws -> (audio: SavedAudioArchiveResult, screen: ArchivedScreenArtifacts?) {
        guard let screenResult else {
            let saved = try saveRecordedAudio(from: stagingAudioURL, title: title, source: source, date: date)
            return (saved, nil)
        }

        // Compute intended final destination inside active storage scope, archive screen artifacts FIRST, then save audio LAST.
        var archivedScreen: ArchivedScreenArtifacts? = nil
        let archiveByDate = audioStorageManager.loadConfig().archiveByDateSubfolders
        if let plannedDest = try? audioStorageManager.withScopedDirectoryAccess({ rootURL -> URL in
            let dest = RecordingOutputNaming.makeOutputURL(
                directory: rootURL,
                title: title,
                source: source,
                format: .m4a,
                date: date,
                archiveByDate: archiveByDate
            )
            return dest
        }) {
            // Run mux & archive inside scoped directory access
            archivedScreen = try? await audioStorageManager.withScopedDirectoryAccess { _ in
                await ScreenArtifactNaming.archiveScreenArtifacts(
                    result: screenResult,
                    audioDestinationURL: plannedDest,
                    audioStagingOrFinalURL: stagingAudioURL
                )
            }
        }

        let savedAudio = try saveRecordedAudio(from: stagingAudioURL, title: title, source: source, date: date)

        // A collision or failed move must never replace another meeting's files.
        if let screen = archivedScreen {
            func relocate(_ source: URL?, to target: URL) -> URL? {
                guard let source, source.standardizedFileURL != target.standardizedFileURL else { return source }
                do {
                    try FileManager.default.moveItem(at: source, to: target)
                    return target
                } catch {
                    return source
                }
            }
            let slides = relocate(screen.slidesDirectoryURL, to: ScreenArtifactNaming.companionSlidesDirectoryURL(forAudioURL: savedAudio.finalURL))
            let video = relocate(screen.videoURL, to: ScreenArtifactNaming.companionScreenVideoURL(forAudioURL: savedAudio.finalURL))
            archivedScreen = ArchivedScreenArtifacts(
                videoURL: video, slidesDirectoryURL: slides,
                manifestURL: screen.manifestURL == nil ? nil : slides?.appendingPathComponent("manifest.json"),
                capturedFrameCount: screen.capturedFrameCount, videoSizeBytes: screen.videoSizeBytes
            )
        }

        return (savedAudio, archivedScreen)
    }

    /// Copies an external user-selected file into a temporary staging file before calling
    /// `AudioStorageManager.saveAudioFile`, guaranteeing the original external file is never deleted.
    public func stageAndImportExternalAudio(
        from externalURL: URL,
        title: String,
        source: AudioSourceMode = .externalMic,
        date: Date = Date()
    ) throws -> SavedAudioArchiveResult {
        try ExternalAudioImporter.importSafely(
            from: externalURL,
            storageManager: audioStorageManager,
            title: title,
            source: source,
            date: date
        )
    }

    public func openActiveStorageFolderInFinder(selecting fileURL: URL? = nil) {
        if let fileURL {
            do {
                try audioStorageManager.withScopedDirectoryAccess { _ in
                    if FileManager.default.fileExists(atPath: fileURL.path) {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    }
                }
                return
            } catch {
                // Fall back to opening root below
            }
        }
        _ = try? audioStorageManager.withScopedDirectoryAccess { rootURL in
            try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            NSWorkspace.shared.open(rootURL)
        }
    }

    // MARK: - Library Scanning (Sandbox & Scoped Bookmark Safe)

    public func scanLibrary(includeExternalVaults: Bool) -> [ArchivedRecordingItem] {
        Self.scanLibrarySnapshot(
            storageManager: audioStorageManager,
            deliverySettings: deliverySettings,
            recordsByFileName: workflowRecordsByFileName,
            bookmarkResolver: bookmarkResolver,
            includeExternalVaults: includeExternalVaults
        )
    }

    public nonisolated static func scanLibrarySnapshot(
        storageManager: AudioStorageManager,
        deliverySettings: DeliverySettings,
        recordsByFileName: [String: RecordingWorkflowRecord],
        bookmarkResolver: any BookmarkResolving,
        includeExternalVaults: Bool
    ) -> [ArchivedRecordingItem] {
        let scanned: [ArchivedRecordingItem] = (try? storageManager.withScopedDirectoryAccess { rootURL -> [ArchivedRecordingItem] in
            var obsidianRoot = RecordingLibraryScanner.defaultObsidianTranscriptDirectory
            let localOutputRoot = RecordingLibraryScanner.defaultLocalOutputDirectory
            var obsidianAccessURL: URL?
            var didStartObsidian = false

            if includeExternalVaults,
               let obsBookmark = deliverySettings.obsidian.vaultBookmarkData,
               let resolved = try? bookmarkResolver.resolveBookmark(obsBookmark) {
                didStartObsidian = bookmarkResolver.startAccessing(resolved.url)
                obsidianAccessURL = resolved.url
                let subfolder = deliverySettings.obsidian.transcriptsSubfolder.trimmingCharacters(in: .whitespacesAndNewlines)
                obsidianRoot = subfolder.isEmpty ? resolved.url : resolved.url.appendingPathComponent(subfolder, isDirectory: true)
            }
            defer {
                if didStartObsidian, let obsidianAccessURL {
                    bookmarkResolver.stopAccessing(obsidianAccessURL)
                }
            }

            let baseItems = RecordingLibraryScanner.scanRecordings(
                driveRoot: rootURL,
                obsidianRoot: obsidianRoot,
                localOutputRoot: localOutputRoot,
                includeExternalVaults: includeExternalVaults
            )

            return baseItems.map { item in
                guard let record = recordsByFileName[item.fileName] else {
                    return item
                }
                let cachedMD = record.minutesMarkdownPath.flatMap { path -> URL? in
                    let url = URL(fileURLWithPath: path)
                    return FileManager.default.fileExists(atPath: url.path) ? url : nil
                }
                let cachedJSON = record.minutesJSONPath.flatMap { path -> URL? in
                    let url = URL(fileURLWithPath: path)
                    return FileManager.default.fileExists(atPath: url.path) ? url : nil
                }
                let cachedENJSON = record.englishMinutesJSONPath.flatMap { path -> URL? in
                    let url = URL(fileURLWithPath: path)
                    return FileManager.default.fileExists(atPath: url.path) ? url : nil
                }
                let cachedObs = record.obsidianLocalPath.flatMap { path -> URL? in
                    let url = URL(fileURLWithPath: path)
                    return FileManager.default.fileExists(atPath: url.path) ? url : nil
                }
                let cachedBrief = record.visualBriefMarkdownPath.flatMap { path -> URL? in
                    let url = URL(fileURLWithPath: path)
                    return FileManager.default.fileExists(atPath: url.path) ? url : nil
                }
                let recordNotionURL = record.notionExternalURL.flatMap(URL.init(string:))
                return ArchivedRecordingItem(
                    id: item.id,
                    fileURL: item.fileURL,
                    fileName: item.fileName,
                    relativePath: item.relativePath,
                    title: item.title,
                    dateString: item.dateString,
                    timeString: item.timeString,
                    yearMonth: item.yearMonth,
                    sourceTag: item.sourceTag,
                    fileSizeBytes: item.fileSizeBytes,
                    durationSeconds: item.durationSeconds,
                    modifiedAt: item.modifiedAt,
                    obsidianTranscriptURL: item.obsidianTranscriptURL ?? cachedObs,
                    localMinutesMarkdownURL: item.localMinutesMarkdownURL ?? cachedMD,
                    localMinutesJSONURL: item.localMinutesJSONURL ?? cachedJSON,
                    localEnglishMinutesJSONURL: item.localEnglishMinutesJSONURL ?? cachedENJSON,
                    screenVideoURL: item.screenVideoURL,
                    slidesDirectoryURL: item.slidesDirectoryURL,
                    slidesManifestURL: item.slidesManifestURL,
                    visualBriefMarkdownURL: item.visualBriefMarkdownURL ?? cachedBrief,
                    notionPageURL: item.notionPageURL ?? recordNotionURL,
                    notionSyncStatus: item.notionSyncStatus ?? (recordNotionURL != nil ? "synced" : nil)
                )
            }
        }) ?? []

        return scanned
    }

    // MARK: - 30-Day Soft-Delete Trash Operations (Scoped Bookmark Safe)

    public nonisolated static func listTrashedSnapshot(
        storageManager: AudioStorageManager
    ) -> [TrashedRecordingItem] {
        (try? storageManager.withScopedDirectoryAccess { rootURL in
            RecordingTrashManager.listTrashed(storageRoot: rootURL)
        }) ?? []
    }

    @discardableResult
    public func moveRecordingToTrash(_ item: ArchivedRecordingItem) throws -> TrashedRecordingItem {
        try audioStorageManager.withScopedDirectoryAccess { rootURL in
            try RecordingTrashManager.moveToTrash(item, storageRoot: rootURL)
        }
    }

    @discardableResult
    public func restoreTrashedRecording(_ trashed: TrashedRecordingItem) throws -> URL {
        try audioStorageManager.withScopedDirectoryAccess { rootURL in
            try RecordingTrashManager.restore(trashed, storageRoot: rootURL)
        }
    }

    public func permanentlyDeleteTrashedRecording(_ trashed: TrashedRecordingItem) throws {
        try audioStorageManager.withScopedDirectoryAccess { rootURL in
            try RecordingTrashManager.permanentlyDelete(trashed, storageRoot: rootURL)
        }
    }

    @discardableResult
    public func emptyTrash() throws -> Int {
        try audioStorageManager.withScopedDirectoryAccess { rootURL in
            try RecordingTrashManager.emptyTrash(storageRoot: rootURL)
        }
    }

    public func trashedAudioURL(for trashed: TrashedRecordingItem) -> URL? {
        try? audioStorageManager.withScopedDirectoryAccess { rootURL in
            trashed.trashedAudioURL(storageRoot: rootURL)
        }
    }

    // MARK: - End-to-End Transcription, Minutes Generation & Multi-App Delivery

    public func makeCoordinator() -> MeetingWorkflowCoordinator {
        let transcriber = CompositeAudioTranscriber(
            transport: httpTransport,
            appleSpeechRecognizer: speechRecognizer
        )
        let generator = CompositeMinutesGenerator(transport: httpTransport)
        let visualAnalyzer = CompositeScreenVisualAnalyzer(transport: httpTransport)
        let orchestrator = DeliveryOrchestrator(
            httpTransport: httpTransport,
            bookmarkResolver: bookmarkResolver
        )
        return MeetingWorkflowCoordinator(
            transcriber: transcriber,
            minutesGenerator: generator,
            visualAnalyzer: visualAnalyzer,
            deliveryOrchestrator: orchestrator
        )
    }

    private func withReadableAudioAccess<T>(
        for fileURL: URL,
        _ body: () async throws -> T
    ) async throws -> T {
        let didStartFileScope = fileURL.startAccessingSecurityScopedResource()
        defer {
            if didStartFileScope {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }
        if audioStorageManager.loadConfig().activePreset == .appDocuments ||
            FileManager.default.isReadableFile(atPath: fileURL.path) {
            return try await body()
        }
        return try await audioStorageManager.withScopedDirectoryAccess { _ in
            try await body()
        }
    }

    public func processRecording(
        audioFileURL: URL,
        title: String?,
        date: String?,
        time: String?,
        meetingApp: String,
        sourceTag: String
    ) async throws -> MeetingWorkflowResult {
        let coordinator = makeCoordinator()
        let currentAI = aiConfig
        let currentDelivery = deliverySettings

        let result = try await withReadableAudioAccess(for: audioFileURL) {
            try await coordinator.processRecording(
                audioFileURL: audioFileURL,
                title: title,
                date: date,
                time: time,
                meetingApp: meetingApp,
                sourceTag: sourceTag,
                aiConfig: currentAI,
                deliverySettings: currentDelivery,
                keychain: self.keychain
            )
        }

        let briefPath: String? = result.minutesMarkdownURL.flatMap { mdURL -> String? in
            let dir = mdURL.deletingLastPathComponent()
            let base = mdURL.lastPathComponent.replacingOccurrences(of: ".minutes.md", with: ".visual-brief.md")
            let candidate = dir.appendingPathComponent(base)
            return FileManager.default.fileExists(atPath: candidate.path) ? candidate.path : nil
        }

        let record = RecordingWorkflowRecord(
            recordingFileName: audioFileURL.lastPathComponent,
            transcriptText: result.transcript.text,
            minutesMarkdownPath: result.minutesMarkdownURL?.path,
            minutesJSONPath: result.minutesJSONURL?.path,
            englishMinutesJSONPath: result.englishMinutesJSONURL?.path,
            visualBriefMarkdownPath: briefPath,
            deliveryReport: result.deliveryReport
        )
        saveWorkflowRecord(record)
        return result
    }

    public func retryDelivery(for item: ArchivedRecordingItem) async throws -> DeliveryExecutionReport {
        if let existing = workflowRecordsByFileName[item.fileName],
           let jsonPath = existing.minutesJSONPath,
           let jsonData = try? Data(contentsOf: URL(fileURLWithPath: jsonPath)),
           let minutes = try? JSONDecoder().decode(MeetingMinutesDocument.self, from: jsonData) {
            let enMinutes: MeetingMinutesDocument? = {
                if let enPath = existing.englishMinutesJSONPath,
                   let data = try? Data(contentsOf: URL(fileURLWithPath: enPath)),
                   let decoded = try? JSONDecoder().decode(MeetingMinutesDocument.self, from: data) {
                    return decoded
                }
                let siblingEN = URL(fileURLWithPath: jsonPath.replacingOccurrences(of: ".minutes.json", with: ".minutes.en.json"))
                if siblingEN.path != jsonPath,
                   let data = try? Data(contentsOf: siblingEN),
                   let decoded = try? JSONDecoder().decode(MeetingMinutesDocument.self, from: data) {
                    return decoded
                }
                return nil
            }()
            let mdURL = existing.minutesMarkdownPath.map { URL(fileURLWithPath: $0) }
            let mdText = (mdURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) })
                ?? MinutesMarkdownRenderer.renderWrittenChinese(minutes: minutes, englishMinutes: enMinutes)

            let transcript = TranscriptResult(
                providerUsed: "cached",
                modelUsed: "cached",
                language: minutes.metadata.language,
                onDevice: false,
                durationSeconds: item.durationSeconds,
                turns: [],
                text: existing.transcriptText
            )
            let orchestrator = DeliveryOrchestrator(
                httpTransport: httpTransport,
                bookmarkResolver: bookmarkResolver
            )
            let report = try await withReadableAudioAccess(for: item.fileURL) {
                let (sha256, byteSize) = self.computeFileDigest(at: item.fileURL)
                let context = DeliveryContext(
                    audioFileURL: item.fileURL,
                    recordingFileName: item.fileName,
                    title: item.title,
                    date: item.dateString,
                    time: item.timeString,
                    meetingApp: "",
                    sourceTag: item.sourceTag,
                    attendees: minutes.metadata.attendees,
                    audioSHA256: sha256,
                    audioByteSize: byteSize,
                    transcript: transcript,
                    minutes: minutes,
                    englishMinutes: enMinutes,
                    minutesMarkdown: mdText,
                    minutesMarkdownFileURL: mdURL,
                    minutesJSONFileURL: URL(fileURLWithPath: jsonPath),
                    driveLocalPath: item.fileURL.path,
                    driveURL: existing.driveExternalURL,
                    notionPageURL: item.notionPageURL?.absoluteString ?? existing.notionExternalURL
                )
                return await orchestrator.deliverAll(
                    settings: self.deliverySettings,
                    context: context,
                    keychain: self.keychain
                )
            }
            var updated = existing
            updated.deliveryReport = report
            updated.updatedAtISO8601 = DeliveryTimestamp.currentISO8601()
            saveWorkflowRecord(updated)
            return report
        }

        // No cached minutes yet -> run full transcription + generation + delivery pipeline
        let fullResult = try await processRecording(
            audioFileURL: item.fileURL,
            title: item.title,
            date: item.dateString,
            time: item.timeString,
            meetingApp: "",
            sourceTag: item.sourceTag
        )
        return fullResult.deliveryReport
    }

    // MARK: - Structured Minutes Loading, On-Demand English Translation & Executive Recap Mail

    public func saveDefaultEmailRecapLanguage(_ language: EmailRecapLanguage) {
        var updated = deliverySettings
        updated.email.recapLanguage = language
        try? saveDeliverySettings(updated)
    }

    public var canSendDirectEmail: Bool {
        guard deliverySettings.email.method != .systemMailCompose else { return false }
        let sender = deliverySettings.email.senderEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard EmailAddressValidator.isValid(sender) else { return false }
        switch deliverySettings.email.method {
        case .directSMTP:
            return !deliverySettings.email.smtpHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && hasSecret(for: .emailSmtpPassword)
        case .transactionalAPI:
            return hasSecret(for: .emailProviderApiKey)
        case .systemMailCompose:
            return false
        }
    }

    public func loadStructuredMinutes(for item: ArchivedRecordingItem) throws -> ResolvedEmailMinutesData {
        try Self.resolveMinutes(for: item, record: workflowRecordsByFileName[item.fileName],
                                vaultBookmark: deliverySettings.obsidian.vaultBookmarkData, bookmarkResolver: bookmarkResolver)
    }

    func loadRecapPreview(for item: ArchivedRecordingItem) async throws -> ResolvedEmailMinutesData {
        // Take the controller snapshot on the main actor. The child does file I/O
        // and decoding outside it, with cancellation tied to the sheet.
        let record = workflowRecordsByFileName[item.fileName]
        let bookmark = deliverySettings.obsidian.vaultBookmarkData
        let resolver = bookmarkResolver
        async let result = Self.resolveMinutes(for: item, record: record, vaultBookmark: bookmark,
                                               bookmarkResolver: resolver, previewOnly: true)
        return try await result
    }

    nonisolated static func resolveMinutes(
        for item: ArchivedRecordingItem, record: RecordingWorkflowRecord?,
        vaultBookmark: Data?, bookmarkResolver: any BookmarkResolving, previewOnly: Bool = false
    ) throws -> ResolvedEmailMinutesData {
        let decoder = JSONDecoder()
        func firstDocument(_ candidates: [URL?]) throws -> (URL?, MeetingMinutesDocument?) {
            var tried = Set<URL>()
            for case let url? in candidates where tried.insert(url).inserted {
                try Task.checkCancellation()
                if let data = try? Data(contentsOf: url),
                   let doc = try? decoder.decode(MeetingMinutesDocument.self, from: data) {
                    return (url, doc)
                }
            }
            return (nil, nil)
        }

        // Both writers use the same stem. Never enumerate a shared directory
        // and take another recording's first available JSON or translation.
        let savedMarkdown = record?.minutesMarkdownPath.map { URL(fileURLWithPath: $0) }
        let mdURL: URL?
        if let savedMarkdown, let scanned = item.localMinutesMarkdownURL, savedMarkdown != scanned,
           !FileManager.default.fileExists(atPath: savedMarkdown.path) {
            mdURL = scanned
        } else {
            mdURL = savedMarkdown ?? item.localMinutesMarkdownURL
        }
        let siblingJSON = mdURL.flatMap { url in
            url.lastPathComponent.lowercased().hasSuffix(".minutes.md")
                ? url.deletingPathExtension().appendingPathExtension("json") : nil
        }
        let (resolvedJSONURL, decodedMinutes) = try firstDocument([
            record?.minutesJSONPath.map { URL(fileURLWithPath: $0) },
            siblingJSON, item.localMinutesJSONURL
        ])
        let siblingEnglish = (resolvedJSONURL ?? siblingJSON).flatMap { url in
            url.lastPathComponent.lowercased().hasSuffix(".minutes.json")
                ? url.deletingPathExtension().appendingPathExtension("en.json") : nil
        }
        let (resolvedENJSONURL, decodedENMinutes) = try firstDocument([
            record?.englishMinutesJSONPath.map { URL(fileURLWithPath: $0) },
            siblingEnglish, item.localEnglishMinutesJSONURL
        ])

        try Task.checkCancellation()
        let needsMarkdown = !previewOnly || decodedMinutes == nil
        let rawMDText = needsMarkdown ? mdURL.flatMap {
            Self.readTextFromScopedFile($0, vaultBookmark: vaultBookmark, bookmarkResolver: bookmarkResolver)
        } : nil

        var finalChinese: MeetingMinutesDocument
        let finalMD: String
        if let decodedMinutes {
            finalChinese = decodedMinutes
            finalMD = previewOnly ? "" : rawMDText ?? MinutesMarkdownRenderer.renderWrittenChinese(
                minutes: decodedMinutes,
                englishMinutes: decodedENMinutes
            )
        } else if let rawMDText, !rawMDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalChinese = MeetingMinutesDocument(
                metadata: MinutesMetadata(
                    title: item.title,
                    date: item.dateString,
                    time: item.timeString,
                    duration: item.formattedDuration,
                    sourceFile: item.fileName,
                    generatedAt: DeliveryTimestamp.currentISO8601()
                ),
                executiveSummary: rawMDText
            )
            finalMD = rawMDText
        } else {
            throw AppStoreError.invalidInput(uiText("此錄音尚未產出會議紀要，請先執行「重新整理」生成紀要後再寄出 Recap 郵件。"))
        }

        if finalChinese.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalChinese.metadata.title = item.title
        }
        if finalChinese.metadata.date.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalChinese.metadata.date = item.dateString
        }
        if (finalChinese.metadata.time ?? "").isEmpty {
            finalChinese.metadata.time = item.timeString
        }
        if (finalChinese.metadata.duration ?? "").isEmpty || finalChinese.metadata.duration == "00:00:00" {
            if item.durationSeconds > 0 {
                finalChinese.metadata.duration = item.formattedDuration
            }
        }

        var finalEnglish = decodedENMinutes
        if finalEnglish != nil {
            if (finalEnglish?.metadata.date ?? "").isEmpty {
                finalEnglish?.metadata.date = finalChinese.metadata.date
            }
            if (finalEnglish?.metadata.time ?? "").isEmpty {
                finalEnglish?.metadata.time = finalChinese.metadata.time
            }
            if (finalEnglish?.metadata.duration ?? "").isEmpty || finalEnglish?.metadata.duration == "00:00:00" {
                finalEnglish?.metadata.duration = finalChinese.metadata.duration
            }
        }

        return ResolvedEmailMinutesData(
            chineseMinutes: finalChinese,
            englishMinutes: finalEnglish,
            minutesMarkdown: finalMD,
            minutesMarkdownURL: mdURL,
            minutesJSONURL: resolvedJSONURL,
            englishMinutesJSONURL: resolvedENJSONURL,
            driveURL: record?.driveExternalURL,
            notionPageURL: item.notionPageURL?.absoluteString ?? record?.notionExternalURL
        )
    }

    public func generateEnglishMinutesOnDemand(for item: ArchivedRecordingItem) async throws -> MeetingMinutesDocument {
        let resolved = try loadStructuredMinutes(for: item)
        if let existingEN = resolved.englishMinutes {
            return existingEN
        }

        // Native BYOK Swift AI path
        let plan = try AIConfigurationStore.resolveExecutionPlan(config: aiConfig, keychain: keychain)
        let generator = CompositeMinutesGenerator(transport: httpTransport)
        guard let english = try await generator.generateEnglishMinutes(from: resolved.chineseMinutes, plan: plan) else {
            throw AppStoreError.providerBadResponse(
                provider: uiText("AI 翻譯"),
                message: uiText("無法產出英文會議 Recap，請稍後再試。")
            )
        }

        if let zhJSONURL = resolved.minutesJSONURL {
            let enURL = URL(fileURLWithPath: zhJSONURL.path.replacingOccurrences(of: ".minutes.json", with: ".minutes.en.json"))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let encoded = try? encoder.encode(english),
               let text = String(data: encoded, encoding: .utf8) {
                try? text.write(to: enURL, atomically: true, encoding: .utf8)
                if var existingRecord = workflowRecordsByFileName[item.fileName] {
                    existingRecord.englishMinutesJSONPath = enURL.path
                    existingRecord.updatedAtISO8601 = DeliveryTimestamp.currentISO8601()
                    saveWorkflowRecord(existingRecord)
                }
            }
        }
        return english
    }

    public func buildMailComposePayload(for item: ArchivedRecordingItem) throws -> MailComposePayload {
        try buildMailComposePayload(
            for: item,
            language: deliverySettings.email.recapLanguage,
            recipientsOverride: nil,
            ccOverride: nil,
            subjectOverride: nil,
            attachMarkdown: nil,
            includeLinks: true,
            allowEmptyRecipients: false,
            englishMinutesOverride: nil
        )
    }

    public func buildMailComposePayload(
        for item: ArchivedRecordingItem,
        language: EmailRecapLanguage,
        recipientsOverride: [String]? = nil,
        ccOverride: [String]? = nil,
        subjectOverride: String? = nil,
        attachMarkdown: Bool? = nil,
        includeLinks: Bool = true,
        allowEmptyRecipients: Bool = true,
        englishMinutesOverride: MeetingMinutesDocument? = nil
    ) throws -> MailComposePayload {
        let resolved = try loadStructuredMinutes(for: item)

        var effectiveEmailConfig = deliverySettings.email
        effectiveEmailConfig.recapLanguage = language
        if let attachMarkdown {
            effectiveEmailConfig.attachMarkdownFile = attachMarkdown
        }
        if let recipientsOverride {
            effectiveEmailConfig.recipientEmails = recipientsOverride
        } else if effectiveEmailConfig.recipientEmails.isEmpty,
                  !effectiveEmailConfig.senderEmail.isEmpty {
            effectiveEmailConfig.recipientEmails = [effectiveEmailConfig.senderEmail]
        }
        if let ccOverride {
            effectiveEmailConfig.ccEmails = ccOverride
        }
        if !allowEmptyRecipients && effectiveEmailConfig.recipientEmails.isEmpty {
            throw AppStoreError.invalidInput(uiText("尚未設定收件人電子郵件地址，請輸入收件人或至「設定 → 分享與同步」填寫。"))
        }

        let effectiveEnglish = englishMinutesOverride ?? resolved.englishMinutes
        let context = DeliveryContext(
            audioFileURL: item.fileURL,
            recordingFileName: item.fileName,
            title: resolved.chineseMinutes.metadata.title,
            date: resolved.chineseMinutes.metadata.date,
            time: resolved.chineseMinutes.metadata.time ?? item.timeString,
            sourceTag: item.sourceTag,
            attendees: resolved.chineseMinutes.metadata.attendees,
            transcript: TranscriptResult(
                providerUsed: "cached",
                modelUsed: "cached",
                language: "zh-TW",
                onDevice: false,
                durationSeconds: item.durationSeconds,
                turns: [],
                text: ""
            ),
            minutes: resolved.chineseMinutes,
            englishMinutes: effectiveEnglish,
            minutesMarkdown: resolved.minutesMarkdown,
            minutesMarkdownFileURL: resolved.minutesMarkdownURL,
            minutesJSONFileURL: resolved.minutesJSONURL,
            driveURL: resolved.driveURL,
            notionPageURL: resolved.notionPageURL
        )

        let emailService = EmailDeliveryService(httpTransport: httpTransport)
        return try emailService.buildMailComposePayload(
            config: effectiveEmailConfig,
            context: context,
            languageOverride: language,
            subjectOverride: subjectOverride,
            allowEmptyRecipients: allowEmptyRecipients,
            includeLinks: includeLinks
        )
    }

    public func sendDirectEmail(
        for item: ArchivedRecordingItem,
        language: EmailRecapLanguage,
        recipients: [String],
        cc: [String],
        subject: String,
        attachMarkdown: Bool,
        includeLinks: Bool,
        englishMinutesOverride: MeetingMinutesDocument? = nil
    ) async throws -> DeliveryDestinationResult {
        guard deliverySettings.email.method != .systemMailCompose else {
            throw AppStoreError.invalidInput(uiText("目前郵件方式設為「系統郵件 App 草稿」，請點擊「在郵件 App 開啟」或於設定切換為 SMTP／郵件 API。"))
        }
        let resolved = try loadStructuredMinutes(for: item)
        var effectiveEmailConfig = deliverySettings.email
        effectiveEmailConfig.enabled = true
        effectiveEmailConfig.recapLanguage = language
        effectiveEmailConfig.recipientEmails = recipients
        effectiveEmailConfig.ccEmails = cc
        effectiveEmailConfig.attachMarkdownFile = attachMarkdown
        if !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            effectiveEmailConfig.subjectTemplate = subject
        }

        let context = DeliveryContext(
            audioFileURL: item.fileURL,
            recordingFileName: item.fileName,
            title: resolved.chineseMinutes.metadata.title,
            date: resolved.chineseMinutes.metadata.date,
            time: resolved.chineseMinutes.metadata.time ?? item.timeString,
            sourceTag: item.sourceTag,
            attendees: resolved.chineseMinutes.metadata.attendees,
            transcript: TranscriptResult(
                providerUsed: "cached",
                modelUsed: "cached",
                language: "zh-TW",
                onDevice: false,
                durationSeconds: item.durationSeconds,
                turns: [],
                text: ""
            ),
            minutes: resolved.chineseMinutes,
            englishMinutes: englishMinutesOverride ?? resolved.englishMinutes,
            minutesMarkdown: resolved.minutesMarkdown,
            minutesMarkdownFileURL: resolved.minutesMarkdownURL,
            minutesJSONFileURL: resolved.minutesJSONURL,
            driveURL: includeLinks ? resolved.driveURL : nil,
            notionPageURL: includeLinks ? resolved.notionPageURL : nil
        )

        let emailService = EmailDeliveryService(httpTransport: httpTransport)
        return await emailService.deliver(config: effectiveEmailConfig, context: context, keychain: keychain)
    }

    @discardableResult
    public func presentMailComposePayload(_ payload: MailComposePayload) -> (opened: Bool, message: String) {
        let recipientSummary = payload.to.isEmpty
            ? uiText("（請於郵件視窗填寫收件人）")
            : uiText("（收件人：{0}）", payload.to.joined(separator: "、"))

        // Primary path: Open a native X-Unsent: 1 HTML .eml draft in Apple Mail so tables, cards,
        // badges, headings, and spacing render crisply via WebKit instead of flattened RTF/plain text.
        if let mailAppURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") {
            let attachmentName: String?
            let attachmentData: Data?
            if let attachmentURL = payload.attachmentURL,
               let data = try? Data(contentsOf: attachmentURL) {
                attachmentName = attachmentURL.lastPathComponent
                attachmentData = data
            } else {
                attachmentName = nil
                attachmentData = nil
            }
            let emlData = EmailMIMEBuilder.buildUnsentDraftEML(
                to: payload.to,
                cc: payload.cc,
                subject: payload.subject,
                plainTextBody: payload.plainTextBody,
                htmlBody: payload.htmlBody,
                attachmentFileName: attachmentName,
                attachmentData: attachmentData
            )
            let draftDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("MeetingRecorderMailDrafts", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: draftDir, withIntermediateDirectories: true)
                let draftURL = draftDir.appendingPathComponent("MeetingRecap_\(UUID().uuidString.prefix(8)).eml")
                try emlData.write(to: draftURL, options: .atomic)
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.open([draftURL], withApplicationAt: mailAppURL, configuration: config)
                return (true, uiText("已以完整 HTML 排版開啟 Apple Mail 草稿{0}。", recipientSummary))
            } catch {
                // Fall through to NSSharingService / mailto fallback
            }
        }

        if let service = NSSharingService(named: .composeEmail) {
            if !payload.to.isEmpty {
                service.recipients = payload.to
            }
            service.subject = payload.subject

            let richBody: Any
            if let htmlData = payload.htmlBody.data(using: .utf8),
               let attributed = try? NSAttributedString(
                data: htmlData,
                options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue
                ],
                documentAttributes: nil
               ) {
                richBody = attributed
            } else {
                richBody = payload.plainTextBody
            }

            var shareItems: [Any] = [richBody]
            if let attachmentURL = payload.attachmentURL,
               FileManager.default.fileExists(atPath: attachmentURL.path) {
                shareItems.append(attachmentURL)
            }
            if service.canPerform(withItems: shareItems) {
                service.perform(withItems: shareItems)
                return (true, uiText("已開啟系統「郵件」草稿{0}。", recipientSummary))
            }
            // Fallback to plain text if rich NSAttributedString is declined by sharing service
            var plainItems: [Any] = [payload.plainTextBody]
            if let attachmentURL = payload.attachmentURL,
               FileManager.default.fileExists(atPath: attachmentURL.path) {
                plainItems.append(attachmentURL)
            }
            if service.canPerform(withItems: plainItems) {
                service.perform(withItems: plainItems)
                return (true, uiText("已開啟系統「郵件」草稿{0}。", recipientSummary))
            }
        }
        if let mailtoURL = payload.mailtoURL(), NSWorkspace.shared.open(mailtoURL) {
            return (true, uiText("已開啟預設郵件應用程式草稿{0}。", recipientSummary))
        }
        return (false, uiText("郵件草稿已備妥（找不到可用的郵件應用程式，可複製內容或改用 SMTP／郵件 API）。"))
    }

    public func presentAppleMailCompose(for item: ArchivedRecordingItem) throws -> String {
        let payload = try buildMailComposePayload(for: item)
        let result = presentMailComposePayload(payload)
        if result.opened {
            return result.message
        }
        throw AppStoreError.emailDeliveryFailed(uiText("找不到可用的郵件應用程式，請複製 Recap 內容或改用 SMTP／Resend／SendGrid API 傳送。"))
    }

    // MARK: - Text Loading & Diagnostics

    public func readTextFromScopedFile(_ url: URL) -> String? {
        Self.readTextFromScopedFile(url, vaultBookmark: deliverySettings.obsidian.vaultBookmarkData,
                                    bookmarkResolver: bookmarkResolver)
    }

    private nonisolated static func readTextFromScopedFile(
        _ url: URL, vaultBookmark: Data?, bookmarkResolver: any BookmarkResolving
    ) -> String? {
        let didStart = url.startAccessingSecurityScopedResource()
        defer {
            if didStart {
                url.stopAccessingSecurityScopedResource()
            }
        }
        if let content = try? String(contentsOf: url, encoding: .utf8) {
            return content
        }
        if let obsBookmark = vaultBookmark,
           let resolved = try? bookmarkResolver.resolveBookmark(obsBookmark) {
            let started = bookmarkResolver.startAccessing(resolved.url)
            defer {
                if started {
                    bookmarkResolver.stopAccessing(resolved.url)
                }
            }
            return try? String(contentsOf: url, encoding: .utf8)
        }
        return nil
    }

    public static func summarizeReport(
        _ report: DeliveryExecutionReport,
        mailComposeOpened: Bool? = nil
    ) -> String {
        let parts = report.results.compactMap { res -> String? in
            switch res.status {
            case .skipped:
                return nil
            case .succeeded:
                return uiText("{0}：成功", res.destination.displayName)
            case .composePrepared:
                if mailComposeOpened == true {
                    return uiText("{0}：已開啟郵件草稿", res.destination.displayName)
                }
                return uiText("{0}：草稿已備妥（點擊開啟）", res.destination.displayName)
            case .failed:
                return uiText("{0}：失敗（{1}）", res.destination.displayName, res.errorMessage ?? uiText("未知錯誤"))
            }
        }
        return parts.isEmpty ? uiText("已完成會議紀要整理（尚未啟用外部傳送目的地）。") : parts.joined(separator: " ｜ ")
    }

    // MARK: - Record Store Persistence

    private func loadPersistedRecords() {
        guard let data = try? Data(contentsOf: recordsFileURL),
              let decoded = try? JSONDecoder().decode([String: RecordingWorkflowRecord].self, from: data) else {
            workflowRecordsByFileName = [:]
            return
        }
        workflowRecordsByFileName = decoded
    }

    private func saveWorkflowRecord(_ record: RecordingWorkflowRecord) {
        workflowRecordsByFileName[record.recordingFileName] = record
        do {
            try FileManager.default.createDirectory(
                at: recordsFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(workflowRecordsByFileName)
            try data.write(to: recordsFileURL, options: .atomic)
        } catch {
            // Non-fatal local cache write failure
        }
    }

    private func computeFileDigest(at fileURL: URL) -> (String, Int64) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return ("", 0)
        }
        defer { try? handle.close() }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, size)
    }
}

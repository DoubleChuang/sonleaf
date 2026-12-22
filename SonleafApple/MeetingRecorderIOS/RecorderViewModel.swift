import AVFoundation
import Combine
import Foundation
import MeetingRecorderCore
import MeetingRecorderKit

@MainActor
public protocol AppGroupStorageProviding: Sendable {
    func scanFinalizedRecordings(in directoryURL: URL?, isAppGroupSource: Bool) -> [RecordingItem]
    func readBroadcastStatus() -> BroadcastSessionStatus?
    func loadExportedMap() -> [String: String]
    func recordExport(fileName: String, destinationName: String)
    func writePendingMetadata(_ metadata: PendingRecordingMetadata)
    func readPendingMetadata() -> PendingRecordingMetadata?
}

extension AppGroupStorage: AppGroupStorageProviding {}

@MainActor
public final class RecorderViewModel: ObservableObject {
    public static let onboardingCompletedDefaultsKey = "dev.olk.sonleaf.hasCompletedOnboarding.v1"
    public static let autoProcessMinutesDefaultsKey = "dev.olk.sonleaf.autoProcessMinutes.v1"
    public static let knownSpeakerNamesDefaultsKey = "dev.olk.sonleaf.knownSpeakerNames.v1"

    @Published public var activeSourceMode: AudioSourceMode = .externalMic
    @Published public var meetingTitle: String = "" {
        didSet {
            syncPendingMetadataToAppGroup()
            if isRecordingExternal, let micRecorder = externalRecorder as? ExternalMicRecorder {
                micRecorder.updateActiveSessionMetadata(title: meetingTitle)
            }
        }
    }
    @Published public var selectedMeetingApp: SupportedMeetingApp = .teams {
        didSet {
            syncPendingMetadataToAppGroup()
            if isRecordingExternal, let micRecorder = externalRecorder as? ExternalMicRecorder {
                micRecorder.updateActiveSessionMetadata(meetingApp: selectedMeetingApp.rawValue)
            }
        }
    }
    @Published public var includeMicInReplayKit: Bool = true
    @Published public var autoExportEnabled: Bool {
        didSet {
            userDefaults.set(autoExportEnabled, forKey: ExportDestinationConfig.autoExportDefaultsKey)
        }
    }
    @Published public var autoProcessMinutesOnStop: Bool {
        didSet {
            userDefaults.set(autoProcessMinutesOnStop, forKey: Self.autoProcessMinutesDefaultsKey)
        }
    }

    @Published public private(set) var isRecordingExternal: Bool = false
    @Published public private(set) var isFinalizingExternal: Bool = false
    @Published public private(set) var isPausedByInterruption: Bool = false
    @Published public private(set) var sealedSegmentCount: Int = 0
    @Published public private(set) var isBroadcastingInternal: Bool = false
    @Published public private(set) var elapsedSeconds: TimeInterval = 0
    @Published public private(set) var audioLevel: Float = 0
    @Published public private(set) var recordings: [RecordingItem] = []
    @Published public private(set) var linkedFolderDisplayName: String?
    @Published public var statusMessage: String?
    @Published public var errorMessage: String?

    // Standalone App Store state
    @Published public var aiConfig: AIConfiguration
    @Published public var deliverySettings: DeliverySettings
    @Published public private(set) var storageConfig: AudioStorageConfig
    @Published public var hasCompletedOnboarding: Bool {
        didSet {
            userDefaults.set(hasCompletedOnboarding, forKey: Self.onboardingCompletedDefaultsKey)
        }
    }
    @Published public private(set) var storedCredentialAccounts: Set<CredentialAccount> = []
    @Published public private(set) var isProcessingWorkflow: Bool = false
    @Published public private(set) var processingRecordingID: String?
    @Published public private(set) var workflowResultsByFilePath: [String: MeetingWorkflowResult] = [:]
    @Published public private(set) var deliveryReportsByFileName: [String: DeliveryExecutionReport] = [:]
    @Published public var activeMailComposePayload: MailComposePayload?
    @Published public private(set) var isTestingConnection: Bool = false
    @Published public var connectionTestMessage: String?

    // Post-recording Speaker Voice Labeling state
    @Published public var meetingAttendeesInput: String = ""
    @Published public private(set) var awaitingSpeakersFileNames: Set<String> = []
    @Published public private(set) var unconfirmedSpeakerCountByFileName: [String: Int] = [:]
    @Published public var recentRecordingForSpeakerLabeling: RecordingItem?
    @Published public private(set) var knownSpeakerNames: [String] = []
    @Published public private(set) var isApplyingSpeakerLabels: Bool = false

    // Apple Watch connectivity state
    @Published public private(set) var isWatchPaired: Bool = false
    @Published public private(set) var isWatchAppInstalled: Bool = false
    @Published public private(set) var isWatchReachable: Bool = false
    @Published public private(set) var receivedWatchRecordingCount: Int = 0

    public let audioStorageManager: AudioStorageManager
    public let bookmarkResolver: any BookmarkResolving
    private let appGroupStorage: any AppGroupStorageProviding
    private let driveExporter: any DriveExporting
    private let externalRecorder: any ExternalAudioCapturing
    private let localRecordingsDirectory: URL
    private let userDefaults: UserDefaults
    private let keychain: any KeychainStoring
    private let aiConfigStore: AIConfigurationStore
    private let deliverySettingsStore: DeliverySettingsStore
    private let watchConnectivity: WatchConnectivityManager
    private let workflowCoordinator: MeetingWorkflowCoordinator
    private let deliveryOrchestrator: DeliveryOrchestrator
    private var meteringTimer: Timer?
    private var activeStagingRecordingURL: URL?
    private var activeRecordingStartDate: Date?
    private var isRecoveringSessions: Bool = false
    private var finalizingSessionDirectoryPaths: Set<String> = []
    private var finalizingTempFilePaths: Set<String> = []
    private var lastWatchStatusPushTime: Date = .distantPast

    public init(
        appGroupStorage: any AppGroupStorageProviding = AppGroupStorage(),
        driveExporter: any DriveExporting = GoogleDriveExporter(),
        externalRecorder: any ExternalAudioCapturing = ExternalMicRecorder(),
        localRecordingsDirectory: URL? = nil,
        userDefaults: UserDefaults = .standard,
        keychain: any KeychainStoring = AppleKeychainStore(service: RecorderViewModel.defaultCredentialService),
        aiConfigStore: AIConfigurationStore? = nil,
        deliverySettingsStore: DeliverySettingsStore? = nil,
        audioStorageManager: AudioStorageManager? = nil,
        bookmarkResolver: any BookmarkResolving = DefaultBookmarkResolver(),
        workflowCoordinator: MeetingWorkflowCoordinator? = nil,
        deliveryOrchestrator: DeliveryOrchestrator? = nil,
        watchConnectivity: WatchConnectivityManager? = nil
    ) {
        self.appGroupStorage = appGroupStorage
        self.driveExporter = driveExporter
        self.externalRecorder = externalRecorder
        self.userDefaults = userDefaults
        self.keychain = keychain
        self.bookmarkResolver = bookmarkResolver

        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let resolvedLocalDir = localRecordingsDirectory
            ?? docsDir.appendingPathComponent(AppGroupStorage.recordingsSubdirectory, isDirectory: true)
        self.localRecordingsDirectory = resolvedLocalDir

        let resolvedAIStore = aiConfigStore ?? AIConfigurationStore(userDefaults: userDefaults)
        let resolvedDeliveryStore = deliverySettingsStore ?? DeliverySettingsStore(userDefaults: userDefaults, keychain: keychain)
        let resolvedStorageManager = audioStorageManager ?? AudioStorageManager(
            appDocumentsRootURL: resolvedLocalDir,
            userDefaults: userDefaults,
            bookmarkResolver: bookmarkResolver
        )

        self.aiConfigStore = resolvedAIStore
        self.deliverySettingsStore = resolvedDeliveryStore
        self.watchConnectivity = watchConnectivity ?? WatchConnectivityManager()
        self.audioStorageManager = resolvedStorageManager

        let orchestrator = deliveryOrchestrator ?? DeliveryOrchestrator(
            httpTransport: URLSessionHTTPTransport(),
            bookmarkResolver: bookmarkResolver
        )
        self.deliveryOrchestrator = orchestrator

        if let workflowCoordinator {
            self.workflowCoordinator = workflowCoordinator
        } else {
            let speechRecognizer = IOSAppleSpeechTranscriber(audioStorageManager: resolvedStorageManager)
            let compositeTranscriber = CompositeAudioTranscriber(appleSpeechRecognizer: speechRecognizer)
            self.workflowCoordinator = MeetingWorkflowCoordinator(
                transcriber: compositeTranscriber,
                minutesGenerator: CompositeMinutesGenerator(),
                deliveryOrchestrator: orchestrator
            )
        }

        self.aiConfig = resolvedAIStore.load()
        self.deliverySettings = resolvedDeliveryStore.load()
        self.knownSpeakerNames = userDefaults.stringArray(forKey: Self.knownSpeakerNamesDefaultsKey) ?? []
        self.storageConfig = resolvedStorageManager.loadConfig()
        self.hasCompletedOnboarding = userDefaults.bool(forKey: Self.onboardingCompletedDefaultsKey)
        self.linkedFolderDisplayName = driveExporter.linkedFolderDisplayName
        self.autoExportEnabled = userDefaults.object(forKey: ExportDestinationConfig.autoExportDefaultsKey) as? Bool ?? true
        self.autoProcessMinutesOnStop = userDefaults.object(forKey: Self.autoProcessMinutesDefaultsKey) as? Bool ?? false

        if let micRecorder = externalRecorder as? ExternalMicRecorder {
            micRecorder.onInterruptionEndedOrStopped = { [weak self] reason in
                guard let self else { return }
                self.statusMessage = reason
                if self.isRecordingExternal {
                    self.stopExternalRecording()
                }
            }
            micRecorder.onStatusNotice = { [weak self] notice in
                guard let self else { return }
                self.statusMessage = notice
                self.isPausedByInterruption = micRecorder.isPausedByInterruption
                self.sealedSegmentCount = micRecorder.sealedSegmentCount
            }
            micRecorder.onSegmentSealed = { [weak self] _, _, _ in
                guard let self else { return }
                self.sealedSegmentCount = micRecorder.sealedSegmentCount
            }
        }

        refreshStoredCredentialAccounts()
        syncPendingMetadataToAppGroup()
        refreshRecordings()
        configureWatchConnectivity()
        Task { [weak self] in
            await self?.recoverUnfinalizedRecordingsAndInboxes()
        }
    }

    public var hasLinkedDriveFolder: Bool {
        driveExporter.hasLinkedFolder || storageConfig.activePreset == .googleDriveSync || deliverySettings.googleDrive.enabled
    }

    public var archiveDateTimeDisplay: String {
        let now = Date()
        return "\(RecordingNaming.hktIsoDate(for: now)) \(RecordingNaming.hktColonTime(for: now)) (HKT)"
    }

    public var archivePreviewPath: String {
        let now = Date()
        let subpath = storageConfig.archiveByDateSubfolders ? "\(RecordingNaming.hktArchiveSubpath(for: now))/" : ""
        let fileName = RecordingNaming.makeRecordingFileName(
            title: meetingTitle,
            meetingApp: selectedMeetingApp,
            sourceMode: activeSourceMode,
            date: now
        )
        return "\(storageConfig.interfaceName)/\(subpath)\(fileName)"
    }

    public var isAIConfigured: Bool {
        (try? AIConfigurationStore.resolveExecutionPlan(config: aiConfig, keychain: keychain)) != nil
    }

    func prepareAIEditor(_ editor: AISettingsDraft) {
        editor.prepare(store: aiConfigStore, keychain: keychain)
    }

    func reloadAI() {
        aiConfig = aiConfigStore.load()
        refreshStoredCredentialAccounts()
    }

    public nonisolated static var defaultCredentialService: String {
        "dev.olk.sonleaf.ios.credentials"
    }

    public var parsedAttendeesInput: [String] {
        meetingAttendeesInput
            .components(separatedBy: CharacterSet(charactersIn: ",，、\n;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Delete Recordings

    @discardableResult
    public func deleteRecording(_ item: RecordingItem) async -> Bool {
        errorMessage = nil
        do {
            try audioStorageManager.deleteAudioFile(at: item.fileURL)
        } catch {
            errorMessage = uiText("無法刪除手機錄音檔：{0}", redactError(error))
            return false
        }

        let fileNameKey = item.fileName
        recordings.removeAll { $0.id == item.id || $0.fileURL.standardizedFileURL == item.fileURL.standardizedFileURL }
        workflowResultsByFilePath.removeValue(forKey: item.filePath)
        deliveryReportsByFileName.removeValue(forKey: fileNameKey)
        awaitingSpeakersFileNames.remove(fileNameKey)
        unconfirmedSpeakerCountByFileName.removeValue(forKey: fileNameKey)
        if recentRecordingForSpeakerLabeling?.id == item.id {
            recentRecordingForSpeakerLabeling = nil
        }

        statusMessage = uiText("已刪除手機錄音：{0}", item.fileName)
        return true
    }

    @discardableResult
    public func deleteRecordings(_ items: [RecordingItem]) async -> Int {
        var deletedCount = 0
        for item in items {
            if await deleteRecording(item) {
                deletedCount += 1
            }
        }
        if deletedCount > 0 {
            statusMessage = uiText("已刪除 {0} 筆手機錄音。", deletedCount)
        }
        return deletedCount
    }

    // MARK: - Post-Recording Speaker Voice Labeling

    public func rememberSpeakerNames(_ names: [String]) {
        var merged = knownSpeakerNames
        var seen = Set(merged.map { $0.lowercased() })
        for raw in names {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, !Self.isGenericSpeakerLabel(clean) else { continue }
            if seen.insert(clean.lowercased()).inserted {
                merged.insert(clean, at: 0)
            }
        }
        knownSpeakerNames = Array(merged.prefix(60))
        userDefaults.set(knownSpeakerNames, forKey: Self.knownSpeakerNamesDefaultsKey)
    }

    public static func isGenericSpeakerLabel(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let genericPattern = #"^(?:Speaker|語者|說話者|發言人)\s*[A-Z0-9]+(?:\s*[（(]疑似.*[）)])?$"#
        return trimmed.range(of: genericPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public func fetchSpeakers(for item: RecordingItem) async -> RecordingSpeakersResponse? {
        if let localWorkflow = workflowResultsByFilePath[item.filePath] {
            let speakers = Self.extractSpeakersFromLocalTurns(localWorkflow.transcript.turns)
            return RecordingSpeakersResponse(
                status: "ready",
                fileName: item.fileName,
                relativePath: nil,
                sha256: nil,
                obsidianPath: nil,
                notionPageUrl: nil,
                awaitingSpeakers: false,
                speakers: speakers,
                knownSpeakers: knownSpeakerNames,
                unconfirmedCount: speakers.filter(\.needsLabel).count,
                message: nil
            )
        }
        return nil
    }

    public func applySpeakerLabels(
        for item: RecordingItem,
        speakerMap: [String: String],
        attendees: [String] = []
    ) async -> (ok: Bool, message: String) {
        let cleanedMap = speakerMap.reduce(into: [String: String]()) { acc, pair in
            let k = pair.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let v = pair.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty, !v.isEmpty {
                acc[k] = v
            }
        }
        rememberSpeakerNames(Array(cleanedMap.values) + attendees)

        isApplyingSpeakerLabels = true
        defer { isApplyingSpeakerLabels = false }

        // Local transcript speaker rename + re-summarization
        guard let existing = workflowResultsByFilePath[item.filePath] else {
            return (false, uiText("請先點擊「本機紀要」產生逐字稿後再標記發言人。"))
        }
        let renamedTurns = existing.transcript.turns.map { turn -> TranscriptTurn in
            guard let raw = turn.speaker?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let mapped = cleanedMap[raw] else {
                return turn
            }
            return TranscriptTurn(start: turn.start, end: turn.end, speaker: mapped, text: turn.text)
        }
        let updatedText = renamedTurns.map { turn in
            let ts = turn.start.isEmpty ? "" : "[\(turn.start)] "
            let spk = (turn.speaker?.isEmpty == false) ? "\(turn.speaker!): " : ""
            return "\(ts)\(spk)\(turn.text)"
        }.joined(separator: "\n")
        let updatedTranscript = TranscriptResult(
            providerUsed: existing.transcript.providerUsed,
            modelUsed: existing.transcript.modelUsed,
            language: existing.transcript.language,
            onDevice: existing.transcript.onDevice,
            durationSeconds: existing.transcript.durationSeconds,
            turns: renamedTurns,
            text: updatedText
        )
        let mergedAttendees = Array(Set(
            existing.minutes.metadata.attendees.map { cleanedMap[$0] ?? $0 }
                + cleanedMap.values
                + attendees
        )).sorted()

        do {
            let plan = try AIConfigurationStore.resolveExecutionPlan(config: aiConfig, keychain: keychain)
            let generator = CompositeMinutesGenerator()
            var updatedMeta = existing.minutes.metadata
            updatedMeta.attendees = mergedAttendees
            let updatedMinutes = try await generator.generateMinutes(
                transcript: updatedTranscript,
                metadata: updatedMeta,
                plan: plan
            )
            let updatedResult = MeetingWorkflowResult(
                transcript: updatedTranscript,
                minutes: updatedMinutes,
                englishMinutes: nil,
                deliveryReport: existing.deliveryReport,
                minutesMarkdownURL: existing.minutesMarkdownURL,
                minutesJSONURL: existing.minutesJSONURL,
                englishMinutesJSONURL: nil
            )
            workflowResultsByFilePath[item.filePath] = updatedResult
            unconfirmedSpeakerCountByFileName[item.fileName] = 0
            statusMessage = uiText("已依您標記的發言人姓名更新本機會議紀要。")
            return (true, uiText("已依您標記的發言人姓名更新本機會議紀要。"))
        } catch {
            let errMsg = redactError(error)
            return (false, uiText("更新本機紀要失敗：{0}", errMsg))
        }
    }

    private static func parseClockToSeconds(_ clock: String) -> Double? {
        let parts = clock.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":")
            .compactMap { Double($0) }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        if parts.count == 1 { return parts[0] }
        return nil
    }

    private static func extractSpeakersFromLocalTurns(_ turns: [TranscriptTurn]) -> [SpeakerProfileItem] {
        var order: [String] = []
        var grouped: [String: [(startSec: Double, endSec: Double, startText: String, text: String)]] = [:]
        for (idx, turn) in turns.enumerated() {
            let spk = (turn.speaker ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spk.isEmpty else { continue }
            let st = parseClockToSeconds(turn.start) ?? 0
            let nextSt = (idx + 1 < turns.count) ? parseClockToSeconds(turns[idx + 1].start) : nil
            let en = turn.end.flatMap(parseClockToSeconds)
                ?? (nextSt.map { $0 > st ? min(st + 12, $0) : st + 6 } ?? (st + 6))
            if grouped[spk] == nil {
                order.append(spk)
                grouped[spk] = []
            }
            grouped[spk]?.append((st, en, turn.start, turn.text))
        }
        return order.compactMap { spk in
            guard let list = grouped[spk], !list.isEmpty else { return nil }
            let totalDur = list.reduce(0.0) { $0 + max(0.5, $1.endSec - $1.startSec) }
            let best = list
                .sorted { $0.text.count > $1.text.count }
                .prefix(3)
                .sorted { $0.startSec < $1.startSec }
                .map { entry in
                    SpeakerClipSample(
                        startSec: entry.startSec,
                        endSec: max(entry.startSec + 2.5, min(entry.endSec, entry.startSec + 10)),
                        startTimestamp: entry.startText.isEmpty ? "00:00:00" : entry.startText,
                        sampleText: String(entry.text.prefix(120))
                    )
                }
            let needs = isGenericSpeakerLabel(spk)
            return SpeakerProfileItem(
                speakerId: spk,
                displayLabel: spk,
                currentName: needs ? "" : spk,
                suggestedName: needs ? "" : spk,
                needsLabel: needs,
                status: needs ? "unlabeled" : "confirmed",
                turnCount: list.count,
                totalDurationSeconds: totalDur,
                sampleClips: best
            )
        }
    }

    private func syncPendingMetadataToAppGroup() {
        appGroupStorage.writePendingMetadata(
            PendingRecordingMetadata(
                title: meetingTitle,
                meetingApp: selectedMeetingApp,
                updatedAt: Date()
            )
        )
    }

    // MARK: - Keychain Credentials

    public func refreshStoredCredentialAccounts() {
        storedCredentialAccounts = Set((try? keychain.allStoredAccounts()) ?? [])
    }

    public func hasSecret(for account: CredentialAccount) -> Bool {
        storedCredentialAccounts.contains(account)
    }

    public func maskedSecretPreview(for account: CredentialAccount) -> String? {
        guard let value = try? keychain.loadSecret(for: account), !value.isEmpty else {
            return nil
        }
        return SecretRedactor.mask(value)
    }

    public func saveSecret(_ rawValue: String, for account: CredentialAccount) -> Bool {
        do {
            try keychain.saveSecret(rawValue, for: account)
            refreshStoredCredentialAccounts()
            errorMessage = nil
            return true
        } catch {
            errorMessage = redactError(error)
            return false
        }
    }

    public func deleteSecret(for account: CredentialAccount) {
        do {
            try keychain.deleteSecret(for: account)
            refreshStoredCredentialAccounts()
            errorMessage = nil
        } catch {
            errorMessage = redactError(error)
        }
    }

    // MARK: - AI Configuration

    public func saveAIConfiguration() {
        do {
            try aiConfigStore.save(aiConfig)
            errorMessage = nil
            statusMessage = uiText("已儲存 AI 模型與金鑰模式設定。")
        } catch {
            errorMessage = redactError(error)
        }
    }

    public func applyAIProviderPreset(_ provider: AIProviderKind, openAIPreset: OpenAICompatiblePreset = .openAI) {
        let preservedMode = aiConfig.mode
        let updated = AIConfiguration.defaultFor(provider: provider, openAIPreset: openAIPreset)
        if preservedMode == .appleSpeechPlusKey || preservedMode == .separateKeys {
            aiConfig.mode = preservedMode
        } else {
            aiConfig.mode = updated.mode
        }
        aiConfig.primaryProvider = updated.primaryProvider
        aiConfig.primaryBaseURL = updated.primaryBaseURL
        aiConfig.primaryTranscriptionModel = updated.primaryTranscriptionModel
        aiConfig.primarySummarizationModel = updated.primarySummarizationModel
        if preservedMode != .separateKeys {
            aiConfig.transcriptionProvider = updated.transcriptionProvider
            aiConfig.transcriptionBaseURL = updated.transcriptionBaseURL
            aiConfig.transcriptionModel = updated.transcriptionModel
            aiConfig.summarizationProvider = updated.summarizationProvider
            aiConfig.summarizationBaseURL = updated.summarizationBaseURL
            aiConfig.summarizationModel = updated.summarizationModel
        }
        saveAIConfiguration()
    }

    public func syncDefaultsForPrimaryProviderChange(_ newProvider: AIProviderKind) {
        switch newProvider {
        case .gemini:
            if aiConfig.primaryBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || aiConfig.primaryBaseURL.contains("openai.com")
                || aiConfig.primaryBaseURL.contains("groq.com") {
                aiConfig.primaryBaseURL = AIConfiguration.defaultGeminiBaseURL
                aiConfig.primaryTranscriptionModel = AIConfiguration.defaultGeminiModel
                aiConfig.primarySummarizationModel = AIConfiguration.defaultGeminiModel
            }
        case .openAICompatible:
            let trimmed = aiConfig.primaryBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == AIConfiguration.defaultGeminiBaseURL {
                aiConfig.primaryBaseURL = OpenAICompatiblePreset.openAI.rawValue
                aiConfig.primaryTranscriptionModel = OpenAICompatiblePreset.openAI.defaultTranscriptionModel
                aiConfig.primarySummarizationModel = OpenAICompatiblePreset.openAI.defaultSummarizationModel
            }
        case .appleSpeech:
            aiConfig.primaryTranscriptionModel = "apple-speech"
        }
    }

    public func syncDefaultsForTranscriptionProviderChange(_ newProvider: AIProviderKind) {
        switch newProvider {
        case .gemini:
            aiConfig.transcriptionBaseURL = AIConfiguration.defaultGeminiBaseURL
            aiConfig.transcriptionModel = AIConfiguration.defaultGeminiModel
        case .openAICompatible:
            let trimmed = aiConfig.transcriptionBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == AIConfiguration.defaultGeminiBaseURL {
                aiConfig.transcriptionBaseURL = OpenAICompatiblePreset.openAI.rawValue
            }
            if aiConfig.transcriptionModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || aiConfig.transcriptionModel == AIConfiguration.defaultGeminiModel
                || aiConfig.transcriptionModel == "apple-speech" {
                aiConfig.transcriptionModel = OpenAICompatiblePreset.openAI.defaultTranscriptionModel
            }
        case .appleSpeech:
            aiConfig.transcriptionBaseURL = ""
            aiConfig.transcriptionModel = "apple-speech"
        }
    }

    public func syncDefaultsForSummarizationProviderChange(_ newProvider: AIProviderKind) {
        switch newProvider {
        case .gemini:
            aiConfig.summarizationBaseURL = AIConfiguration.defaultGeminiBaseURL
            aiConfig.summarizationModel = AIConfiguration.defaultGeminiModel
        case .openAICompatible:
            let trimmed = aiConfig.summarizationBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == AIConfiguration.defaultGeminiBaseURL {
                aiConfig.summarizationBaseURL = OpenAICompatiblePreset.openAI.rawValue
            }
            if aiConfig.summarizationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || aiConfig.summarizationModel == AIConfiguration.defaultGeminiModel {
                aiConfig.summarizationModel = OpenAICompatiblePreset.openAI.defaultSummarizationModel
            }
        case .appleSpeech:
            break
        }
    }

    public func testAIConnection() async {
        isTestingConnection = true
        connectionTestMessage = nil
        defer { isTestingConnection = false }

        do {
            let plan = try AIConfigurationStore.resolveExecutionPlan(config: aiConfig, keychain: keychain)
            let generator = CompositeMinutesGenerator()
            let message = try await generator.testConnection(endpoint: plan.summarization)
            connectionTestMessage = message
            errorMessage = nil
        } catch {
            let redacted = redactError(error)
            connectionTestMessage = uiText("測試失敗：{0}", redacted)
            errorMessage = redacted
        }
    }

    // MARK: - Audio Storage Location Selection

    public func selectAppDocumentsStorage() {
        do {
            let updated = try audioStorageManager.switchDestination(preset: .appDocuments)
            storageConfig = updated
            errorMessage = nil
            statusMessage = uiText("錄音儲存位置已切換為：{0}", updated.displayName)
            refreshRecordings()
        } catch {
            errorMessage = redactError(error)
        }
    }

    public func handlePickedStorageFolder(_ result: Result<URL, Error>, preset: AudioStoragePreset) {
        switch result {
        case .success(let url):
            do {
                let effectivePreset: AudioStoragePreset = preset == .appDocuments ? .customFolder : preset
                let updated = try audioStorageManager.switchDestination(
                    preset: effectivePreset,
                    folderURL: url
                )
                storageConfig = updated
                errorMessage = nil
                statusMessage = uiText("錄音儲存位置已切換為：{0}", updated.displayName)
                refreshRecordings()
            } catch {
                errorMessage = redactError(error)
            }
        case .failure(let error):
            errorMessage = uiText("選擇儲存資料夾失敗：{0}", redactError(error))
        }
    }

    public func setArchiveByDateSubfolders(_ enabled: Bool) {
        var updated = audioStorageManager.loadConfig()
        updated.archiveByDateSubfolders = enabled
        do {
            try audioStorageManager.saveConfig(updated)
            storageConfig = updated
            errorMessage = nil
        } catch {
            errorMessage = redactError(error)
        }
    }

    // MARK: - Delivery Settings (Email & Multi-App)

    public func saveDeliverySettings() {
        do {
            try deliverySettingsStore.save(deliverySettings)
            errorMessage = nil
            statusMessage = uiText("已儲存傳送與多平台同步設定。")
        } catch {
            errorMessage = redactError(error)
        }
    }

    public func updateEmailRecipients(toText: String, ccText: String) -> Bool {
        do {
            let parsedTo = try EmailAddressValidator.parseAddressList(toText)
            let parsedCC = try EmailAddressValidator.parseAddressList(ccText)
            if !deliverySettings.email.senderEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                deliverySettings.email.senderEmail = try EmailAddressValidator.validate(deliverySettings.email.senderEmail)
            }
            deliverySettings.email.recipientEmails = parsedTo
            deliverySettings.email.ccEmails = parsedCC
            try deliverySettingsStore.save(deliverySettings)
            errorMessage = nil
            return true
        } catch {
            errorMessage = redactError(error)
            return false
        }
    }

    public func applySMTPPreset(_ preset: SMTPProviderPreset) {
        deliverySettings.email.smtpPreset = preset
        if preset != .custom {
            deliverySettings.email.smtpHost = preset.defaultHost
            deliverySettings.email.smtpPort = preset.defaultPort
            deliverySettings.email.smtpUseTLS = preset.defaultUseTLS
        }
        saveDeliverySettings()
    }

    public func applyEmailAPIProvider(_ provider: EmailAPIProvider) {
        deliverySettings.email.transactionalProvider = provider
        deliverySettings.email.transactionalBaseURL = provider.defaultBaseURL
        saveDeliverySettings()
    }

    public func handlePickedGoogleDriveSyncFolder(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            do {
                let bookmark = try createSecurityScopedBookmark(for: url)
                deliverySettings.googleDrive.enabled = true
                deliverySettings.googleDrive.mode = .localSyncedFolder
                deliverySettings.googleDrive.bookmarkData = bookmark
                deliverySettings.googleDrive.folderDisplayName = url.lastPathComponent.isEmpty ? "Google Drive" : url.lastPathComponent
                try deliverySettingsStore.save(deliverySettings)
                errorMessage = nil
                statusMessage = uiText("已設定 Google Drive 同步資料夾：{0}", deliverySettings.googleDrive.folderDisplayName)
            } catch {
                errorMessage = uiText("授權 Google Drive 資料夾失敗：{0}", redactError(error))
            }
        case .failure(let error):
            errorMessage = uiText("選擇 Google Drive 資料夾失敗：{0}", redactError(error))
        }
    }

    public func handlePickedObsidianVaultFolder(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            do {
                let bookmark = try createSecurityScopedBookmark(for: url)
                deliverySettings.obsidian.enabled = true
                deliverySettings.obsidian.vaultBookmarkData = bookmark
                deliverySettings.obsidian.vaultDisplayName = url.lastPathComponent.isEmpty ? "Obsidian 筆記庫" : url.lastPathComponent
                try deliverySettingsStore.save(deliverySettings)
                errorMessage = nil
                statusMessage = uiText("已設定 Obsidian 筆記庫：{0}", deliverySettings.obsidian.vaultDisplayName)
            } catch {
                errorMessage = uiText("授權 Obsidian 筆記庫失敗：{0}", redactError(error))
            }
        case .failure(let error):
            errorMessage = uiText("選擇 Obsidian 筆記庫失敗：{0}", redactError(error))
        }
    }

    private func createSecurityScopedBookmark(for url: URL) throws -> Data {
        let accessed = bookmarkResolver.startAccessing(url)
        defer {
            if accessed {
                bookmarkResolver.stopAccessing(url)
            }
        }
        return try bookmarkResolver.createBookmark(for: url)
    }

    // MARK: - Recording Source & Capture

    public func selectSourceMode(_ mode: AudioSourceMode) {
        guard !isRecordingExternal else {
            errorMessage = uiText("請先停止目前的麥克風錄音，再切換音源。")
            return
        }
        activeSourceMode = mode
        errorMessage = nil
        statusMessage = uiText("已切換目前音源為：{0}", mode.displayName)
    }

    public func toggleSourceMode() {
        let next: AudioSourceMode = activeSourceMode == .externalMic ? .internalReplayKit : .externalMic
        selectSourceMode(next)
    }

    /// Called whenever `scenePhase == .active` to discover ReplayKit `.m4a` files
    /// finalized in the App Group container while the user was in another meeting app.
    public func handleSceneBecameActive() {
        if let micRecorder = externalRecorder as? ExternalMicRecorder, isRecordingExternal {
            micRecorder.resumeIfInterrupted()
        }

        if let broadcastStatus = appGroupStorage.readBroadcastStatus() {
            isBroadcastingInternal = broadcastStatus.isBroadcasting
            if let err = broadcastStatus.lastErrorMessage, !err.isEmpty {
                errorMessage = redactErrorMessage(err)
            } else if let finalized = broadcastStatus.lastFinalizedFileName, !broadcastStatus.isBroadcasting {
                statusMessage = uiText("已偵測到 ReplayKit 內部音訊錄音完成：{0}", finalized)
            }
        }

        refreshRecordings()
        if autoExportEnabled && driveExporter.hasLinkedFolder {
            autoExportPendingAppGroupRecordings()
        }

        Task { [weak self] in
            guard let self else { return }
            await self.recoverUnfinalizedRecordingsAndInboxes()
            if self.autoExportEnabled && self.driveExporter.hasLinkedFolder {
                self.autoExportPendingAppGroupRecordings()
            }
        }
    }

    public func refreshRecordings() {
        let exportedMap = appGroupStorage.loadExportedMap()
        let appGroupItems = appGroupStorage.scanFinalizedRecordings(in: nil, isAppGroupSource: true)
        let localItems = appGroupStorage.scanFinalizedRecordings(in: localRecordingsDirectory, isAppGroupSource: false)
        let managedItems = ((try? audioStorageManager.scanRecordings()) ?? []).map { stored -> RecordingItem in
            RecordingItem(
                id: stored.id,
                fileName: stored.fileName,
                filePath: stored.fileURL.path,
                sourceMode: RecordingItem.inferSourceMode(from: stored.fileName),
                createdAt: stored.createdAt,
                fileSizeBytes: stored.fileSizeBytes,
                durationSeconds: 0,
                exportStatus: .pending,
                isFromAppGroup: false
            )
        }

        var seenPaths = Set<String>()
        var combined: [RecordingItem] = []

        for item in appGroupItems + managedItems + localItems {
            let key = item.fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard seenPaths.insert(key).inserted else { continue }
            var copy = item
            if let dest = exportedMap[item.fileName] {
                copy.exportStatus = .exported(destinationName: dest, exportedAt: item.createdAt)
            }
            if copy.durationSeconds <= 0 && FileManager.default.isReadableFile(atPath: item.filePath) {
                copy.durationSeconds = Self.probeAudioDuration(url: item.fileURL)
            }
            combined.append(copy)
        }

        if combined.contains(where: { $0.durationSeconds <= 0 && !FileManager.default.isReadableFile(atPath: $0.filePath) }),
           storageConfig.activePreset != .appDocuments,
           storageConfig.bookmarkData != nil {
            try? audioStorageManager.withScopedDirectoryAccess { _ in
                for index in combined.indices where combined[index].durationSeconds <= 0 {
                    combined[index].durationSeconds = Self.probeAudioDuration(url: combined[index].fileURL)
                }
            }
        }

        combined.sort { $0.createdAt > $1.createdAt }
        self.recordings = combined
    }

    private static func persistentStagingDirectoryURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("MeetingRecorderStaging", isDirectory: true)
    }

    private static func watchSessionAssemblyRootURL() -> URL {
        persistentStagingDirectoryURL().appendingPathComponent("WatchSessionAssembly", isDirectory: true)
    }

    /// Recovers any long-duration iPhone segmented sessions, ReplayKit multi-segment broadcasts,
    /// legacy staging `.m4a` files, or pending Watch inbox files after an unexpected crash or kill.
    public func recoverUnfinalizedRecordingsAndInboxes() async {
        guard !isRecoveringSessions, !isFinalizingExternal else { return }
        isRecoveringSessions = true
        defer { isRecoveringSessions = false }

        let stagingDir = Self.persistentStagingDirectoryURL()
        let activeSessionDir = (externalRecorder as? ExternalMicRecorder)?.activeSessionDirectoryURL
        let stagingStore = SegmentedAudioSessionStore(rootDirectoryURL: stagingDir)
        let fm = FileManager.default
        var recoveredItems: [RecordingItem] = []

        // 1. Recover unfinished segmented iPhone recording sessions (session_*)
        let crashedSessions = stagingStore.discoverRecoverableSessions(
            excludingDirectory: activeSessionDir,
            prefixes: [SegmentedAudioSessionStore.sessionPrefix]
        ).filter { session in
            let stdPath = session.directoryURL.resolvingSymlinksInPath().standardizedFileURL.path
            return !finalizingSessionDirectoryPaths.contains(stdPath)
        }
        for session in crashedSessions {
            let startedAt = session.manifest?.startedAt ?? Date()
            let rawTitle = (session.manifest?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawApp = (session.manifest?.meetingApp ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let baseTitle = rawTitle.isEmpty
                ? (rawApp.isEmpty ? "中斷錄音" : rawApp)
                : (rawApp.isEmpty || rawTitle.contains(rawApp) ? rawTitle : "\(rawTitle)_\(rawApp)")
            let mergedTmp = stagingDir.appendingPathComponent("recover_\(UUID().uuidString).m4a", isDirectory: false)
            finalizingTempFilePaths.insert(mergedTmp.resolvingSymlinksInPath().standardizedFileURL.path)
            defer {
                finalizingTempFilePaths.remove(mergedTmp.resolvingSymlinksInPath().standardizedFileURL.path)
                try? fm.removeItem(at: mergedTmp)
            }
            if let stitched = try? await CoreAudioSegmentStitcher.stitchSegments(session.segmentURLs, outputURL: mergedTmp) {
                if let archived = try? audioStorageManager.saveAudioFile(
                    from: stitched.outputURL,
                    title: "（自動救回）\(baseTitle)",
                    sourceTag: session.manifest?.sourceTag ?? AudioSourceMode.externalMic.sourceTag,
                    date: startedAt
                ) {
                    stagingStore.removeSessionDirectory(session.directoryURL)
                    recoveredItems.append(RecordingItem(
                        fileName: archived.fileName,
                        filePath: archived.finalURL.path,
                        sourceMode: .externalMic,
                        createdAt: startedAt,
                        fileSizeBytes: archived.byteSize,
                        durationSeconds: stitched.durationSeconds,
                        exportStatus: .pending,
                        isFromAppGroup: false
                    ))
                } else {
                    try? fm.removeItem(at: mergedTmp)
                }
            } else {
                // Zero-loss fallback: archive individual playable segments directly
                var rescuedAny = false
                for (idx, segURL) in session.segmentURLs.enumerated() where CoreAudioSegmentStitcher.probePlayableDuration(at: segURL) > 0.1 {
                    if let archived = try? audioStorageManager.saveAudioFile(
                        from: segURL,
                        title: "（自動救回分段\(idx + 1)）\(baseTitle)",
                        sourceTag: session.manifest?.sourceTag ?? AudioSourceMode.externalMic.sourceTag,
                        date: startedAt
                    ) {
                        rescuedAny = true
                        recoveredItems.append(RecordingItem(
                            fileName: archived.fileName,
                            filePath: archived.finalURL.path,
                            sourceMode: .externalMic,
                            createdAt: startedAt,
                            fileSizeBytes: archived.byteSize,
                            durationSeconds: Self.probeAudioDuration(url: archived.finalURL),
                            exportStatus: .pending,
                            isFromAppGroup: false
                        ))
                    }
                }
                if rescuedAny {
                    stagingStore.removeSessionDirectory(session.directoryURL)
                }
            }
        }

        // 2. Recover legacy standalone staging `.m4a` files (STRICTLY skipping transient stitch temp files!)
        let transientStitchPrefixes = ["stitched_", "recover_", "broadcast_merge_", "watch_merged_"]
        if let entries = try? fm.contentsOfDirectory(
            at: stagingDir,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for fileURL in entries where fileURL.pathExtension.lowercased() == "m4a" {
                let stdPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                if let active = activeStagingRecordingURL, fileURL.standardizedFileURL == active.standardizedFileURL {
                    continue
                }
                if finalizingTempFilePaths.contains(stdPath) {
                    continue
                }
                let lowerName = fileURL.lastPathComponent.lowercased()
                if transientStitchPrefixes.contains(where: { lowerName.hasPrefix($0) }) {
                    // Transient stitch temp files are NEVER independent recordings; remove if stale (>10m)
                    let mtime = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                    if Date().timeIntervalSince(mtime) > 600 {
                        try? fm.removeItem(at: fileURL)
                    }
                    continue
                }
                let dur = CoreAudioSegmentStitcher.probePlayableDuration(at: fileURL)
                guard dur > 0.1 else {
                    let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if size == 0 { try? fm.removeItem(at: fileURL) }
                    continue
                }
                let createdAt = (try? fileURL.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                let baseTitle = "（自動救回）" + fileURL.deletingPathExtension().lastPathComponent
                if let archived = try? audioStorageManager.saveAudioFile(
                    from: fileURL,
                    title: baseTitle,
                    sourceTag: AudioSourceMode.externalMic.sourceTag,
                    date: createdAt
                ) {
                    recoveredItems.append(RecordingItem(
                        fileName: archived.fileName,
                        filePath: archived.finalURL.path,
                        sourceMode: .externalMic,
                        createdAt: createdAt,
                        fileSizeBytes: archived.byteSize,
                        durationSeconds: dur,
                        exportStatus: .pending,
                        isFromAppGroup: false
                    ))
                }
            }
        }

        // 3. Recover finalized or Jetsam-interrupted ReplayKit multi-segment broadcasts in App Group
        if !isBroadcastingInternal,
           let groupStorage = appGroupStorage as? AppGroupStorage,
           let groupDir = groupStorage.recordingsDirectoryURL {
            let groupStore = SegmentedAudioSessionStore(rootDirectoryURL: groupDir)
            let broadcasts = groupStore.discoverRecoverableSessions(
                excludingDirectory: nil,
                prefixes: [SegmentedAudioSessionStore.broadcastPrefix]
            )
            for broadcast in broadcasts {
                // Skip if a broadcast is still actively writing within the last 30s
                if broadcast.manifest?.isActive == true,
                   Date().timeIntervalSince1970 - (broadcast.manifest?.updatedAtEpoch ?? 0) < 30 {
                    continue
                }
                let startedAt = broadcast.manifest?.startedAt ?? Date()
                let title = broadcast.manifest?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? "iPhone_ReplayKit"
                let stitchedTmp = stagingDir.appendingPathComponent("broadcast_merge_\(UUID().uuidString).m4a", isDirectory: false)
                if let stitched = try? await CoreAudioSegmentStitcher.stitchSegments(broadcast.segmentURLs, outputURL: stitchedTmp) {
                    if let archived = try? audioStorageManager.saveAudioFile(
                        from: stitched.outputURL,
                        title: title,
                        sourceTag: AudioSourceMode.internalReplayKit.sourceTag,
                        date: startedAt
                    ) {
                        groupStore.removeSessionDirectory(broadcast.directoryURL)
                        recoveredItems.append(RecordingItem(
                            fileName: archived.fileName,
                            filePath: archived.finalURL.path,
                            sourceMode: .internalReplayKit,
                            createdAt: startedAt,
                            fileSizeBytes: archived.byteSize,
                            durationSeconds: stitched.durationSeconds,
                            exportStatus: .pending,
                            isFromAppGroup: false
                        ))
                    } else {
                        try? fm.removeItem(at: stitchedTmp)
                    }
                }
            }
        }

        // 4. Process any Watch files sitting in WatchInbox/ (e.g., delivered while iPhone app was terminated)
        let pendingWatchFiles = watchConnectivity.scanPendingInboxItems()
        for entry in pendingWatchFiles {
            await importWatchRecordingAsync(fileURL: entry.fileURL, metadata: entry.metadata)
        }

        if !recoveredItems.isEmpty {
            refreshRecordings()
            statusMessage = uiText("已自動合併／救回 {0} 筆長錄音。", recoveredItems.count)
        }
    }

    public func startExternalRecording() async {
        guard activeSourceMode == .externalMic else {
            errorMessage = uiText("目前音源為「手機內部的聲音」，請點擊系統廣播按鈕或切換回「外面的聲音」。")
            return
        }
        guard !isRecordingExternal, !isFinalizingExternal else { return }

        let granted = await externalRecorder.requestPermission()
        guard granted else {
            errorMessage = uiText("未取得麥克風權限，請至「設定 → 隱私權與安全性 → 麥克風」開啟。")
            return
        }

        do {
            let stagingDir = Self.persistentStagingDirectoryURL()
            try AudioFileProtectionHelper.createProtectedDirectory(at: stagingDir)
            let startDate = Date()
            activeRecordingStartDate = startDate

            if let micRecorder = externalRecorder as? ExternalMicRecorder {
                _ = try micRecorder.startSegmentedSession(
                    stagingRootURL: stagingDir,
                    title: meetingTitle,
                    meetingApp: selectedMeetingApp.rawValue,
                    startedAt: startDate,
                    config: .standard48kbpsAAC
                )
                activeStagingRecordingURL = nil
            } else {
                let fileName = RecordingNaming.makeRecordingFileName(
                    title: meetingTitle,
                    meetingApp: selectedMeetingApp,
                    sourceMode: .externalMic,
                    date: startDate
                )
                let stagingURL = stagingDir.appendingPathComponent(fileName, isDirectory: false)
                try externalRecorder.startRecording(to: stagingURL, config: .standard48kbpsAAC)
                activeStagingRecordingURL = stagingURL
            }

            isRecordingExternal = true
            isPausedByInterruption = false
            sealedSegmentCount = 0
            elapsedSeconds = 0
            audioLevel = 0
            errorMessage = nil
            statusMessage = uiText("正在錄製（每 10 秒落盤＋每 3 分鐘分段保護 · 支援鎖屏與長會議不斷錄）…")
            startMeteringTimer()
            pushWatchStatus(force: true)
        } catch {
            activeRecordingStartDate = nil
            errorMessage = uiText("無法啟動錄音：{0}", redactError(error))
        }
    }

    public func stopExternalRecording() {
        guard isRecordingExternal, !isFinalizingExternal else { return }

        let capturedTitle = meetingTitle
        let capturedApp = selectedMeetingApp
        let capturedStartDate = activeRecordingStartDate ?? Date()
        let capturedElapsed = elapsedSeconds

        isRecordingExternal = false
        isPausedByInterruption = false
        stopMeteringTimer()
        audioLevel = 0

        if let micRecorder = externalRecorder as? ExternalMicRecorder {
            isFinalizingExternal = true
            statusMessage = uiText("正在無損合併錄音分段並安全儲存…")
            pushWatchStatus(force: true)

            Task { @MainActor [weak self] in
                guard let self else { return }
                let stagingDir = Self.persistentStagingDirectoryURL()
                let sessionDir = micRecorder.activeSessionDirectoryURL
                let sessionStdPath = sessionDir?.resolvingSymlinksInPath().standardizedFileURL.path
                let stitchedTempURL = stagingDir.appendingPathComponent("stitched_\(UUID().uuidString).m4a", isDirectory: false)
                let stitchedStdPath = stitchedTempURL.resolvingSymlinksInPath().standardizedFileURL.path

                if let sessionStdPath {
                    self.finalizingSessionDirectoryPaths.insert(sessionStdPath)
                }
                self.finalizingTempFilePaths.insert(stitchedStdPath)

                defer {
                    try? FileManager.default.removeItem(at: stitchedTempURL)
                    self.finalizingTempFilePaths.remove(stitchedStdPath)
                    if let sessionStdPath {
                        self.finalizingSessionDirectoryPaths.remove(sessionStdPath)
                    }
                    self.isFinalizingExternal = false
                    self.activeRecordingStartDate = nil
                    self.sealedSegmentCount = 0
                    self.pushWatchStatus(force: true)
                }

                do {
                    let stitched = try await micRecorder.stopSegmentedSession(outputURL: stitchedTempURL)
                    self.elapsedSeconds = stitched.durationSeconds > 0 ? stitched.durationSeconds : capturedElapsed

                    let titleForArchive = capturedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? capturedApp.rawValue
                        : "\(capturedTitle)_\(capturedApp.rawValue)"

                    let archived = try self.audioStorageManager.saveAudioFile(
                        from: stitched.outputURL,
                        title: titleForArchive,
                        sourceTag: AudioSourceMode.externalMic.sourceTag,
                        date: capturedStartDate
                    )

                    if let sessionDir {
                        try? FileManager.default.removeItem(at: sessionDir)
                    }

                    let savedItem = RecordingItem(
                        fileName: archived.fileName,
                        filePath: archived.finalURL.path,
                        sourceMode: .externalMic,
                        createdAt: capturedStartDate,
                        fileSizeBytes: archived.byteSize,
                        durationSeconds: self.elapsedSeconds,
                        exportStatus: .pending,
                        isFromAppGroup: false
                    )

                    if archived.usedFallbackToAppDocuments, let warning = archived.warningMessage {
                        self.statusMessage = warning
                    } else if stitched.mergedSegmentCount > 1 {
                        self.statusMessage = uiText("已無損合併 {0} 段長錄音並儲存：{1}", stitched.mergedSegmentCount, archived.fileName)
                    } else {
                        self.statusMessage = uiText("錄音已安全儲存至「{0}」：{1}", self.storageConfig.interfaceName, archived.fileName)
                    }

                    self.recentRecordingForSpeakerLabeling = savedItem
                    self.refreshRecordings()
                    await self.dispatchPostStopActions(
                        savedItem: savedItem,
                        capturedTitle: capturedTitle,
                        meetingAppLabel: capturedApp.localizedLabel
                    )
                } catch {
                    try? FileManager.default.removeItem(at: stitchedTempURL)
                    // Zero-loss fallback: if stitching failed, preserve every playable segment in sessionDir
                    var rescuedItems: [RecordingItem] = []
                    if let sessionDir {
                        let store = SegmentedAudioSessionStore(rootDirectoryURL: stagingDir)
                        let segments = store.listSegmentURLs(in: sessionDir)
                        let titleForArchive = capturedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? capturedApp.rawValue
                            : "\(capturedTitle)_\(capturedApp.rawValue)"
                        for (idx, segURL) in segments.enumerated() where CoreAudioSegmentStitcher.probePlayableDuration(at: segURL) > 0.1 {
                            if let archived = try? self.audioStorageManager.saveAudioFile(
                                from: segURL,
                                title: "\(titleForArchive)_part\(idx + 1)",
                                sourceTag: AudioSourceMode.externalMic.sourceTag,
                                date: capturedStartDate
                            ) {
                                rescuedItems.append(RecordingItem(
                                    fileName: archived.fileName,
                                    filePath: archived.finalURL.path,
                                    sourceMode: .externalMic,
                                    createdAt: capturedStartDate,
                                    fileSizeBytes: archived.byteSize,
                                    durationSeconds: Self.probeAudioDuration(url: archived.finalURL),
                                    exportStatus: .pending,
                                    isFromAppGroup: false
                                ))
                            }
                        }
                        if !rescuedItems.isEmpty {
                            store.removeSessionDirectory(sessionDir)
                        }
                    }

                    self.refreshRecordings()
                    if !rescuedItems.isEmpty {
                        self.statusMessage = uiText("合併時遇到異常，但已安全保存全部分段（共 {0} 段，零遺失）。", rescuedItems.count)
                        for item in rescuedItems {
                            await self.dispatchPostStopActions(
                                savedItem: item,
                                capturedTitle: capturedTitle,
                                meetingAppLabel: capturedApp.localizedLabel
                            )
                        }
                    } else {
                        self.errorMessage = uiText("封存錄音失敗（暫存分段已保留於手機）：{0}", self.redactError(error))
                    }
                }
            }
            return
        }

        // Legacy / MockExternalRecorder synchronous path (used by unit tests)
        let duration = externalRecorder.stopRecording()
        elapsedSeconds = duration
        let savedItem = finalizeStagingExternalRecordingIfNeeded(startDate: capturedStartDate)
        activeRecordingStartDate = nil
        refreshRecordings()
        pushWatchStatus(force: true)

        if autoExportEnabled && driveExporter.hasLinkedFolder,
           let newest = recordings.first(where: { !$0.isFromAppGroup && !$0.exportStatus.isExported }) {
            exportRecording(newest)
        }

        if autoProcessMinutesOnStop,
           let targetItem = savedItem ?? recordings.first(where: { !$0.isFromAppGroup }),
           isAIConfigured {
            Task { [weak self] in
                await self?.processRecording(targetItem)
            }
        }
    }

    private func dispatchPostStopActions(
        savedItem: RecordingItem,
        capturedTitle: String,
        meetingAppLabel: String
    ) async {
        if autoExportEnabled && driveExporter.hasLinkedFolder {
            exportRecording(savedItem)
        }
        if autoProcessMinutesOnStop && isAIConfigured {
            await processRecording(savedItem)
        }
    }

    @discardableResult
    private func finalizeStagingExternalRecordingIfNeeded(startDate: Date = Date()) -> RecordingItem? {
        guard let stagingURL = activeStagingRecordingURL else { return nil }
        activeStagingRecordingURL = nil
        guard FileManager.default.fileExists(atPath: stagingURL.path) else { return nil }

        do {
            let titleForArchive = meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? selectedMeetingApp.rawValue
                : "\(meetingTitle)_\(selectedMeetingApp.rawValue)"
            let archived = try audioStorageManager.saveAudioFile(
                from: stagingURL,
                title: titleForArchive,
                sourceTag: AudioSourceMode.externalMic.sourceTag,
                date: startDate
            )
            if archived.usedFallbackToAppDocuments, let warning = archived.warningMessage {
                statusMessage = warning
            } else {
                statusMessage = uiText("錄音已安全儲存至「{0}」：{1}", storageConfig.interfaceName, archived.fileName)
            }
            return RecordingItem(
                fileName: archived.fileName,
                filePath: archived.finalURL.path,
                sourceMode: .externalMic,
                createdAt: startDate,
                fileSizeBytes: archived.byteSize,
                durationSeconds: elapsedSeconds,
                exportStatus: .pending,
                isFromAppGroup: false
            )
        } catch {
            errorMessage = uiText("封存錄音失敗（暫存檔案已保留）：{0}", redactError(error))
            return nil
        }
    }

    // MARK: - Standalone AI Minutes & Multi-Destination Delivery

    public func processRecording(_ item: RecordingItem) async {
        guard !isProcessingWorkflow else { return }
        isProcessingWorkflow = true
        processingRecordingID = item.id
        errorMessage = nil
        statusMessage = uiText("正在進行語音轉錄與會議紀要生成：{0}…", item.fileName)

        defer {
            isProcessingWorkflow = false
            processingRecordingID = nil
        }

        do {
            try aiConfigStore.save(aiConfig)
            try deliverySettingsStore.save(deliverySettings)

            let effectiveTitle = meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? inferMeetingTitle(from: item.fileName)
                : meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let coordinator = self.workflowCoordinator
            let activeAIConfig = self.aiConfig
            let activeDeliverySettings = self.deliverySettings
            let activeKeychain = self.keychain
            let activeAppLabel = self.selectedMeetingApp.localizedLabel
            let inferredDate = Self.inferISODate(from: item.fileName) ?? RecordingNaming.hktIsoDate(for: item.createdAt)
            let inferredTime = Self.inferTimeHHMM(from: item.fileName) ?? RecordingNaming.hktColonTime(for: item.createdAt)

            let result: MeetingWorkflowResult = try await runWithAccessibleAudio(item.fileURL) {
                try await coordinator.processRecording(
                    audioFileURL: item.fileURL,
                    title: effectiveTitle,
                    date: inferredDate,
                    time: inferredTime,
                    meetingApp: activeAppLabel,
                    sourceTag: item.sourceMode.sourceTag,
                    attendees: [],
                    aiConfig: activeAIConfig,
                    deliverySettings: activeDeliverySettings,
                    keychain: activeKeychain
                )
            }

            workflowResultsByFilePath[item.filePath] = result
            deliveryReportsByFileName[item.fileName] = result.deliveryReport

            if let emailResult = result.deliveryReport.result(for: .email),
               emailResult.status == .composePrepared,
               let payload = emailResult.composePayload {
                activeMailComposePayload = payload
            }

            if result.deliveryReport.allEnabledSucceeded {
                statusMessage = uiText("已完成「{0}」逐字稿與會議紀要，並同步傳送至已啟用的目的地。", effectiveTitle)
            } else {
                let failedNames = result.deliveryReport.results
                    .filter { $0.status == .failed }
                    .map { $0.destination.displayName }
                    .joined(separator: "、")
                statusMessage = uiText("會議紀要已生成，但部分目的地傳送失敗：{0}（可一鍵重試）。", failedNames)
            }
        } catch {
            errorMessage = redactError(error)
        }
    }

    public func retryDelivery(for item: RecordingItem) async {
        guard let existing = workflowResultsByFilePath[item.filePath] else {
            await processRecording(item)
            return
        }

        guard !isProcessingWorkflow else { return }
        isProcessingWorkflow = true
        processingRecordingID = item.id
        errorMessage = nil
        statusMessage = uiText("正在重新傳送「{0}」會議紀要…", existing.minutes.metadata.title)

        defer {
            isProcessingWorkflow = false
            processingRecordingID = nil
        }

        let context = DeliveryContext(
            audioFileURL: item.fileURL,
            recordingFileName: item.fileName,
            title: existing.minutes.metadata.title,
            date: existing.minutes.metadata.date,
            time: existing.minutes.metadata.time,
            meetingApp: selectedMeetingApp.localizedLabel,
            sourceTag: item.sourceMode.sourceTag,
            attendees: existing.minutes.metadata.attendees,
            transcript: existing.transcript,
            minutes: existing.minutes,
            englishMinutes: existing.englishMinutes,
            minutesMarkdownFileURL: existing.minutesMarkdownURL,
            minutesJSONFileURL: existing.minutesJSONURL,
            driveURL: existing.deliveryReport.result(for: .googleDrive)?.externalURL,
            notionPageURL: existing.deliveryReport.result(for: .notion)?.externalURL
        )

        let orchestrator = self.deliveryOrchestrator
        let activeDeliverySettings = self.deliverySettings
        let activeKeychain = self.keychain
        let report = await runWithAccessibleAudio(item.fileURL, fallback: {
            await orchestrator.deliverAll(
                settings: activeDeliverySettings,
                context: context,
                keychain: activeKeychain
            )
        })

        let updatedResult = MeetingWorkflowResult(
            transcript: existing.transcript,
            minutes: existing.minutes,
            englishMinutes: existing.englishMinutes,
            deliveryReport: report,
            minutesMarkdownURL: existing.minutesMarkdownURL,
            minutesJSONURL: existing.minutesJSONURL,
            englishMinutesJSONURL: existing.englishMinutesJSONURL
        )
        workflowResultsByFilePath[item.filePath] = updatedResult
        deliveryReportsByFileName[item.fileName] = report

        if let emailResult = report.result(for: .email),
           emailResult.status == .composePrepared,
           let payload = emailResult.composePayload {
            activeMailComposePayload = payload
        }

        if report.allEnabledSucceeded {
            statusMessage = uiText("已成功重新傳送所有已啟用的目的地。")
        } else {
            let failedNames = report.results
                .filter { $0.status == .failed }
                .map { $0.destination.displayName }
                .joined(separator: "、")
            errorMessage = uiText("以下目的地仍傳送失敗：{0}", failedNames)
        }
    }

    public func saveDefaultEmailRecapLanguage(_ language: EmailRecapLanguage) {
        deliverySettings.email.recapLanguage = language
        saveDeliverySettings()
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

    public func generateEnglishMinutesOnDemand(for item: RecordingItem) async throws -> MeetingMinutesDocument {
        guard let existing = workflowResultsByFilePath[item.filePath] else {
            throw AppStoreError.invalidInput(uiText("此錄音尚未產出會議紀要，請先點擊「本機生成紀要」。"))
        }
        if let cachedEN = existing.englishMinutes {
            return cachedEN
        }
        let plan = try AIConfigurationStore.resolveExecutionPlan(config: aiConfig, keychain: keychain)
        let generator = CompositeMinutesGenerator()
        guard let english = try await generator.generateEnglishMinutes(from: existing.minutes, plan: plan) else {
            throw AppStoreError.providerBadResponse(
                provider: uiText("AI 翻譯"),
                message: uiText("無法產出英文會議 Recap，請稍後再試。")
            )
        }
        var enURL = existing.englishMinutesJSONURL
        if let jsonURL = existing.minutesJSONURL {
            let candidate = URL(fileURLWithPath: jsonURL.path.replacingOccurrences(of: ".minutes.json", with: ".minutes.en.json"))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(english), let text = String(data: data, encoding: .utf8) {
                try? text.write(to: candidate, atomically: true, encoding: .utf8)
                enURL = candidate
            }
        }
        workflowResultsByFilePath[item.filePath] = MeetingWorkflowResult(
            transcript: existing.transcript,
            minutes: existing.minutes,
            englishMinutes: english,
            deliveryReport: existing.deliveryReport,
            minutesMarkdownURL: existing.minutesMarkdownURL,
            minutesJSONURL: existing.minutesJSONURL,
            englishMinutesJSONURL: enURL
        )
        return english
    }

    public func buildMailComposePayload(
        for item: RecordingItem,
        language: EmailRecapLanguage,
        recipientsOverride: [String]? = nil,
        ccOverride: [String]? = nil,
        subjectOverride: String? = nil,
        attachMarkdown: Bool? = nil,
        englishMinutesOverride: MeetingMinutesDocument? = nil
    ) -> MailComposePayload {
        var effectiveConfig = deliverySettings.email
        effectiveConfig.recapLanguage = language
        if let recipientsOverride {
            effectiveConfig.recipientEmails = recipientsOverride
        }
        if let ccOverride {
            effectiveConfig.ccEmails = ccOverride
        }
        if let attachMarkdown {
            effectiveConfig.attachMarkdownFile = attachMarkdown
        }

        if let existing = workflowResultsByFilePath[item.filePath] {
            let service = EmailDeliveryService()
            let context = DeliveryContext(
                audioFileURL: item.fileURL,
                recordingFileName: item.fileName,
                title: existing.minutes.metadata.title,
                date: existing.minutes.metadata.date,
                time: existing.minutes.metadata.time,
                meetingApp: selectedMeetingApp.localizedLabel,
                sourceTag: item.sourceMode.sourceTag,
                attendees: existing.minutes.metadata.attendees,
                transcript: existing.transcript,
                minutes: existing.minutes,
                englishMinutes: englishMinutesOverride ?? existing.englishMinutes,
                minutesMarkdownFileURL: existing.minutesMarkdownURL,
                minutesJSONFileURL: existing.minutesJSONURL,
                driveURL: existing.deliveryReport.result(for: .googleDrive)?.externalURL,
                notionPageURL: existing.deliveryReport.result(for: .notion)?.externalURL
            )
            if let payload = try? service.buildMailComposePayload(
                config: effectiveConfig,
                context: context,
                languageOverride: language,
                subjectOverride: subjectOverride,
                allowEmptyRecipients: true,
                includeLinks: true
            ) {
                return payload
            }
        }

        let fallbackTitle = inferMeetingTitle(from: item.fileName)
        let dateStr = Self.inferISODate(from: item.fileName) ?? RecordingNaming.hktIsoDate(for: item.createdAt)
        let subject = (subjectOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? subjectOverride!.trimmingCharacters(in: .whitespacesAndNewlines)
            : EmailMIMEBuilder.renderSubject(
                template: effectiveConfig.subjectTemplate,
                title: fallbackTitle,
                date: dateStr,
                language: language
            )
        let fallbackPlain: String
        let fallbackHTML: String
        switch language {
        case .english:
            fallbackPlain = "Recording File: \(item.fileName)\nDate: \(dateStr)\n(Meeting minutes have not been generated yet. Run Generate Minutes first to include the full Executive Recap.)"
            fallbackHTML = "<p><strong>Recording File:</strong> \(item.fileName)</p><p><strong>Date:</strong> \(dateStr)</p><p>Generate meeting minutes first to include the full Executive Recap.</p>"
        case .bilingual:
            fallbackPlain = "會議錄音檔案：\(item.fileName)\n儲存日期：\(dateStr)\n（尚未執行 AI 紀要生成，請先點擊「本機生成紀要」以產出中英雙語 Recap。）\n\n---\nRecording File: \(item.fileName)\nDate: \(dateStr)\n(Generate meeting minutes first to include the full Bilingual Recap.)"
            fallbackHTML = "<p><strong>會議錄音檔案：</strong>\(item.fileName)</p><p><strong>儲存日期：</strong>\(dateStr)</p><p>請先執行「本機生成紀要」以附加完整中英雙語 Recap。</p><hr/><p><strong>Recording File:</strong> \(item.fileName) · <strong>Date:</strong> \(dateStr)</p>"
        case .chinese:
            fallbackPlain = "會議錄音檔案：\(item.fileName)\n儲存日期：\(dateStr)\n（尚未執行 AI 紀要生成，請先點擊「本機生成紀要」以附加完整會議 Recap。）"
            fallbackHTML = "<p><strong>會議錄音檔案：</strong>\(item.fileName)</p><p><strong>儲存日期：</strong>\(dateStr)</p><p>請先執行「本機生成紀要」以附加完整會議 Recap。</p>"
        }
        return MailComposePayload(
            to: effectiveConfig.recipientEmails,
            cc: effectiveConfig.ccEmails,
            subject: subject,
            plainTextBody: fallbackPlain,
            htmlBody: fallbackHTML,
            attachmentURL: nil
        )
    }

    public func sendDirectEmail(
        for item: RecordingItem,
        language: EmailRecapLanguage,
        recipients: [String],
        cc: [String],
        subject: String,
        attachMarkdown: Bool,
        englishMinutesOverride: MeetingMinutesDocument? = nil
    ) async throws -> DeliveryDestinationResult {
        guard let existing = workflowResultsByFilePath[item.filePath] else {
            throw AppStoreError.invalidInput(uiText("請先點擊「本機生成紀要」產出會議紀要後再直接寄送。"))
        }
        var effectiveConfig = deliverySettings.email
        effectiveConfig.enabled = true
        effectiveConfig.recapLanguage = language
        effectiveConfig.recipientEmails = recipients
        effectiveConfig.ccEmails = cc
        effectiveConfig.attachMarkdownFile = attachMarkdown
        if !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            effectiveConfig.subjectTemplate = subject
        }
        let context = DeliveryContext(
            audioFileURL: item.fileURL,
            recordingFileName: item.fileName,
            title: existing.minutes.metadata.title,
            date: existing.minutes.metadata.date,
            time: existing.minutes.metadata.time,
            meetingApp: selectedMeetingApp.localizedLabel,
            sourceTag: item.sourceMode.sourceTag,
            attendees: existing.minutes.metadata.attendees,
            transcript: existing.transcript,
            minutes: existing.minutes,
            englishMinutes: englishMinutesOverride ?? existing.englishMinutes,
            minutesMarkdownFileURL: existing.minutesMarkdownURL,
            minutesJSONFileURL: existing.minutesJSONURL,
            driveURL: existing.deliveryReport.result(for: .googleDrive)?.externalURL,
            notionPageURL: existing.deliveryReport.result(for: .notion)?.externalURL
        )
        let service = EmailDeliveryService()
        return await service.deliver(config: effectiveConfig, context: context, keychain: keychain)
    }

    public func openMailCompose(for item: RecordingItem, language: EmailRecapLanguage? = nil) {
        let effectiveLanguage = language ?? deliverySettings.email.recapLanguage
        activeMailComposePayload = buildMailComposePayload(
            for: item,
            language: effectiveLanguage
        )
    }

    private func runWithAccessibleAudio<T: Sendable>(
        _ audioURL: URL,
        operation: () async throws -> T
    ) async throws -> T {
        if storageConfig.activePreset != .appDocuments,
           storageConfig.bookmarkData != nil,
           !FileManager.default.isReadableFile(atPath: audioURL.path) {
            return try await audioStorageManager.withScopedDirectoryAccess { _ in
                try await operation()
            }
        }
        return try await operation()
    }

    private func runWithAccessibleAudio<T: Sendable>(
        _ audioURL: URL,
        fallback: () async -> T
    ) async -> T {
        if storageConfig.activePreset != .appDocuments,
           storageConfig.bookmarkData != nil,
           !FileManager.default.isReadableFile(atPath: audioURL.path),
           let scopedResult = try? await audioStorageManager.withScopedDirectoryAccess({ _ in
               await fallback()
           }) {
            return scopedResult
        }
        return await fallback()
    }

    // MARK: - Legacy GoogleDriveExporter Compatibility

    public func handlePickedDriveFolder(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            do {
                try driveExporter.saveLinkedFolderBookmark(for: url)
                linkedFolderDisplayName = driveExporter.linkedFolderDisplayName
                errorMessage = nil
                statusMessage = uiText("已連結 Google Drive 資料夾：{0}", linkedFolderDisplayName ?? ExportDestinationConfig.expectedFolderName)
                if autoExportEnabled {
                    autoExportPendingAppGroupRecordings()
                }
            } catch {
                errorMessage = uiText("儲存 Google Drive 資料夾書籤失敗：{0}", redactError(error))
            }
        case .failure(let error):
            errorMessage = uiText("選擇資料夾失敗：{0}", redactError(error))
        }
    }

    public func unlinkDriveFolder() {
        driveExporter.clearLinkedFolderBookmark()
        linkedFolderDisplayName = nil
        statusMessage = uiText("已取消連結 Google Drive 資料夾。")
    }

    public func exportRecording(_ item: RecordingItem) {
        do {
            let destinationName = try driveExporter.exportRecording(item)
            appGroupStorage.recordExport(fileName: item.fileName, destinationName: destinationName)
            updateItemStatus(filePath: item.filePath, status: .exported(destinationName: destinationName, exportedAt: Date()))
            errorMessage = nil
            statusMessage = uiText("已將 {0} 匯出至 Google Drive「{1}」。", item.fileName, destinationName)
        } catch {
            let redacted = redactError(error)
            updateItemStatus(filePath: item.filePath, status: .failed(message: redacted))
            errorMessage = redacted
        }
    }

    private func autoExportPendingAppGroupRecordings() {
        let pendingAppGroup = recordings.filter { $0.isFromAppGroup && !$0.exportStatus.isExported }
        for item in pendingAppGroup {
            exportRecording(item)
        }
    }

    private func updateItemStatus(filePath: String, status: RecordingExportStatus) {
        guard let index = recordings.firstIndex(where: { $0.filePath == filePath }) else { return }
        recordings[index].exportStatus = status
    }

    // MARK: - Helpers

    private func startMeteringTimer() {
        stopMeteringTimer()
        meteringTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecordingExternal else { return }
                self.elapsedSeconds = self.externalRecorder.currentElapsedTime
                self.audioLevel = self.externalRecorder.currentAudioLevel
                self.sealedSegmentCount = self.externalRecorder.sealedSegmentCount
                self.isPausedByInterruption = self.externalRecorder.isPausedByInterruption
                self.pushWatchStatus(force: false)
            }
        }
    }

    // MARK: - Apple Watch Integration

    private func configureWatchConnectivity() {
        watchConnectivity.onConnectionStateChange = { [weak self] state in
            guard let self else { return }
            self.isWatchPaired = state.isPaired
            self.isWatchAppInstalled = state.isWatchAppInstalled
            self.isWatchReachable = state.isReachable
            if state.isPaired {
                self.pushWatchStatus(force: true)
            }
        }

        watchConnectivity.onWatchRecordingReceived = { [weak self] copiedURL, metadata in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.importWatchRecordingAsync(fileURL: copiedURL, metadata: metadata)
            }
        }

        watchConnectivity.onRemoteCommand = { [weak self] command, title in
            guard let self else { return WatchPhoneStatusSnapshot() }
            return await self.handleWatchRemoteCommand(command, title: title)
        }

        watchConnectivity.activate()
    }

    public func currentWatchStatusSnapshot() -> WatchPhoneStatusSnapshot {
        WatchPhoneStatusSnapshot(
            isRecording: isRecordingExternal,
            elapsedSeconds: elapsedSeconds,
            meetingTitle: meetingTitle,
            lastStatusMessage: statusMessage ?? "",
            updatedAtEpoch: Date().timeIntervalSince1970
        )
    }

    public func pushWatchStatus(force: Bool) {
        let now = Date()
        if !force && now.timeIntervalSince(lastWatchStatusPushTime) < 3.0 {
            return
        }
        lastWatchStatusPushTime = now
        watchConnectivity.pushPhoneStatus(currentWatchStatusSnapshot())
    }

    public func handleWatchRemoteCommand(_ command: WatchRemoteCommand, title: String?) async -> WatchPhoneStatusSnapshot {
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            meetingTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch command {
        case .startPhoneRecording:
            if activeSourceMode != .externalMic {
                activeSourceMode = .externalMic
            }
            if !isRecordingExternal {
                await startExternalRecording()
            }
        case .stopPhoneRecording:
            if isRecordingExternal {
                stopExternalRecording()
            }
        case .requestStatus:
            break
        }
        let snapshot = currentWatchStatusSnapshot()
        watchConnectivity.pushPhoneStatus(snapshot)
        return snapshot
    }

    public func importWatchRecording(fileURL: URL, metadata: WatchRecordingTransferMetadata) {
        Task { @MainActor [weak self] in
            await self?.importWatchRecordingAsync(fileURL: fileURL, metadata: metadata)
        }
    }

    public func importWatchRecordingAsync(fileURL: URL, metadata: WatchRecordingTransferMetadata) async {
        #if canImport(UIKit)
        let bgToken = IOSBackgroundTaskToken.begin(name: "ImportWatchRecording")
        defer { bgToken.endIfNeeded() }
        #endif

        let cleanTitle = metadata.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleForArchive = cleanTitle.isEmpty ? "AppleWatch" : "AppleWatch_\(cleanTitle)"
        let recordedDate = Date(timeIntervalSince1970: metadata.recordedAtEpoch)

        // Multi-segment long Apple Watch recording assembly: collect segments until final arrives, then stitch cleanly!
        if metadata.isMultiSegmentSession, let sessionID = metadata.sessionID, !sessionID.isEmpty {
            let assemblyRoot = Self.watchSessionAssemblyRootURL()
            let store = SegmentedAudioSessionStore(rootDirectoryURL: assemblyRoot)
            let sessionDir = store.sessionDirectoryURL(for: sessionID, prefix: "watch_")
            do {
                try AudioFileProtectionHelper.createProtectedDirectory(at: sessionDir)
                let segDest = store.segmentURL(in: sessionDir, index: metadata.segmentIndex, fileExtension: "m4a")
                let fm = FileManager.default
                if fm.fileExists(atPath: segDest.path) {
                    try? fm.removeItem(at: segDest)
                }
                try fm.moveItem(at: fileURL, to: segDest)
                watchConnectivity.removeInboxItem(fileURL)

                var manifest = store.loadManifest(in: sessionDir) ?? RecordingSessionManifest(
                    sessionID: sessionID,
                    title: cleanTitle.isEmpty ? "Apple Watch 錄音" : cleanTitle,
                    meetingApp: "Apple Watch",
                    sourceTag: AudioSourceMode.externalMic.sourceTag,
                    startedAtEpoch: metadata.recordedAtEpoch,
                    isActive: !metadata.isFinalSegment
                )
                manifest.segments.removeAll { $0.index == metadata.segmentIndex }
                manifest.segments.append(RecordedSegmentEntry(
                    index: metadata.segmentIndex,
                    fileName: segDest.lastPathComponent,
                    durationSeconds: metadata.durationSeconds,
                    byteSize: (try? fm.attributesOfItem(atPath: segDest.path)[.size] as? NSNumber)?.int64Value ?? 0,
                    createdAtEpoch: Date().timeIntervalSince1970,
                    finalized: true
                ))
                if metadata.isFinalSegment {
                    manifest.isActive = false
                }
                manifest.updatedAtEpoch = Date().timeIntervalSince1970
                try store.saveManifest(manifest, in: sessionDir)

                let allSegments = store.listSegmentURLs(in: sessionDir)
                let expectedCount = max(metadata.totalSegments, allSegments.count)
                let readyToStitch = !manifest.isActive && allSegments.count >= expectedCount

                if !readyToStitch {
                    statusMessage = uiText("已收到 Apple Watch 第 {0} 段錄音（等待其餘分段傳完後自動合併）…", metadata.segmentIndex + 1)
                    pushWatchStatus(force: true)
                    return
                }

                let mergedURL = assemblyRoot.appendingPathComponent("watch_merged_\(UUID().uuidString).m4a", isDirectory: false)
                let stitched = try await CoreAudioSegmentStitcher.stitchSegments(allSegments, outputURL: mergedURL)
                let archived = try audioStorageManager.saveAudioFile(
                    from: stitched.outputURL,
                    title: titleForArchive,
                    sourceTag: AudioSourceMode.externalMic.sourceTag,
                    date: recordedDate
                )
                store.removeSessionDirectory(sessionDir)

                receivedWatchRecordingCount += 1
                let savedItem = RecordingItem(
                    fileName: archived.fileName,
                    filePath: archived.finalURL.path,
                    sourceMode: .externalMic,
                    createdAt: recordedDate,
                    fileSizeBytes: archived.byteSize,
                    durationSeconds: stitched.durationSeconds,
                    exportStatus: .pending,
                    isFromAppGroup: false
                )
                statusMessage = uiText("已合併 Apple Watch {0} 段長錄音：{1}", stitched.mergedSegmentCount, archived.fileName)
                errorMessage = nil
                refreshRecordings()
                await dispatchWatchPostImportActions(savedItem: savedItem, cleanTitle: cleanTitle)
                pushWatchStatus(force: true)
                return
            } catch {
                errorMessage = uiText("合併 Apple Watch 長錄音失敗：{0}", redactError(error))
                pushWatchStatus(force: true)
                return
            }
        }

        // Single-segment Watch recording fast path
        do {
            let archived = try audioStorageManager.saveAudioFile(
                from: fileURL,
                title: titleForArchive,
                sourceTag: AudioSourceMode.externalMic.sourceTag,
                date: recordedDate
            )
            watchConnectivity.removeInboxItem(fileURL)
            receivedWatchRecordingCount += 1
            let savedItem = RecordingItem(
                fileName: archived.fileName,
                filePath: archived.finalURL.path,
                sourceMode: .externalMic,
                createdAt: recordedDate,
                fileSizeBytes: archived.byteSize,
                durationSeconds: metadata.durationSeconds > 0
                    ? metadata.durationSeconds
                    : Self.probeAudioDuration(url: archived.finalURL),
                exportStatus: .pending,
                isFromAppGroup: false
            )
            statusMessage = uiText("已收到 Apple Watch 錄音：{0}", archived.fileName)
            errorMessage = nil
            refreshRecordings()
            await dispatchWatchPostImportActions(savedItem: savedItem, cleanTitle: cleanTitle)
            pushWatchStatus(force: true)
        } catch {
            errorMessage = uiText("匯入 Apple Watch 錄音失敗：{0}", redactError(error))
            pushWatchStatus(force: true)
        }
    }

    private func dispatchWatchPostImportActions(savedItem: RecordingItem, cleanTitle: String) async {
        if autoExportEnabled && driveExporter.hasLinkedFolder {
            exportRecording(savedItem)
        }

        if autoProcessMinutesOnStop && isAIConfigured {
            await processRecording(savedItem)
        }
    }

    private func stopMeteringTimer() {
        meteringTimer?.invalidate()
        meteringTimer = nil
    }

    private func collectKnownSecrets() -> [String] {
        CredentialAccount.allCases.compactMap { try? keychain.loadSecret(for: $0) }
    }

    private func redactError(_ error: Error) -> String {
        SecretRedactor.redact(error.localizedDescription, knownSecrets: collectKnownSecrets())
    }

    private func redactErrorMessage(_ message: String) -> String {
        SecretRedactor.redact(message, knownSecrets: collectKnownSecrets())
    }

    private func inferMeetingTitle(from fileName: String) -> String {
        let stem = (fileName as NSString).deletingPathExtension
        let parts = stem.split(separator: "_").map(String.init)
        if parts.count >= 3, parts[0].count == 8, parts[1].count == 4 {
            let core = parts.dropFirst(2).filter {
                !["external", "internal", "both"].contains($0.lowercased())
            }
            if !core.isEmpty {
                return core.joined(separator: " ")
            }
        }
        return stem.isEmpty ? "會議紀錄" : stem
    }

    private static func inferISODate(from fileName: String) -> String? {
        let chars = Array(fileName)
        guard chars.count >= 8 else { return nil }
        let prefix = String(chars[0..<8])
        guard prefix.allSatisfy(\.isNumber) else { return nil }
        return "\(String(chars[0..<4]))-\(String(chars[4..<6]))-\(String(chars[6..<8]))"
    }

    private static func inferTimeHHMM(from fileName: String) -> String? {
        let chars = Array(fileName)
        guard chars.count >= 13, chars[8] == "_" || chars[8] == "-" else { return nil }
        let timePart = String(chars[9..<13])
        guard timePart.allSatisfy(\.isNumber) else { return nil }
        return "\(String(chars[9..<11])):\(String(chars[11..<13]))"
    }

    private static func probeAudioDuration(url: URL) -> TimeInterval {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        if let player = try? AVAudioPlayer(contentsOf: url) {
            return player.duration
        }
        return 0
    }
}

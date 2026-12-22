import Foundation
import AppKit
import CoreGraphics
import SwiftUI
import Speech
import Combine
import MacRecorderCore
import MeetingRecorderCore
import MeetingRecorderKit

public typealias AudioSourceMode = MacRecorderCore.AudioSourceMode

@MainActor
final class RecorderViewModel: ObservableObject {
    let workflow: MacWorkflowController

    @Published var sourceState: AudioSourceState
    @Published var inputDevices: [AudioDeviceDescriptor] = []
    @Published var loopbackDevices: [AudioDeviceDescriptor] = []
    @Published var detectedApps: [DetectedMeetingApp] = []
    @Published var selectableApps: [DetectedMeetingApp] = []
    @Published var detectedPrimaryApp: DetectedMeetingApp? = nil
    @Published var selectedAppName: String = ""
    @Published var isManualAppSelection: Bool = false
    @Published var meetingTitle: String = ""
    @Published var previewNow: Date = Date()
    @Published var focusRequestToken: Int = 0
    @Published var permissions: TCCPermissionSnapshot = .current()

    @Published var isRecording: Bool = false
    @Published private(set) var isStartingRecording = false
    @Published var isFinalizingRecording: Bool = false
    @Published var isProcessingPipeline: Bool = false
    @Published var pendingPipelineCount: Int = 0
    @Published var activePipelineTitle: String? = nil
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var rmsLevel: Float = 0
    @Published var waveformHistory: [Float] = Array(repeating: 0.08, count: 28)
    @Published var recordings: [ArchivedRecordingItem] = []
    @Published var trashedRecordings: [TrashedRecordingItem] = []
    @Published var statusMessage: String = uiText("待命中 — 可直接輸入會議主題，日期與時間將自動歸檔")
    @Published var lastSavedURL: URL?
    @Published var requestedDraftID: UUID?
    @Published private(set) var liveDraft: LiveMinutesDraft?
    @Published private(set) var recentDrafts: [LiveMinutesDraft] = []
    @Published var liveLanguage = UserDefaults.standard.string(forKey: "dev.olk.sonleaf.liveLanguage") ?? "off" {
        didSet { UserDefaults.standard.set(liveLanguage, forKey: "dev.olk.sonleaf.liveLanguage") }
    }

    func draft(for url: URL) -> LiveMinutesDraft? {
        recentDrafts.first { $0.matches(url) }
    }

    private func forgetDraft(for url: URL) {
        draft(for: url)?.cancel()
        recentDrafts.removeAll { $0.matches(url) }
        if liveDraft?.matches(url) == true { liveDraft = nil }
    }
    @Published var lastPipelineSummary: String?
    @Published private(set) var pendingBackgroundFiles: Set<String> = []
    @Published private(set) var editingMinutesFiles: Set<String> = []

    func isBusy(_ item: ArchivedRecordingItem) -> Bool {
        pendingBackgroundFiles.contains(item.fileName) || editingMinutesFiles.contains(item.fileName)
            || (isProcessingPipeline && activePipelineTitle == item.title)
    }
    @Published var errorMessage: String?
    @Published var firstInstallErrorText: String?
    @Published var isShowingFirstInstallWelcome: Bool = false
    @Published var isShowingOnboardingSheet: Bool = false
    @Published var isLoginLaunchAgentEnabled: Bool = FirstInstallEnvironment.isAppStoreLoginItemEnabled()
    @Published var isInstalledInApplications: Bool = FirstInstallEnvironment.isInstalledInApplications()

    // Optional Opt-In Screen Recording + Visual Brief state (ALWAYS defaults to OFF to prevent accidental capture)
    @Published var isScreenCaptureEnabled: Bool = false
    @Published var screenCaptureTargetMode: ScreenCaptureTargetMode = .autoMeetingWindow
    @Published var autoResetScreenCaptureAfterRecording: Bool = true
    @Published var availableWindows: [CapturableWindowDescriptor] = []
    @Published var availableDisplays: [CapturableDisplayDescriptor] = []
    @Published var selectedWindowID: UInt32? = nil
    @Published var selectedDisplayID: UInt32? = nil
    @Published var isScreenCaptureActive: Bool = false
    @Published var capturedSlidesCount: Int = 0
    @Published var activeScreenTargetLabel: String = ""
    @Published var latestSlidePreviewImage: NSImage? = nil
    @Published var screenCaptureWarning: String? = nil

    private var activeSession: LiveRecordingSession?
    private var activeScreenSession: ScreenVideoCaptureSession?
    private var activeRecordingSource: AudioSourceMode = .internalSystem
    private var sleepActivityToken: NSObjectProtocol?
    private var recordingTimer: Timer?
    private var refreshTimer: Timer?
    private var recordingStartDate: Date?
    private var lastDisplayedElapsedSecond: Int = -1
    private var lastTrashAutoPurgeAt: Date = Date()
    private let stateURL: URL

    private struct QueuedWorkflowJob: Sendable {
        let fileURL: URL
        let source: AudioSourceMode
        let title: String
        let meetingApp: String?
        let date: String
        let time: String
        let slidesManifestURL: URL?
        let screenVideoURL: URL?
        let force: Bool
    }
    private var pendingWorkflowQueue: [QueuedWorkflowJob] = []
    private var workflowWorkerTask: Task<Void, Never>?

    var onRecordingStateChanged: ((Bool) -> Void)?
    var onStatusAppearanceChanged: (() -> Void)?
    var onClosePanelRequested: (() -> Void)?
    var onOpenMainWindowRequested: (() -> Void)?

    private static let pendingAutoRecordTimestampKey = "mmp.pendingPermissionAutoRecordTimestamp"
    private static let pendingAutoRecordTitleKey = "mmp.pendingPermissionAutoRecordTitle"
    private static let pendingAutoRecordSourceKey = "mmp.pendingPermissionAutoRecordSource"
    private static let pendingAutoStartFlagKey = "mmp.pendingPermissionAutoStartRecording"

    var autoFallbackTitle: String {
        // The archive title must not depend on a UI switch during a session.
        selectedAppName.isEmpty ? "會議錄音" : "\(selectedAppName) 會議"
    }

    var effectiveMeetingTitle: String {
        let trimmed = meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? autoFallbackTitle : trimmed
    }

    var activeArchiveDate: Date {
        recordingStartDate ?? previewNow
    }

    var formattedArchiveDateTime: String {
        "\(RecordingOutputNaming.hktIsoDateString(from: activeArchiveDate)) \(RecordingOutputNaming.hktColonTimeString(from: activeArchiveDate)) (HKT)"
    }

    var archiveRelativePathPreview: String {
        RecordingOutputNaming.relativeArchivePreview(
            title: effectiveMeetingTitle,
            source: isRecording ? activeRecordingSource : sourceState.activeSource,
            date: activeArchiveDate
        )
    }

    var archiveStorageDisplayName: String {
        workflow.storageConfig.interfaceName
    }

    init(
        stateURL: URL = AudioSourceState.defaultStateFileURL(),
        workflow: MacWorkflowController? = nil
    ) {
        self.stateURL = stateURL
        self.workflow = workflow ?? MacWorkflowController()
        if let loaded = try? AudioSourceState.load(from: stateURL) {
            self.sourceState = loaded
        } else {
            self.sourceState = AudioSourceState()
        }
        self.screenCaptureTargetMode = self.sourceState.screenCaptureTargetMode
        self.autoResetScreenCaptureAfterRecording = self.sourceState.autoResetScreenCaptureAfterRecording
        self.isScreenCaptureEnabled = false
        refreshEnvironment()
        refreshLibrary()
        startBackgroundRefreshTimer()
        Task { [weak self] in
            await self?.recoverUnfinalizedStagingSessions()
        }
    }

    static func persistentMacStagingDirectoryURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("MeetingRecorderMac", isDirectory: true)
            .appendingPathComponent("Staging", isDirectory: true)
    }

    /// Recovers any unfinished crash-safe rolling audio segments (`session_*`) or screen recordings (`screen_*`)
    /// left behind after an unexpected Mac app crash, force-quit, or power loss.
    func recoverUnfinalizedStagingSessions() async {
        guard !isRecording, !isStartingRecording, !isFinalizingRecording else { return }
        let stagingRoot = Self.persistentMacStagingDirectoryURL()
        let store = SegmentedAudioSessionStore(rootDirectoryURL: stagingRoot)
        let crashedAudioSessions = store.discoverRecoverableSessions(
            excludingDirectory: nil,
            prefixes: [SegmentedAudioSessionStore.sessionPrefix]
        )

        // Snapshot before the first suspension. A new live session must never be rescued.
        let fm = FileManager.default
        let stagingEntries = (try? fm.contentsOfDirectory(
            at: stagingRoot, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        var recoveredCount = 0
        // A crash between stitching and archiving leaves a playable file without its session folder.
        for file in stagingEntries where file.lastPathComponent.hasPrefix("mmp-live-") && file.pathExtension == "m4a" {
            guard CoreAudioSegmentStitcher.probePlayableDuration(at: file) > 0 else { continue }
            let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            if (try? workflow.audioStorageManager.saveAudioFile(from: file, title: "（自動救回）中斷會議錄音", sourceTag: "unknown", date: created)) != nil {
                recoveredCount += 1
            }
        }
        for session in crashedAudioSessions {
            let startedAt = session.manifest?.startedAt ?? Date()
            let rawTitle = (session.manifest?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? "中斷會議錄音" : rawTitle
            let sourceTag = session.manifest?.sourceTag ?? "internal"
            let sourceMode = AudioSourceMode(flexible: sourceTag) ?? .internalSystem
            let mergedTmp = stagingRoot.appendingPathComponent("recovered_\(UUID().uuidString).m4a", isDirectory: false)

            if let stitched = try? await CoreAudioSegmentStitcher.stitchSegments(session.segmentURLs, outputURL: mergedTmp) {
                if let saved = try? workflow.saveRecordedAudio(
                    from: stitched.outputURL,
                    title: "（自動救回）\(title)",
                    source: sourceMode,
                    date: startedAt
                ) {
                    store.removeSessionDirectory(session.directoryURL)
                    recoveredCount += 1
                    let hktDate = RecordingOutputNaming.hktIsoDateString(from: startedAt)
                    let hktTime = RecordingOutputNaming.hktColonTimeString(from: startedAt)
                    enqueueNativeWorkflow(
                        for: saved.finalURL,
                        source: sourceMode,
                        title: "（自動救回）\(title)",
                        meetingApp: session.manifest?.meetingApp.isEmpty == false ? session.manifest?.meetingApp : nil,
                        date: hktDate,
                        time: hktTime
                    )
                } else {
                    try? FileManager.default.removeItem(at: mergedTmp)
                }
            }
        }

        // Also rescue any orphaned screen recording session folders (`screen_*`) containing playable MP4 segments
        for dir in stagingEntries where dir.lastPathComponent.hasPrefix("screen_") {
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            let segments = entries.filter { $0.lastPathComponent.hasPrefix("video_seg_") && $0.pathExtension == "mp4" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            var inputs = segments
            if inputs.isEmpty {
                for name in ["screen_merged.mp4", "recovered_screen.mp4"] {
                    let file = dir.appendingPathComponent(name)
                    if await ScreenVideoMuxer.probeVideoDuration(at: file) > 0 {
                        inputs = [file]
                        break
                    }
                }
            }
            guard !inputs.isEmpty else { continue }
            let created = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            let tmp = dir.appendingPathComponent("rescue-\(UUID().uuidString).mp4")
            defer { try? fm.removeItem(at: tmp) }
            let merged = await ScreenVideoMuxer.concatenateVideoSegments(inputs, outputURL: tmp)
            guard merged.ok, merged.byteSize > 0 else { continue }
            let archiveByDate = workflow.audioStorageManager.loadConfig().archiveByDateSubfolders
            do {
                try await workflow.audioStorageManager.withScopedDirectoryAccess(isolation: MainActor.shared) { rootURL in
                    let planned = RecordingOutputNaming.makeOutputURL(
                        directory: rootURL, title: "（自動救回錄屏）會議畫面-\(dir.lastPathComponent.suffix(8))",
                        source: .internalSystem, format: .m4a, date: created, archiveByDate: archiveByDate)
                    let dest = ScreenArtifactNaming.companionScreenVideoURL(forAudioURL: planned)
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: tmp, to: dest)
                    guard (try fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value == merged.byteSize
                    else { throw CocoaError(.fileWriteUnknown) }
                }
                // Retain slides, unknown files and any segment skipped during partial recovery.
                if merged.mergedCount == inputs.count {
                    for input in inputs { try? fm.removeItem(at: input) }
                }
                recoveredCount += 1
            } catch {
                screenCaptureWarning = uiText("錄屏仍在暫存區，未能完成救回：{0}", error.localizedDescription)
            }
        }

        if recoveredCount > 0 {
            refreshLibrary()
            statusMessage = uiText("已自動救回 {0} 筆上次異常中斷的 Mac 錄音或錄屏。", recoveredCount)
        }
    }

    var detectedAutoMeetingWindow: CapturableWindowDescriptor? {
        ScreenTargetInventory.selectBestMeetingWindow(
            from: availableWindows,
            preferredAppName: selectedAppName.isEmpty ? nil : selectedAppName
        )
    }

    var screenCapturePreviewSummary: String {
        switch screenCaptureTargetMode {
        case .autoMeetingWindow:
            if let win = detectedAutoMeetingWindow {
                return uiText("將鎖定：{0}", win.displayLabel)
            }
            return uiText("尚未偵測到開啟中的 Teams／Zoom／騰訊會議視窗")
        case .specificWindow:
            if let wid = selectedWindowID,
               let win = availableWindows.first(where: { $0.windowID == wid }) {
                return uiText("將鎖定：{0}", win.displayLabel)
            }
            return uiText("請從下拉選單選擇要錄製的視窗")
        case .entireDisplay:
            if let did = selectedDisplayID,
               let disp = availableDisplays.first(where: { $0.displayID == did }) {
                return uiText("將錄製：{0}", disp.label)
            }
            if let main = availableDisplays.first {
                return uiText("將錄製：{0}", main.label)
            }
            return uiText("將錄製主螢幕")
        }
    }

    func setScreenCaptureTargetMode(_ mode: ScreenCaptureTargetMode) {
        guard !isRecording else { return }
        screenCaptureTargetMode = mode
        sourceState.screenCaptureTargetMode = mode
        persistState()
        refreshScreenTargets()
    }

    func setAutoResetScreenCapture(_ enabled: Bool) {
        autoResetScreenCaptureAfterRecording = enabled
        sourceState.autoResetScreenCaptureAfterRecording = enabled
        persistState()
    }

    func refreshScreenTargets() {
        availableDisplays = ScreenTargetInventory.listCapturableDisplays()
        availableWindows = ScreenTargetInventory.listCapturableWindows()
        if selectedDisplayID == nil || !availableDisplays.contains(where: { $0.displayID == selectedDisplayID }) {
            selectedDisplayID = availableDisplays.first(where: { $0.isMain })?.displayID ?? availableDisplays.first?.displayID
        }
        if let wid = selectedWindowID, !availableWindows.contains(where: { $0.windowID == wid }) {
            selectedWindowID = availableWindows.first?.windowID
        } else if selectedWindowID == nil {
            selectedWindowID = detectedAutoMeetingWindow?.windowID ?? availableWindows.first?.windowID
        }
    }

    var activeAppBadgeText: String {
        if isManualAppSelection {
            if selectedAppName.isEmpty {
                return uiText("來源 App：不標記")
            }
            return uiText("已指定：{0}", selectedAppName)
        }
        if let primary = detectedPrimaryApp, !primary.canonicalName.isEmpty {
            return "\(primary.signal.badgePrefix)：\(primary.canonicalName)"
        }
        if !selectedAppName.isEmpty {
            return uiText("已偵測：{0}", selectedAppName)
        }
        return uiText("來源 App：自動偵測")
    }

    var activeAppSymbolName: String {
        if isManualAppSelection {
            return selectedAppName.isEmpty ? "app.dashed" : "checkmark.circle.fill"
        }
        if let primary = detectedPrimaryApp {
            return primary.signal.symbolName
        }
        return "waveform.badge.magnifyingglass"
    }

    var isActiveAudioAppDetected: Bool {
        if isManualAppSelection {
            return !selectedAppName.isEmpty
        }
        return detectedPrimaryApp?.isActiveAudio == true
    }

    func selectSourceAppManually(_ appName: String?) {
        let cleaned = appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        isManualAppSelection = true
        selectedAppName = cleaned
        detectedPrimaryApp = cleaned.isEmpty
            ? nil
            : selectableApps.first(where: { $0.canonicalName == cleaned })
                ?? DetectedMeetingApp(
                    canonicalName: cleaned,
                    bundleIdentifier: "",
                    localizedName: cleaned,
                    isActiveAudio: false,
                    signal: .manualSelection
                )
        sourceState.detectedMeetingApp = selectedAppName.isEmpty ? nil : selectedAppName
        if isScreenCaptureEnabled || !availableWindows.isEmpty {
            refreshScreenTargets()
        }
    }

    func resetAppDetectionToAuto() {
        isManualAppSelection = false
        refreshEnvironment()
    }

    func refreshEnvironment() {
        inputDevices = AudioDeviceInventory.inputDevices()
        loopbackDevices = AudioDeviceInventory.virtualLoopbackDevices()
        if !isRecording {
            let pruned = sourceState.pruneDisconnectedDevices(
                availableInputs: inputDevices,
                availableLoopbacks: loopbackDevices
            )
            if pruned.clearedInputName != nil || pruned.clearedLoopbackName != nil {
                try? sourceState.save(to: stateURL)
            }
        }
        let latestDetected = MeetingAppDetector.detectRunningApps()
        let latestSelectable = MeetingAppDetector.detectSelectableApps()
        detectedApps = latestDetected
        selectableApps = latestSelectable
        permissions = TCCPermissionSnapshot.current()
        isLoginLaunchAgentEnabled = FirstInstallEnvironment.isLoginLaunchAgentInstalled()
        isInstalledInApplications = FirstInstallEnvironment.isInstalledInApplications()
        if !isRecording {
            previewNow = Date()
        }

        if !isManualAppSelection {
            // Always track the live top-ranked app dynamically (never stay stuck on an idle background app).
            if let primary = latestDetected.first {
                detectedPrimaryApp = primary
                selectedAppName = primary.canonicalName
            } else {
                detectedPrimaryApp = nil
                selectedAppName = ""
            }
        } else if !selectedAppName.isEmpty {
            if let refreshedMatch = latestSelectable.first(where: { $0.canonicalName == selectedAppName }) {
                detectedPrimaryApp = refreshedMatch
            }
        }

        sourceState.detectedMeetingApp = selectedAppName.isEmpty ? nil : selectedAppName
        if isScreenCaptureEnabled || !availableWindows.isEmpty {
            refreshScreenTargets()
        }
    }

    /// Refreshes live CoreAudio active-audio app detection DURING recording so if audio starts
    /// in another app after pressing Record, the true audio-producing app is captured automatically.
    func refreshActiveAudioAppDuringRecording() {
        guard isRecording, !isManualAppSelection else { return }
        let latestDetected = MeetingAppDetector.detectRunningApps()
        detectedApps = latestDetected
        if let activeAudioApp = latestDetected.first(where: { $0.isActiveAudio }) {
            let currentIsCall = detectedPrimaryApp?.signal == .activeCallAudio
            let newIsCall = activeAudioApp.signal == .activeCallAudio
            if detectedPrimaryApp == nil
                || detectedPrimaryApp?.isActiveAudio == false
                || (!currentIsCall && newIsCall)
                || selectedAppName.isEmpty {
                detectedPrimaryApp = activeAudioApp
                selectedAppName = activeAudioApp.canonicalName
                sourceState.detectedMeetingApp = selectedAppName
            }
        }
    }

    func requestTopicFocus() {
        focusRequestToken += 1
    }

    func switchSource(_ mode: AudioSourceMode) {
        guard !isRecording else { return }
        sourceState.switchSource(mode)
        errorMessage = nil
        statusMessage = uiText("已切換音源為：{0}", mode.shortLabel)
        persistState()
        onRecordingStateChanged?(isRecording)
    }

    func selectInputDevice(uid: String?) {
        guard !isRecording else { return }
        if let uid, let dev = inputDevices.first(where: { $0.uid == uid }) {
            sourceState.selectInputDevice(dev)
        } else {
            sourceState.selectInputDevice(nil)
        }
        persistState()
    }

    func selectLoopbackDevice(uid: String?) {
        guard !isRecording else { return }
        if let uid, let dev = loopbackDevices.first(where: { $0.uid == uid }) {
            sourceState.selectLoopbackDevice(dev)
        } else {
            sourceState.selectLoopbackDevice(nil)
        }
        persistState()
    }

    func toggleRecording() {
        if isRecording {
            Task { await stopRecording() }
        } else if !isFinalizingRecording {
            Task { await startRecording() }
        }
    }

    func setLoginLaunchAgent(enabled: Bool) {
        do {
            try FirstInstallEnvironment.setAppStoreLoginItemEnabled(enabled)
            isLoginLaunchAgentEnabled = FirstInstallEnvironment.isAppStoreLoginItemEnabled()
            statusMessage = enabled
                ? uiText("已啟用開機自動常駐右上角選單列（下次登入將自動背景待命）。")
                : uiText("已關閉開機自動常駐（不影響目前使用中的視窗）。")
        } catch {
            errorMessage = uiText("無法更新開機常駐設定：{0}", error.localizedDescription)
        }
    }

    func evaluateFirstInstallWelcomeOnInteractiveOpen() {
        refreshEnvironment()
        if !workflow.hasCompletedOnboarding {
            isShowingOnboardingSheet = true
        }
    }

    func dismissFirstInstallWelcome(remember: Bool = true) {
        isShowingFirstInstallWelcome = false
        isShowingOnboardingSheet = false
        if remember {
            workflow.markOnboardingCompleted(true)
        }
    }

    func savePendingPermissionState(autoStartRecording: Bool) {
        let ud = UserDefaults.standard
        ud.set(Date().timeIntervalSince1970, forKey: Self.pendingAutoRecordTimestampKey)
        ud.set(meetingTitle, forKey: Self.pendingAutoRecordTitleKey)
        ud.set(sourceState.activeSource.rawValue, forKey: Self.pendingAutoRecordSourceKey)
        ud.set(autoStartRecording, forKey: Self.pendingAutoStartFlagKey)
    }

    func clearPendingPermissionState() {
        let ud = UserDefaults.standard
        ud.removeObject(forKey: Self.pendingAutoRecordTimestampKey)
        ud.removeObject(forKey: Self.pendingAutoRecordTitleKey)
        ud.removeObject(forKey: Self.pendingAutoRecordSourceKey)
        ud.removeObject(forKey: Self.pendingAutoStartFlagKey)
    }

    func consumePendingPermissionStateOnLaunch() -> (shouldOpenWindow: Bool, shouldStartRecording: Bool, didJustFinishPermissionSetup: Bool) {
        let ud = UserDefaults.standard
        let ts = ud.double(forKey: Self.pendingAutoRecordTimestampKey)
        guard ts > 0 else { return (false, false, false) }
        let age = Date().timeIntervalSince1970 - ts
        let autoStart = ud.bool(forKey: Self.pendingAutoStartFlagKey)
        guard age >= 0 && age <= 180 else {
            clearPendingPermissionState()
            return (false, false, false)
        }

        if let savedTitle = ud.string(forKey: Self.pendingAutoRecordTitleKey), !savedTitle.isEmpty {
            self.meetingTitle = savedTitle
        }
        if let savedSourceRaw = ud.string(forKey: Self.pendingAutoRecordSourceKey),
           let savedMode = AudioSourceMode(flexible: savedSourceRaw) {
            self.sourceState.switchSource(savedMode)
        }

        refreshEnvironment()
        let usingLoopback = (sourceState.activeSource == .internalSystem && !(sourceState.selectedLoopbackDeviceUID ?? "").isEmpty)
        clearPendingPermissionState()

        if autoStart {
            if permissions.isAuthorized(for: sourceState.activeSource, usingVirtualLoopback: usingLoopback) {
                statusMessage = uiText("✅ 系統權限已開通，已自動為您繼續錄音！")
                return (true, true, true)
            }
            if age <= 60 {
                return (true, false, false)
            }
            return (false, false, false)
        } else {
            statusMessage = uiText("✅ macOS 錄音權限已完成載入！隨時可點擊紅色按鈕開始錄音。")
            return (true, false, true)
        }
    }

    func startGuidedPermissionSetup(focus: PermissionSetupFocus, autoStartRecording: Bool = false) {
        dismissFirstInstallWelcome(remember: true)
        onClosePanelRequested?()
        errorMessage = nil
        savePendingPermissionState(autoStartRecording: autoStartRecording)
        statusMessage = autoStartRecording
            ? uiText("首次錄音需開啟系統權限 — 已自動在「系統設定」旁彈出浮動拖拉小幫手，開啟後將自動開始錄音。")
            : uiText("已自動開啟「系統設定」並在旁邊彈出浮動拖拉小幫手，可直接拖拉「Sonleaf.app」加入清單。")
        PermissionFloatingCompanionController.shared.present(
            viewModel: self,
            focus: focus,
            autoStartRecording: autoStartRecording
        )
    }

    func completePermissionOnboardingAndStart() {
        clearPendingPermissionState()
        Task { await startRecording() }
    }

    func relaunchForNewlyGrantedPermission(autoStartRecording: Bool = false) {
        savePendingPermissionState(autoStartRecording: autoStartRecording)
        statusMessage = uiText("已偵測到您開啟系統權限，請手動結束並重新開啟「Sonleaf 聲箋」以套用最新權限。")
    }

    private func beginRecordingSleepAssertion(includeDisplay: Bool = false) {
        if sleepActivityToken != nil { return }
        var opts: ProcessInfo.ActivityOptions = [.idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled]
        if includeDisplay {
            opts.insert(.idleDisplaySleepDisabled)
        }
        sleepActivityToken = ProcessInfo.processInfo.beginActivity(
            options: opts,
            reason: includeDisplay
                ? "Meeting Recorder active long-duration audio + screen recording"
                : "Meeting Recorder active long-duration audio recording"
        )
    }

    private func endRecordingSleepAssertion() {
        if let token = sleepActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivityToken = nil
        }
    }

    func startRecording() async {
        guard !isRecording, !isStartingRecording, !isFinalizingRecording else { return }
        isStartingRecording = true
        defer { isStartingRecording = false }
        errorMessage = nil
        refreshEnvironment()

        let wantScreenCapture = isScreenCaptureEnabled
        if wantScreenCapture {
            refreshScreenTargets()
        }
        let usingLoopback = (sourceState.activeSource == .internalSystem && !(sourceState.selectedLoopbackDeviceUID ?? "").isEmpty)
        let needsScreen = (sourceState.activeSource.includesInternal && !usingLoopback) || wantScreenCapture
        let needsMic = sourceState.activeSource.includesExternal || usingLoopback

        if needsMic && permissions.microphoneNotDetermined && (!needsScreen || permissions.screenCaptureAuthorized) {
            _ = await TCCPermissionSnapshot.requestMicrophoneWithSmartFallback(
                forceResetPrompt: false,
                openSettingsOnFallback: false
            )
            permissions = TCCPermissionSnapshot.current()
        }

        let audioAuthorized = permissions.isAuthorized(for: sourceState.activeSource, usingVirtualLoopback: usingLoopback)
        let screenCaptureReady = !wantScreenCapture || permissions.screenCaptureAuthorized
        if !audioAuthorized || !screenCaptureReady {
            let missingScreen = needsScreen && !permissions.screenCaptureAuthorized
            let missingMic = needsMic && !permissions.microphoneAuthorized
            let focus: PermissionSetupFocus
            if missingScreen && missingMic {
                focus = .all
            } else if missingScreen {
                focus = .screenCapture
            } else {
                focus = .microphone
            }
            startGuidedPermissionSetup(focus: focus, autoStartRecording: true)
            return
        }
        clearPendingPermissionState()

        let persistentStagingRoot = Self.persistentMacStagingDirectoryURL()
        try? FileManager.default.createDirectory(at: persistentStagingRoot, withIntermediateDirectories: true)

        // Pre-validate screen target before starting audio so privacy-locked mode never starts blind
        var screenSessionToStart: ScreenVideoCaptureSession? = nil
        if wantScreenCapture {
            let screenCfg = ScreenCaptureConfig(
                targetMode: screenCaptureTargetMode,
                preferredMeetingAppName: selectedAppName.isEmpty ? nil : selectedAppName,
                specificWindowID: selectedWindowID,
                specificDisplayID: selectedDisplayID,
                saveVideoFile: true,
                autoResetAfterRecording: autoResetScreenCaptureAfterRecording
            )
            let screenSession = ScreenVideoCaptureSession(
                config: screenCfg,
                stagingDirectory: persistentStagingRoot
            )
            do {
                try await screenSession.start { [weak self] progress in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.capturedSlidesCount = progress.capturedSlidesCount
                        self.activeScreenTargetLabel = progress.activeTargetLabel
                        if let warn = progress.warningMessage {
                            self.screenCaptureWarning = warn
                        }
                        if let jpeg = progress.latestSlidePreviewJPEG,
                           let img = NSImage(data: jpeg) {
                            self.latestSlidePreviewImage = img
                        }
                        self.onStatusAppearanceChanged?()
                    }
                }
                screenSessionToStart = screenSession
            } catch {
                self.errorMessage = error.localizedDescription
                self.statusMessage = uiText("無法啟動會議錄屏，請確認目標視窗或改選擷取範圍。")
                return
            }
        }

        let defaultDocsDir = workflow.audioStorageManager.defaultDocumentsDirectoryURL
        do {
            try FileManager.default.createDirectory(at: defaultDocsDir, withIntermediateDirectories: true)
        } catch {
            if let s = screenSessionToStart { _ = await s.stop() }
            errorMessage = uiText("無法建立本機錄音儲存資料夾：{0}", error.localizedDescription)
            return
        }

        let stagingURL = persistentStagingRoot
            .appendingPathComponent("mmp-live-\(UUID().uuidString).m4a", isDirectory: false)
        self.activeRecordingSource = sourceState.activeSource

        let encoding = AudioEncodingConfig(
            format: .m4a,
            bitrateBps: sourceState.bitrateBps,
            sampleRateHz: sourceState.sampleRateHz,
            channelCount: 1
        )

        // Refresh live audio devices immediately before recording so disconnected Bluetooth headsets
        // (e.g. AirPods) automatically fall back to the active macOS default microphone instead of failing.
        inputDevices = AudioDeviceInventory.inputDevices()
        loopbackDevices = AudioDeviceInventory.virtualLoopbackDevices()
        let prunedDevices = sourceState.pruneDisconnectedDevices(
            availableInputs: inputDevices,
            availableLoopbacks: loopbackDevices
        )
        if prunedDevices.clearedInputName != nil || prunedDevices.clearedLoopbackName != nil {
            try? sourceState.save(to: stateURL)
        }

        let deviceQuery: String?
        switch sourceState.activeSource {
        case .internalSystem:
            deviceQuery = sourceState.selectedLoopbackDeviceUID
        case .externalMic, .combined:
            deviceQuery = sourceState.selectedInputDeviceUID
        }

        let startDateNow = Date()
        let draft = liveLanguage != "off" ? LiveMinutesDraft(title: effectiveMeetingTitle) : nil
        let session = AudioCaptureCoordinator.makeLiveSession(
            source: sourceState.activeSource,
            outputURL: stagingURL,
            encoding: encoding,
            deviceQuery: deviceQuery,
            sessionStagingRootURL: persistentStagingRoot,
            sessionTitle: effectiveMeetingTitle,
            sessionMeetingApp: selectedAppName.isEmpty ? nil : selectedAppName,
            sessionStartedAt: startDateNow,
            preview: draft?.audio
        )

        do {
            try await session.start { [weak self] rms in
                DispatchQueue.main.async {
                    guard let self else { return }
                    // Smooth meter decay + responsive attack
                    let smoothed = rms > self.rmsLevel ? rms : (self.rmsLevel * 0.72 + rms * 0.28)
                    let clamped = min(max(smoothed * 2.5, 0), 1.0)
                    self.rmsLevel = clamped
                    var bars = self.waveformHistory
                    if !bars.isEmpty {
                        bars.removeFirst()
                    }
                    bars.append(max(0.08, clamped))
                    self.waveformHistory = bars
                }
            }
            let startDate = Date()
            self.activeSession = session
            self.requestedDraftID = nil
            self.liveDraft = draft
            draft?.start(locale: liveLanguage)
            self.activeScreenSession = screenSessionToStart
            self.isScreenCaptureActive = (screenSessionToStart != nil)
            self.capturedSlidesCount = 0
            self.latestSlidePreviewImage = nil
            self.screenCaptureWarning = nil
            self.isRecording = true
            self.beginRecordingSleepAssertion(includeDisplay: screenSessionToStart != nil)
            self.recordingStartDate = startDate
            self.elapsedSeconds = 0
            self.lastSavedURL = nil
            let fallbackNotice: String
            if let disconnectedMic = prunedDevices.clearedInputName, sourceState.activeSource.includesExternal {
                fallbackNotice = uiText("（原麥克風「{0}」未連線，已自動切換為系統預設麥克風）", disconnectedMic)
            } else if let disconnectedLoopback = prunedDevices.clearedLoopbackName, sourceState.activeSource == .internalSystem {
                fallbackNotice = uiText("（原虛擬音訊「{0}」未連線，已自動切換為 ScreenCaptureKit）", disconnectedLoopback)
            } else {
                fallbackNotice = ""
            }
            self.statusMessage = screenSessionToStart != nil
                ? uiText("錄音＋錄屏中（{0} · {1}）{2}", sourceState.activeSource.shortLabel, screenCaptureTargetMode.shortLabel, fallbackNotice)
                : uiText("錄音中（{0}）{1} — 可隨時輸入或修改會議主題", sourceState.activeSource.shortLabel, fallbackNotice)
            self.onRecordingStateChanged?(true)
            self.permissions = TCCPermissionSnapshot.current()
            startElapsedTimer()
        } catch {
            if let s = screenSessionToStart { _ = await s.stop() }
            try? FileManager.default.removeItem(at: stagingURL)
            self.activeScreenSession = nil
            self.isScreenCaptureActive = false
            self.isRecording = false
            self.endRecordingSleepAssertion()
            self.recordingStartDate = nil
            self.rmsLevel = 0
            self.onRecordingStateChanged?(false)
            self.permissions = TCCPermissionSnapshot.current()
            self.errorMessage = error.localizedDescription
            self.statusMessage = uiText("無法啟動錄音，請檢查音源或權限設定。")
        }
    }

    func stopRecording(showDraft: Bool = true) async {
        guard isRecording, !isFinalizingRecording, let session = activeSession else { return }
        let recordDate = self.recordingStartDate ?? Date()
        let finalTitle = self.effectiveMeetingTitle
        let finalApp = self.selectedAppName
        let finalSource = self.activeRecordingSource
        let screenSession = self.activeScreenSession

        isFinalizingRecording = true
        let draft = liveDraft
        draft?.stop(title: finalTitle)
        stopElapsedTimer()
        isRecording = false
        activeSession = nil
        activeScreenSession = nil
        isScreenCaptureActive = false
        recordingStartDate = nil
        rmsLevel = 0
        waveformHistory = Array(repeating: 0.08, count: 28)
        if autoResetScreenCaptureAfterRecording {
            // Auto-reset screen capture switch to OFF after each meeting to prevent accidental screen recording
            isScreenCaptureEnabled = false
        }
        onRecordingStateChanged?(false)
        statusMessage = screenSession != nil
            ? uiText("正在封裝音訊、合併錄屏影片 (.mp4) 與歸檔換頁截圖…")
            : uiText("正在封裝 48 kbps AAC 音訊檔並快速歸檔…")

        defer {
            endRecordingSleepAssertion()
            isFinalizingRecording = false
            onStatusAppearanceChanged?()
        }

        if showDraft, let draft {
            requestedDraftID = draft.id
            Task { @MainActor [weak self] in self?.onOpenMainWindowRequested?() }
        }
        let screenStop = Task { await screenSession?.stop() }
        do {
            let result = try await session.stop()
            let screenResult = await screenStop.value
            let stagingURL = URL(fileURLWithPath: result.outputPath)
            let archived = try await workflow.saveRecordedAudioWithOptionalScreen(
                from: stagingURL,
                screenResult: screenResult,
                title: finalTitle,
                source: finalSource,
                date: recordDate
            )
            let saved = archived.audio
            let archivedScreen = archived.screen

            if let draft {
                forgetDraft(for: saved.finalURL)
                draft.associate(with: saved.finalURL)
                recentDrafts.insert(draft, at: 0)
                if recentDrafts.count > 5 { recentDrafts.removeLast().cancel() }
            }
            self.lastSavedURL = saved.finalURL
            // Reset manual topic & app override after saving so the next recording starts clean immediately
            self.meetingTitle = ""
            self.isManualAppSelection = false
            self.refreshEnvironment()
            self.refreshLibrary()

            if let fallbackWarning = saved.warningMessage {
                self.errorMessage = fallbackWarning
            }

            let sizeMB = Double(result.fileSizeBytes) / 1_000_000.0
            let hktDate = RecordingOutputNaming.hktIsoDateString(from: recordDate)
            let hktTime = RecordingOutputNaming.hktColonTimeString(from: recordDate)
            if let screenResult,
               (screenResult.videoStagingPath != nil && archivedScreen?.videoURL == nil)
                || (screenResult.capturedFrameCount > 0 && archivedScreen?.manifestURL == nil) {
                self.errorMessage = uiText("音訊已儲存，部分錄屏或截圖未能歸檔。請檢查儲存空間及暫存區。")
                self.statusMessage = uiText("音訊已歸檔，畫面資料未完整儲存。")
            } else if let archivedScreen {
                let videoMB = Double(archivedScreen.videoSizeBytes) / 1_000_000.0
                self.statusMessage = String(
                    format: uiText("已歸檔（音訊 %.2f MB · 錄屏 %.1f MB · %d 張畫面），已排入背景分析 Brief 與紀要 — 錄屏開關已自動重設為關閉。"),
                    sizeMB,
                    videoMB,
                    archivedScreen.capturedFrameCount
                )
            } else {
                self.statusMessage = String(
                    format: uiText("已歸檔（%.1f 秒 · %.2f MB），已排入背景整理中 — 現在即可開始下一場錄音。"),
                    result.durationSeconds,
                    sizeMB
                )
            }
            enqueueNativeWorkflow(
                for: saved.finalURL,
                source: finalSource,
                title: finalTitle,
                meetingApp: finalApp.isEmpty ? nil : finalApp,
                date: hktDate,
                time: hktTime,
                slidesManifestURL: archivedScreen?.manifestURL,
                screenVideoURL: archivedScreen?.videoURL
            )
        } catch {
            draft?.audio.finish()
            _ = await screenStop.value
            self.errorMessage = uiText("停止錄音失敗：{0}", error.localizedDescription)
            self.statusMessage = uiText("錄音未正常儲存。")
        }
    }

    private func enqueueNativeWorkflow(
        for fileURL: URL,
        source: AudioSourceMode,
        title: String,
        meetingApp: String?,
        date: String,
        time: String,
        slidesManifestURL: URL? = nil,
        screenVideoURL: URL? = nil,
        force: Bool = false
    ) {
        guard force || workflow.automaticProcessing else {
            lastPipelineSummary = uiText("錄音已儲存。選擇錄音後可手動產生紀要。")
            if !isRecording { statusMessage = uiText("已儲存錄音，未啟動自動處理。") }
            return
        }
        guard workflow.hasConfiguredAIReady else {
            lastPipelineSummary = uiText("錄音已安全儲存，請先於「使用指南」或「設定 → AI 與模型」設定 API 金鑰，即可轉錄及產生紀要。")
            if !isRecording {
                statusMessage = uiText("錄音已儲存（尚未設定 AI 金鑰），現在即可開始下一場錄音。")
            }
            return
        }

        let job = QueuedWorkflowJob(
            fileURL: fileURL,
            source: source,
            title: title,
            meetingApp: meetingApp,
            date: date,
            time: time,
            slidesManifestURL: slidesManifestURL,
            screenVideoURL: screenVideoURL,
            force: force
        )
        pendingWorkflowQueue.append(job)
        pendingPipelineCount = pendingWorkflowQueue.count + (activePipelineTitle == nil ? 0 : 1)
        isProcessingPipeline = true
        onStatusAppearanceChanged?()

        if workflowWorkerTask == nil {
            workflowWorkerTask = Task { @MainActor [weak self] in
                await self?.drainWorkflowQueue()
            }
        }
    }

    private func drainWorkflowQueue() async {
        defer {
            workflowWorkerTask = nil
            activePipelineTitle = nil
            pendingPipelineCount = 0
            isProcessingPipeline = false
            onStatusAppearanceChanged?()
        }

        while !pendingWorkflowQueue.isEmpty {
            let job = pendingWorkflowQueue.removeFirst()
            lastPipelineSummary = nil
            activePipelineTitle = job.title
            pendingPipelineCount = pendingWorkflowQueue.count + 1
            isProcessingPipeline = true
            onStatusAppearanceChanged?()

            do {
                let result = try await workflow.processRecording(
                    audioFileURL: job.fileURL,
                    title: job.title,
                    date: job.date,
                    time: job.time,
                    meetingApp: job.meetingApp ?? "",
                    sourceTag: job.source.sourceTag
                )
                var mailComposeOpened: Bool? = nil
                if let emailResult = result.deliveryReport.result(for: .email),
                   emailResult.status == .composePrepared,
                   let payload = emailResult.composePayload {
                    let outcome = workflow.presentMailComposePayload(payload)
                    mailComposeOpened = outcome.opened
                }
                let summary = MacWorkflowController.summarizeReport(
                    result.deliveryReport,
                    mailComposeOpened: mailComposeOpened
                )
                let visualSuffix = result.minutes.visualBrief != nil ? uiText("（含畫面分析 Brief）") : ""
                lastPipelineSummary = "「\(job.title)」\(summary)\(visualSuffix)"
                if !isRecording {
                    if result.deliveryReport.allEnabledSucceeded {
                        statusMessage = uiText("已完成「{0}」語音轉錄、中英文雙語紀要{1}與多目的地傳送！", job.title, visualSuffix)
                    } else {
                        statusMessage = uiText("已完成「{0}」會議紀要整理{1}，部分傳送目的地需要檢視。", job.title, visualSuffix)
                    }
                }
                refreshLibrary()
            } catch {
                errorMessage = "「\(job.title)」\(error.localizedDescription)"
                if !isRecording {
                    statusMessage = uiText("錄音檔已安全儲存，但「{0}」自動轉錄或紀要傳送未完成。", job.title)
                }
            }
        }
    }

    func openMeetingMinutesFolder() {
        workflow.openActiveStorageFolderInFinder(selecting: lastSavedURL)
    }

    private func isSafeHTTPSWebURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && !(url.host ?? "").isEmpty
    }

    func openNotionMeetingsHub() {
        let configuredDB = workflow.deliverySettings.notion.databaseId
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
        if !configuredDB.isEmpty,
           let url = URL(string: "https://www.notion.so/\(configuredDB)"),
           isSafeHTTPSWebURL(url) {
            NSWorkspace.shared.open(url)
            return
        }
        if let firstSynced = recordings.first(where: {
            if let u = $0.notionPageURL { return isSafeHTTPSWebURL(u) }
            return false
        })?.notionPageURL {
            NSWorkspace.shared.open(firstSynced)
            return
        }
        if let url = URL(string: "https://www.notion.so") {
            NSWorkspace.shared.open(url)
        }
    }

    func openNotionPage(for item: ArchivedRecordingItem? = nil) {
        if let item, let directURL = item.notionPageURL, isSafeHTTPSWebURL(directURL) {
            NSWorkspace.shared.open(directURL)
            return
        }
        if let item,
           let urlStr = workflow.workflowRecordsByFileName[item.fileName]?.notionExternalURL,
           let url = URL(string: urlStr),
           isSafeHTTPSWebURL(url) {
            NSWorkspace.shared.open(url)
            return
        }
        openNotionMeetingsHub()
    }

    // MARK: - 30-Day Soft-Delete Trash

    @discardableResult
    func moveToTrash(_ item: ArchivedRecordingItem) -> Bool {
        errorMessage = nil
        do {
            _ = try workflow.moveRecordingToTrash(item)
            forgetDraft(for: item.fileURL)
            statusMessage = uiText("已將「{0}」移至垃圾桶（30 天內可還原，逾期自動永久刪除）。", item.title)
            refreshLibrary()
            return true
        } catch {
            errorMessage = uiText("移至垃圾桶失敗：{0}", error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func restoreFromTrash(_ trashed: TrashedRecordingItem) -> URL? {
        errorMessage = nil
        do {
            let restoredURL = try workflow.restoreTrashedRecording(trashed)
            statusMessage = uiText("已將「{0}」從垃圾桶還原至原始歸檔資料夾。", trashed.title)
            refreshLibrary()
            return restoredURL
        } catch {
            errorMessage = uiText("還原錄音失敗：{0}", error.localizedDescription)
            refreshLibrary()
            return nil
        }
    }

    func permanentlyDelete(_ trashed: TrashedRecordingItem) {
        errorMessage = nil
        do {
            try workflow.permanentlyDeleteTrashedRecording(trashed)
            statusMessage = uiText("已永久刪除「{0}」。", trashed.title)
            refreshLibrary()
        } catch {
            errorMessage = uiText("永久刪除失敗：{0}", error.localizedDescription)
        }
    }

    func emptyTrash() {
        errorMessage = nil
        do {
            let count = try workflow.emptyTrash()
            statusMessage = count > 0 ? uiText("已永久清空垃圾桶中的 {0} 筆錄音。", count) : uiText("垃圾桶目前沒有錄音。")
            refreshLibrary()
        } catch {
            errorMessage = uiText("清空垃圾桶失敗：{0}", error.localizedDescription)
        }
    }

    func retryDelivery(for item: ArchivedRecordingItem) async {
        guard !isProcessingPipeline else { return }
        errorMessage = nil
        isProcessingPipeline = true
        onStatusAppearanceChanged?()
        defer {
            isProcessingPipeline = false
            onStatusAppearanceChanged?()
        }
        do {
            let report = try await workflow.retryDelivery(for: item)
            var mailComposeOpened: Bool? = nil
            if let emailResult = report.result(for: .email),
               emailResult.status == .composePrepared,
               let payload = emailResult.composePayload {
                let outcome = workflow.presentMailComposePayload(payload)
                mailComposeOpened = outcome.opened
            }
            lastPipelineSummary = MacWorkflowController.summarizeReport(
                report,
                mailComposeOpened: mailComposeOpened
            )
            statusMessage = report.allEnabledSucceeded ? uiText("已重新傳送完成！") : uiText("重新傳送已完成，部分項目請確認設定。")
            refreshLibrary()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func composeAppleMail(for item: ArchivedRecordingItem) {
        errorMessage = nil
        do {
            let msg = try workflow.presentAppleMailCompose(for: item)
            lastPipelineSummary = msg
            statusMessage = msg
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // The Drive watcher can win the ingest race. Observe its result without starting a second job.
    private func observeBackgroundMinutes(for url: URL) {
        let name = url.lastPathComponent
        guard pendingBackgroundFiles.insert(name).inserted else { return }
        Task { @MainActor [weak self] in
            defer { self?.pendingBackgroundFiles.remove(name) }
            for _ in 0..<120 {
                try? await Task.sleep(for: .seconds(10))
                guard let self, !Task.isCancelled else { return }
                let fresh: [ArchivedRecordingItem] = await withCheckedContinuation { continuation in
                    self.refreshLibrary { continuation.resume(returning: $0) }
                }
                guard let item = fresh.first(where: { $0.fileName == name }) else { continue }
                if item.notionSyncStatus == "minutes_pending" {
                    self.errorMessage = "「\(item.title)」逐字稿已儲存，紀要尚未完成。可按「重新整理」從逐字稿重試。"
                    return
                }
                if item.localMinutesMarkdownURL != nil {
                    self.lastPipelineSummary = "「\(item.title)」\(item.timeString ?? "") 的紀要已可閱讀。"
                    if !self.isRecording { self.statusMessage = self.lastPipelineSummary ?? "" }
                    return
                }
            }
            self?.errorMessage = "尚未確認紀要完成，請重新掃描錄音清單。"
        }
    }

    func refreshLibrary(onLoaded: (([ArchivedRecordingItem]) -> Void)? = nil) {
        let storageSnapshot = workflow.audioStorageManager
        let deliverySnapshot = workflow.deliverySettings
        let recordsSnapshot = workflow.workflowRecordsByFileName
        let resolver = DefaultBookmarkResolver()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fastItems = MacWorkflowController.scanLibrarySnapshot(
                storageManager: storageSnapshot,
                deliverySettings: deliverySnapshot,
                recordsByFileName: recordsSnapshot,
                bookmarkResolver: resolver,
                includeExternalVaults: false
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.recordings.isEmpty || self.recordings.count != fastItems.count {
                    self.recordings = fastItems
                }
            }
            let enriched = MacWorkflowController.scanLibrarySnapshot(
                storageManager: storageSnapshot,
                deliverySettings: deliverySnapshot,
                recordsByFileName: recordsSnapshot,
                bookmarkResolver: resolver,
                includeExternalVaults: true
            )
            let trashed = MacWorkflowController.listTrashedSnapshot(storageManager: storageSnapshot)
            DispatchQueue.main.async { [weak self] in
                self?.recordings = enriched
                self?.trashedRecordings = trashed
                onLoaded?(enriched)
            }
        }
    }

    func reprocessRecording(_ item: ArchivedRecordingItem) async {
        guard !isBusy(item) else { return }
        errorMessage = nil
        lastPipelineSummary = nil
        if !isRecording {
            statusMessage = uiText("已將「{0}」加入背景重新整理佇列…", item.title)
        }
        let mode = AudioSourceMode(flexible: item.sourceTag) ?? .internalSystem
        enqueueNativeWorkflow(
            for: item.fileURL,
            source: mode,
            title: item.title,
            meetingApp: nil,
            date: item.dateString,
            time: item.timeString ?? RecordingOutputNaming.hktColonTimeString(from: item.modifiedAt),
            slidesManifestURL: item.slidesManifestURL,
            screenVideoURL: item.screenVideoURL,
            force: true
        )
    }

    func ingestExternalFile(_ url: URL) async {
        errorMessage = nil
        let fallbackTitle = url.deletingPathExtension().lastPathComponent
        let chosenTitle = meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallbackTitle : meetingTitle
        let now = Date()
        if !isRecording {
            statusMessage = uiText("正在匯入「{0}」…", url.lastPathComponent)
        }
        do {
            let saved = try workflow.stageAndImportExternalAudio(
                from: url,
                title: chosenTitle,
                source: .externalMic,
                date: now
            )
            self.lastSavedURL = saved.finalURL
            self.refreshLibrary()
            if let fallbackWarning = saved.warningMessage {
                self.errorMessage = fallbackWarning
            }
            enqueueNativeWorkflow(
                for: saved.finalURL,
                source: .externalMic,
                title: chosenTitle,
                meetingApp: nil,
                date: RecordingOutputNaming.hktIsoDateString(from: now),
                time: RecordingOutputNaming.hktColonTimeString(from: now)
            )
        } catch {
            self.errorMessage = uiText("匯入音訊檔案失敗：{0}", error.localizedDescription)
            if !isRecording {
                self.statusMessage = uiText("無法匯入所選音訊檔案。")
            }
        }
    }

    private func persistState() {
        try? sourceState.save(to: stateURL)
    }

    private func startElapsedTimer() {
        stopElapsedTimer()
        lastDisplayedElapsedSecond = -1
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.recordingStartDate else { return }
                self.elapsedSeconds = Date().timeIntervalSince(start)
                let currentSecond = Int(self.elapsedSeconds)
                if currentSecond != self.lastDisplayedElapsedSecond {
                    self.lastDisplayedElapsedSecond = currentSecond
                    self.onStatusAppearanceChanged?()
                }
            }
        }
    }

    private func stopElapsedTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
    }

    private func startBackgroundRefreshTimer() {
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isRecording {
                    self.refreshActiveAudioAppDuringRecording()
                } else {
                    self.refreshEnvironment()
                    if Date().timeIntervalSince(self.lastTrashAutoPurgeAt) >= 6 * 3600 {
                        self.lastTrashAutoPurgeAt = Date()
                        self.refreshLibrary()
                    }
                }
            }
        }
    }

    var formattedElapsed: String {
        let total = Int(elapsedSeconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

struct RecorderControlPanelView: View {
    @ObservedObject var viewModel: RecorderViewModel
    @FocusState private var isTopicFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack {
                Image(systemName: viewModel.isRecording ? "record.circle.fill" : "waveform.circle.fill")
                    .font(.title2)
                    .foregroundStyle(viewModel.isRecording ? Color.red : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(uiText("Mac 會議錄音器"))
                        .font(.headline)
                    Text(uiText("自動偵測發聲 App · Teams · Zoom · 瀏覽器等"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: { viewModel.onOpenMainWindowRequested?() }) {
                    Image(systemName: "macwindow")
                }
                .buttonStyle(.borderless)
                .help(uiText("開啟「Sonleaf 聲箋」完整主視窗（錄音庫 · 播放器 · 逐字稿）"))

                Button(action: { viewModel.refreshEnvironment() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(uiText("重新偵測裝置與會議軟體"))

                Button(action: { viewModel.onClosePanelRequested?() }) {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .help(uiText("收起控制面板（背景保持待命／繼續錄音）"))
            }

            Divider()

            // Active Audio Source Banner (Mandatory R1 requirement)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(uiText("目前錄音音源"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(viewModel.sourceState.activeSource.sourceTag.uppercased())
                        .font(.caption2.monospaced().weight(.bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Text(viewModel.sourceState.activeSource.displayName)
                    .font(.subheadline.weight(.semibold))
                Text(viewModel.sourceState.activeSource.descriptionText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            // 3-Way Source Toggle
            VStack(alignment: .leading, spacing: 6) {
                Text(uiText("切換錄音音源"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Picker(uiText("錄音音源"), selection: Binding(
                    get: { viewModel.sourceState.activeSource },
                    set: { viewModel.switchSource($0) }
                )) {
                    Text(uiText("電腦裡面的聲音")).tag(AudioSourceMode.internalSystem)
                    Text(uiText("外面的聲音")).tag(AudioSourceMode.externalMic)
                    Text(uiText("電腦 + 麥克風")).tag(AudioSourceMode.combined)
                }
                .pickerStyle(.segmented)
                .disabled(viewModel.isRecording)
            }

            // Device Dropdown
            VStack(alignment: .leading, spacing: 6) {
                if viewModel.sourceState.activeSource == .internalSystem {
                    Text(uiText("系統音源擷取方式"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker(uiText("系統音訊裝置"), selection: Binding(
                        get: { viewModel.sourceState.selectedLoopbackDeviceUID ?? "__sck__" },
                        set: { viewModel.selectLoopbackDevice(uid: $0 == "__sck__" ? nil : $0) }
                    )) {
                        Text(uiText("ScreenCaptureKit 內建擷取（推薦）")).tag("__sck__")
                        ForEach(viewModel.loopbackDevices) { dev in
                            Text(uiText("虛擬迴路：{0}", dev.name)).tag(dev.uid)
                        }
                    }
                    .labelsHidden()
                    .disabled(viewModel.isRecording)
                } else {
                    Text(uiText("麥克風輸入裝置"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker(uiText("麥克風裝置"), selection: Binding(
                        get: { viewModel.sourceState.selectedInputDeviceUID ?? "__default__" },
                        set: { viewModel.selectInputDevice(uid: $0 == "__default__" ? nil : $0) }
                    )) {
                        Text(uiText("系統預設麥克風")).tag("__default__")
                        ForEach(viewModel.inputDevices) { dev in
                            Text(dev.name).tag(dev.uid)
                        }
                    }
                    .labelsHidden()
                    .disabled(viewModel.isRecording)
                }
            }

            // Meeting Topic & Auto Date/Time Archive Preview
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(uiText("會議主題（可手打自訂）"), systemImage: "square.and.pencil")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Menu {
                        Button {
                            viewModel.resetAppDetectionToAuto()
                        } label: {
                            HStack {
                                Text(uiText("自動偵測（依即時發聲與會議視窗）"))
                                if !viewModel.isManualAppSelection {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        Button {
                            viewModel.selectSourceAppManually(nil)
                        } label: {
                            HStack {
                                Text(uiText("不標記來源 App（使用「會議錄音」）"))
                                if viewModel.isManualAppSelection && viewModel.selectedAppName.isEmpty {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }

                        let activeAudioApps = viewModel.selectableApps.filter { $0.isActiveAudio }
                        if !activeAudioApps.isEmpty {
                            Divider()
                            Section(uiText("正在發聲／通話中")) {
                                ForEach(activeAudioApps) { app in
                                    Button {
                                        viewModel.selectSourceAppManually(app.canonicalName)
                                    } label: {
                                        Text("\(app.canonicalName)（\(app.signal.badgePrefix)）")
                                    }
                                }
                            }
                        }

                        let otherApps = viewModel.selectableApps.filter { !$0.isActiveAudio }
                        if !otherApps.isEmpty {
                            Divider()
                            Section(uiText("目前開啟中的 App")) {
                                ForEach(otherApps) { app in
                                    Button {
                                        viewModel.selectSourceAppManually(app.canonicalName)
                                    } label: {
                                        Text(app.canonicalName)
                                    }
                                }
                            }
                        }
                    } label: {
                        Label(viewModel.activeAppBadgeText, systemImage: viewModel.activeAppSymbolName)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((viewModel.selectedAppName.isEmpty ? Color.secondary : (viewModel.isActiveAudioAppDetected ? Color.green : Color.accentColor)).opacity(0.15))
                            .foregroundStyle(viewModel.selectedAppName.isEmpty ? Color.secondary : (viewModel.isActiveAudioAppDetected ? Color.green : Color.accentColor))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(uiText("點擊可檢視目前正在發聲的 App 或手動指定錄音來源 App"))
                    if !viewModel.meetingTitle.isEmpty {
                        Button(action: { viewModel.meetingTitle = "" }) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(uiText("清除會議主題"))
                    }
                }

                TextField(
                    uiText("輸入會議主題（選填）"),
                    text: $viewModel.meetingTitle
                )
                .textFieldStyle(.roundedBorder)
                .focused($isTopicFieldFocused)

                if viewModel.isRecording {
                    Text(uiText("錄音期間可隨時修改主題，停止時將以此主題與開始時間自動歸檔。"))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Label(uiText("自動日期時間：{0}", viewModel.formattedArchiveDateTime), systemImage: "calendar.badge.clock")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(uiText("自動歸檔：{0}/{1}", viewModel.archiveStorageDisplayName, viewModel.archiveRelativePathPreview))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            // Optional Screen Recording + Visual Brief Toggle Card (Default OFF to prevent accidental capture)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { viewModel.isScreenCaptureEnabled },
                        set: { enabled in
                            viewModel.isScreenCaptureEnabled = enabled
                            if enabled {
                                viewModel.refreshScreenTargets()
                            }
                        }
                    )) {
                        Label(uiText("同時錄製會議畫面並分析 Brief"), systemImage: viewModel.isScreenCaptureEnabled ? "rectangle.inset.filled.and.person.filled" : "rectangle.on.rectangle.slash")
                            .font(.caption.weight(.semibold))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(viewModel.isRecording || viewModel.isFinalizingRecording)

                    Spacer()
                    if viewModel.isScreenCaptureActive {
                        Text(uiText("錄屏中 · {0} 張", viewModel.capturedSlidesCount))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.indigo.opacity(0.18))
                            .foregroundStyle(.indigo)
                            .clipShape(Capsule())
                    } else if !viewModel.isScreenCaptureEnabled {
                        Text(uiText("預設關閉"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if viewModel.isScreenCaptureEnabled || viewModel.isScreenCaptureActive {
                    HStack(spacing: 6) {
                        Picker(uiText("擷取範圍"), selection: Binding(
                            get: { viewModel.screenCaptureTargetMode },
                            set: { viewModel.setScreenCaptureTargetMode($0) }
                        )) {
                            ForEach(ScreenCaptureTargetMode.allCases) { mode in
                                Text(mode.shortLabel).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .disabled(viewModel.isRecording)

                        Button {
                            viewModel.refreshScreenTargets()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .disabled(viewModel.isRecording)
                        .help(uiText("重新掃描目前開啟的視窗與顯示器"))
                    }

                    if viewModel.screenCaptureTargetMode == .specificWindow {
                        Picker(uiText("指定視窗"), selection: Binding(
                            get: { viewModel.selectedWindowID ?? 0 },
                            set: { viewModel.selectedWindowID = $0 == 0 ? nil : $0 }
                        )) {
                            if viewModel.availableWindows.isEmpty {
                                Text(uiText("找不到可用視窗，請點擊重新整理")).tag(UInt32(0))
                            } else {
                                ForEach(viewModel.availableWindows) { win in
                                    Text(win.displayLabel).tag(win.windowID)
                                }
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .disabled(viewModel.isRecording)
                    } else if viewModel.screenCaptureTargetMode == .entireDisplay && viewModel.availableDisplays.count > 1 {
                        Picker(uiText("指定顯示器"), selection: Binding(
                            get: { viewModel.selectedDisplayID ?? 0 },
                            set: { viewModel.selectedDisplayID = $0 == 0 ? nil : $0 }
                        )) {
                            ForEach(viewModel.availableDisplays) { disp in
                                Text(disp.label).tag(disp.displayID)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .disabled(viewModel.isRecording)
                    }

                    Text(viewModel.isScreenCaptureActive
                         ? uiText("正在錄屏：{0}（已自動擷取 {1} 張換頁畫面）", viewModel.activeScreenTargetLabel, viewModel.capturedSlidesCount)
                         : uiText("{0} · 錄完自動彈回關閉", viewModel.screenCapturePreviewSummary))
                        .font(.caption2)
                        .foregroundStyle(viewModel.screenCaptureTargetMode == .autoMeetingWindow && viewModel.detectedAutoMeetingWindow == nil && !viewModel.isScreenCaptureActive ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .background(viewModel.isScreenCaptureEnabled || viewModel.isScreenCaptureActive ? Color.indigo.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder((viewModel.isScreenCaptureEnabled || viewModel.isScreenCaptureActive) ? Color.indigo.opacity(0.32) : Color.clear, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))

            // Live RMS Level Meter
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(uiText("即時音量電平"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(viewModel.isRecording ? viewModel.formattedElapsed : "48 kbps AAC (.m4a)")
                        .font(.caption.monospaced())
                        .foregroundStyle(viewModel.isRecording ? .red : .secondary)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.2))
                        RoundedRectangle(cornerRadius: 4)
                            .fill(viewModel.rmsLevel > 0.75 ? Color.orange : Color.green)
                            .frame(width: max(4, geo.size.width * CGFloat(viewModel.rmsLevel)))
                            .animation(.linear(duration: 0.08), value: viewModel.rmsLevel)
                    }
                }
                .frame(height: 8)
            }

            LiveLanguagePicker(viewModel: viewModel)

            // Record / Stop Action Button
            HStack(spacing: 8) {
                Button(action: { viewModel.toggleRecording() }) {
                    HStack {
                        Image(systemName: viewModel.isRecording ? "stop.fill" : "record.circle")
                        Text(viewModel.isRecording
                             ? (viewModel.isScreenCaptureActive ? uiText("停止錄音與錄屏並分析 Brief") : uiText("停止錄音並產出會議紀要"))
                             : (viewModel.isFinalizingRecording ? uiText("正在儲存音檔…") : (viewModel.isScreenCaptureEnabled ? uiText("開始錄音＋錄屏並儲存") : uiText("開始錄音並儲存"))))
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(viewModel.isRecording ? .red : .accentColor)
                .disabled(viewModel.isStartingRecording || viewModel.isFinalizingRecording)

                Button(action: { viewModel.openMeetingMinutesFolder() }) {
                    Image(systemName: "folder")
                        .padding(.vertical, 6)
                }
                .help(uiText("開啟錄音儲存資料夾"))
            }

            // Permissions Row
            VStack(alignment: .leading, spacing: 4) {
                Text(uiText("系統權限狀態（點擊自動彈出拖拉小幫手）"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button(action: { viewModel.startGuidedPermissionSetup(focus: .microphone, autoStartRecording: false) }) {
                        Label(uiText("麥克風：{0}", viewModel.permissions.microphoneStatusLabel),
                              systemImage: viewModel.permissions.microphoneAuthorized ? "checkmark.circle.fill" : "exclamationmark.triangle")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .help(uiText("立即授權麥克風，或自動打開系統設定並彈出浮動拖拉小幫手"))

                    Button(action: { viewModel.startGuidedPermissionSetup(focus: .screenCapture, autoStartRecording: false) }) {
                        Label(uiText("螢幕/系統音訊：{0}", viewModel.permissions.screenCaptureStatusLabel),
                              systemImage: viewModel.permissions.screenCaptureAuthorized ? "checkmark.circle.fill" : "exclamationmark.triangle")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .help(uiText("自動打開「螢幕與系統音訊錄製」並在旁邊彈出浮動拖拉小幫手"))
                }
            }

            // Status / Output Feedback
            VStack(alignment: .leading, spacing: 4) {
                if viewModel.isProcessingPipeline {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        let currentLabel = viewModel.activePipelineTitle.map { "「\($0)」" } ?? ""
                        let countSuffix = viewModel.pendingPipelineCount > 1 ? uiText("（佇列共 {0} 筆）", viewModel.pendingPipelineCount) : ""
                        Text(uiText("背景整理{0}中{1} — 可直接開始下一場錄音", currentLabel, countSuffix))
                            .font(.caption)
                    }
                }
                Text(interfaceNotice(viewModel.statusMessage))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let summary = viewModel.lastPipelineSummary {
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(.green)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let err = viewModel.errorMessage {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .frame(width: 410)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                isTopicFieldFocused = true
            }
        }
        .onChange(of: viewModel.focusRequestToken) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                isTopicFieldFocused = true
            }
        }
    }
}

@main
@MainActor
final class MeetingRecorderAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var floatingPanel: NSPanel?
    private var mainWindow: NSWindow?
    private var viewModel: RecorderViewModel?
    private var didEvaluateFirstInstallWelcome = false

    static func main() {
        if CommandLine.arguments.contains("--check-live-permission") {
            // Read-only preflight. Never request permission from an unattended process.
            print(SFSpeechRecognizer.authorizationStatus().rawValue)
            Foundation.exit(0)
        }
        if CommandLine.arguments.contains("--check-screen-permission") {
            let granted = CGPreflightScreenCaptureAccess()
            Foundation.exit(granted ? 0 : 1)
        }
        let silentLoginBoot = CommandLine.arguments.contains("--launched-at-login")
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            let myPID = ProcessInfo.processInfo.processIdentifier
            let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { $0.processIdentifier != myPID && !$0.isTerminated })
            if let existing {
                if !silentLoginBoot {
                    existing.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                }
                Foundation.exit(0)
            }
        }
        let app = NSApplication.shared
        let delegate = MeetingRecorderAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(silentLoginBoot ? .accessory : .regular)
        app.run()
    }

    @objc private func interfaceLanguageChanged(_ notification: Notification) {
        setupStandardAppMenu()
        mainWindow?.title = uiText("Sonleaf 聲箋")
        floatingPanel?.title = uiText("Mac 會議錄音器")
        if let vm = viewModel { updateStatusItemAppearance(viewModel: vm) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(self, selector: #selector(interfaceLanguageChanged(_:)),
                                               name: InterfacePreferences.didChange, object: nil)
        setupStandardAppMenu()

        let vm = RecorderViewModel()
        self.viewModel = vm

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = statusItem
        updateStatusItemAppearance(viewModel: vm)

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
        }

        vm.onRecordingStateChanged = { [weak self, weak vm] _ in
            guard let self, let vm else { return }
            self.updateStatusItemAppearance(viewModel: vm)
        }
        vm.onStatusAppearanceChanged = { [weak self, weak vm] in
            guard let self, let vm else { return }
            self.updateStatusItemAppearance(viewModel: vm)
        }
        vm.onClosePanelRequested = { [weak self] in
            self?.popover?.performClose(nil)
            self?.floatingPanel?.orderOut(nil)
        }
        vm.onOpenMainWindowRequested = { [weak self] in
            self?.showMainWindow()
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: RecorderControlPanelView(viewModel: vm).withInterfaceLocale())
        self.popover = popover

        let resume = vm.consumePendingPermissionStateOnLaunch()
        if resume.shouldOpenWindow {
            if resume.didJustFinishPermissionSetup {
                didEvaluateFirstInstallWelcome = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
                guard let self else { return }
                self.showMainWindow()
                if resume.shouldStartRecording {
                    Task { await vm.startRecording() }
                }
            }
        } else if !CommandLine.arguments.contains("--launched-at-login") {
            // Open full Apple-standard Main Window on manual launch from /Applications, Dock, Spotlight or Launchpad;
            // stay quietly ready in menu bar on background login LaunchAgent boot.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.showMainWindow()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep menu-bar quick recorder & background iPhone cloud watcher alive even when main window is closed
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let vm = viewModel else { return .terminateNow }
        if vm.isStartingRecording || vm.isFinalizingRecording {
            vm.statusMessage = uiText("錄音正在啟動或儲存中，請稍後再退出。")
            return .terminateCancel
        }
        guard vm.isRecording else { return .terminateNow }
        Task { @MainActor in
            await vm.stopRecording(showDraft: false)
            sender.reply(toApplicationShouldTerminate: vm.lastSavedURL != nil && !vm.isStartingRecording && !vm.isRecording && !vm.isFinalizingRecording)
        }
        return .terminateLater
    }

    @objc private func menuOpenMainWindow(_ sender: Any?) {
        showMainWindow()
    }

    @objc private func menuNewStudio(_ sender: Any?) {
        showMainWindow()
        NotificationCenter.default.post(name: .meetingRecorderShowStudio, object: nil)
    }

    @objc private func menuImportAudio(_ sender: Any?) {
        showMainWindow()
        NotificationCenter.default.post(name: .meetingRecorderOpenImportPanel, object: nil)
    }

    @objc private func menuOpenSettings(_ sender: Any?) {
        showMainWindow()
        NotificationCenter.default.post(name: .meetingRecorderOpenSettingsSheet, object: nil)
    }

    @objc private func menuOpenFirstInstallWelcome(_ sender: Any?) {
        showMainWindow()
        viewModel?.refreshEnvironment()
        viewModel?.isShowingOnboardingSheet = true
    }

    @objc private func menuOpenFloatingPermissionHelper(_ sender: Any?) {
        viewModel?.startGuidedPermissionSetup(focus: .all, autoStartRecording: false)
    }

    private func setupStandardAppMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: uiText("關於 Sonleaf 聲箋"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        let settingsItem = NSMenuItem(title: uiText("設定…"), action: #selector(menuOpenSettings(_:)), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        let welcomeItem = NSMenuItem(title: uiText("使用指南…"), action: #selector(menuOpenFirstInstallWelcome(_:)), keyEquivalent: "")
        welcomeItem.target = self
        appMenu.addItem(welcomeItem)
        let helperItem = NSMenuItem(title: uiText("開啟浮動拖拉加權限小幫手…"), action: #selector(menuOpenFloatingPermissionHelper(_:)), keyEquivalent: "")
        helperItem.target = self
        appMenu.addItem(helperItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: uiText("隱藏 Sonleaf 聲箋"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: uiText("結束 Sonleaf 聲箋"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File Menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: uiText("檔案"))
        let newRecItem = NSMenuItem(title: uiText("開啟錄音工作台"), action: #selector(menuNewStudio(_:)), keyEquivalent: "n")
        newRecItem.target = self
        fileMenu.addItem(newRecItem)
        let importItem = NSMenuItem(title: uiText("匯入音檔轉紀要…"), action: #selector(menuImportAudio(_:)), keyEquivalent: "o")
        importItem.target = self
        fileMenu.addItem(importItem)
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(withTitle: uiText("關閉視窗"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit Menu
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: uiText("編輯"))
        editMenu.addItem(withTitle: uiText("還原"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: uiText("重做"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: uiText("剪下"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: uiText("拷貝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: uiText("貼上"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: uiText("全選"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window Menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: uiText("視窗"))
        windowMenu.addItem(withTitle: uiText("縮小"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let showMainItem = NSMenuItem(title: uiText("會議錄音主視窗"), action: #selector(menuOpenMainWindow(_:)), keyEquivalent: "0")
        showMainItem.target = self
        windowMenu.addItem(showMainItem)
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    private func showMainWindow() {
        guard let vm = viewModel else { return }
        popover?.performClose(nil)
        floatingPanel?.orderOut(nil)
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        vm.refreshEnvironment()
        vm.refreshLibrary()

        let window: NSWindow
        if let existing = mainWindow {
            window = existing
        } else {
            let created = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1120, height: 700),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            created.title = uiText("Sonleaf 聲箋")
            created.toolbarStyle = .unified
            created.minSize = NSSize(width: 960, height: 600)
            created.isReleasedWhenClosed = false
            created.center()
            created.contentViewController = NSHostingController(rootView: MainWorkspaceView(viewModel: vm).withInterfaceLocale())
            self.mainWindow = created
            window = created
        }

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        if !didEvaluateFirstInstallWelcome {
            didEvaluateFirstInstallWelcome = true
            vm.evaluateFirstInstallWelcomeOnInteractiveOpen()
        }
    }

    private func updateStatusItemAppearance(viewModel vm: RecorderViewModel) {
        guard let button = statusItem?.button else { return }
        let source = vm.sourceState.activeSource
        let sourceChar = source.sourceTag == "internal" ? uiText("內") : source.sourceTag == "external" ? uiText("外") : uiText("雙")
        if vm.isRecording {
            let redConfig = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            let symbolName = vm.isScreenCaptureActive ? "record.circle.fill" : "record.circle.fill"
            if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: vm.isScreenCaptureActive ? uiText("錄音與錄屏中") : uiText("錄音中"))?
                .withSymbolConfiguration(redConfig) {
                symbol.isTemplate = false
                button.image = symbol
            }
            if vm.isScreenCaptureActive {
                button.title = uiText(" 錄音＋錄屏 {0} ({1}頁)", vm.formattedElapsed, vm.capturedSlidesCount)
            } else {
                button.title = uiText(" 錄音中 {0}", vm.formattedElapsed)
            }
        } else if vm.isFinalizingRecording {
            button.image = NSImage(systemSymbolName: "externaldrive.badge.checkmark", accessibilityDescription: uiText("正在儲存音檔"))
            button.title = uiText(" 儲存音檔…")
        } else if vm.isProcessingPipeline {
            button.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: uiText("可立即錄音，背景整理中"))
            let count = max(1, vm.pendingPipelineCount)
            button.title = uiText(" 錄音({0}) · 整理({1})", sourceChar, count)
        } else {
            button.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: uiText("Sonleaf 聲箋"))
            button.title = uiText(" 錄音({0})", sourceChar)
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if let panel = floatingPanel, panel.isVisible {
            panel.orderOut(sender)
            return
        }
        guard let popover else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else if statusItem?.button?.window == nil {
            showFloatingPanel()
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem?.button, let popover else { return }
        floatingPanel?.orderOut(nil)
        viewModel?.refreshEnvironment()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        viewModel?.requestTopicFocus()
    }

    private func showFloatingPanel() {
        guard let vm = viewModel else { return }
        popover?.performClose(nil)
        vm.refreshEnvironment()

        let panel: NSPanel
        if let existing = floatingPanel {
            panel = existing
        } else {
            let created = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 410, height: 580),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            created.title = uiText("Mac 會議錄音器")
            created.titleVisibility = .hidden
            created.titlebarAppearsTransparent = true
            created.isFloatingPanel = true
            created.level = .floating
            created.isReleasedWhenClosed = false
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            created.isMovableByWindowBackground = true
            let hosting = NSHostingController(rootView: RecorderControlPanelView(viewModel: vm).withInterfaceLocale())
            created.contentViewController = hosting
            self.floatingPanel = created
            panel = created
        }

        if let contentView = panel.contentViewController?.view {
            let fitting = contentView.fittingSize
            let targetWidth = max(410, fitting.width)
            let targetHeight = max(520, fitting.height)
            panel.setContentSize(NSSize(width: targetWidth, height: targetHeight))
        }

        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        if let screen {
            let vf = screen.visibleFrame
            let x = vf.maxX - panel.frame.width - 16
            let y = vf.maxY - panel.frame.height - 12
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        vm.requestTopicFocus()
    }
}

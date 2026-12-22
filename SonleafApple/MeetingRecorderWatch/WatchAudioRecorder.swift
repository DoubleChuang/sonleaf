import AVFoundation
import Foundation
import MeetingRecorderCore

/// Crash-safe Apple Watch audio recorder engineered for long meetings:
/// - Writes rolling 3-minute `.m4a` segments (~1.1 MB each) inside `WatchRecordings/Staging/`
///   so every sealed segment transfers rapidly and reliably over WatchConnectivity Bluetooth.
/// - Applies `FileProtectionType.completeUntilFirstUserAuthentication` so wrist-down / screen lock
///   never revokes file write permissions.
/// - Moves finalized segments atomically to `WatchRecordings/Outbox/` (completely isolated from
///   `Staging/` so `WatchSessionManager` can NEVER touch or delete an active recording).
/// - Survives interruptions (Siri / phone calls / alerts) by sealing the current segment immediately
///   and auto-resuming into the next segment with exponential backoff.
/// - Recovers any unfinalized segments left in `Staging/` after an unexpected Watch crash or battery drop.
@MainActor
final class WatchAudioRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    static let segmentDurationSeconds: TimeInterval = 180.0 // 3-minute segments (~1.1 MB)

    @Published private(set) var isRecording: Bool = false
    @Published private(set) var isPausedByInterruption: Bool = false
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var sealedSegmentCount: Int = 0
    @Published var errorMessage: String?
    @Published var statusNotice: String?

    var onSegmentReadyForTransfer: ((URL, WatchRecordingTransferMetadata) -> Void)?

    private var recorder: AVAudioRecorder?
    private var activeSessionID: String?
    private var activeSessionDirURL: URL?
    private var activeRecordingURL: URL?
    private var activeSessionStartedAt: Date?
    private var activeSessionTitle: String = ""
    private var currentSegmentIndex: Int = 0
    private var currentSegmentStartTime: Date = Date()
    private var accumulatedSealedSeconds: TimeInterval = 0
    private var meteringTimer: Timer?
    private var resumeTask: Task<Void, Never>?
    private var isRotatingSegment: Bool = false

    nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?
    nonisolated(unsafe) private var routeChangeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var mediaResetObserver: NSObjectProtocol?

    override init() {
        super.init()
        installAudioSessionObservers()
    }

    deinit {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        if let mediaResetObserver {
            NotificationCenter.default.removeObserver(mediaResetObserver)
        }
    }

    // MARK: - Isolated Directories (Staging vs Outbox)

    static func baseDirectoryURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("WatchRecordings", isDirectory: true)
    }

    static func stagingDirectoryURL() -> URL {
        baseDirectoryURL().appendingPathComponent("Staging", isDirectory: true)
    }

    static func outboxDirectoryURL() -> URL {
        baseDirectoryURL().appendingPathComponent("Outbox", isDirectory: true)
    }

    /// Migrates legacy files in root `WatchRecordings/` and rescues any interrupted segments from `Staging/`
    /// into `Outbox/` on Watch app startup so zero audio is ever lost after a crash or battery drain.
    func recoverInterruptedStagingRecordings() -> [(URL, WatchRecordingTransferMetadata)] {
        let fm = FileManager.default
        try? AudioFileProtectionHelper.createProtectedDirectory(at: Self.stagingDirectoryURL())
        try? AudioFileProtectionHelper.createProtectedDirectory(at: Self.outboxDirectoryURL())

        var rescued: [(URL, WatchRecordingTransferMetadata)] = []
        let activeStagingPath = activeSessionDirURL?.standardizedFileURL.path

        // 1. Migrate legacy root WatchRecordings/*.m4a files into Outbox
        if let rootEntries = try? fm.contentsOfDirectory(
            at: Self.baseDirectoryURL(),
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in rootEntries where url.pathExtension.lowercased() == "m4a" {
                let dur = CoreAudioSegmentStitcher.probePlayableDuration(at: url)
                guard dur > 0.1 else {
                    try? fm.removeItem(at: url)
                    continue
                }
                let created = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                let recID = url.deletingPathExtension().lastPathComponent
                let destURL = Self.outboxDirectoryURL().appendingPathComponent("\(recID).m4a", isDirectory: false)
                try? fm.removeItem(at: destURL)
                if (try? fm.moveItem(at: url, to: destURL)) != nil {
                    AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: destURL)
                    let meta = WatchRecordingTransferMetadata(
                        recordingID: recID,
                        title: "手錶會議_\(RecordingNaming.hktTimeHHMM(for: created))",
                        recordedAtEpoch: created.timeIntervalSince1970,
                        durationSeconds: max(1, dur),
                        sourceDevice: "AppleWatch"
                    )
                    rescued.append((destURL, meta))
                }
            }
        }

        // 2. Rescue abandoned Staging/session_* directories from crashes
        if let stagingEntries = try? fm.contentsOfDirectory(
            at: Self.stagingDirectoryURL(),
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for dir in stagingEntries {
                if let activeStagingPath, dir.standardizedFileURL.path == activeStagingPath {
                    continue
                }
                let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }

                let files = ((try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
                    options: [.skipsHiddenFiles]
                )) ?? [])
                .filter { $0.pathExtension.lowercased() == "m4a" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

                var playableFiles: [(URL, TimeInterval, Date)] = []
                for file in files {
                    let dur = CoreAudioSegmentStitcher.probePlayableDuration(at: file)
                    if dur > 0.1 {
                        let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                        playableFiles.append((file, dur, created))
                    }
                }

                let sessionID = dir.lastPathComponent
                let total = playableFiles.count
                for (idx, item) in playableFiles.enumerated() {
                    let recID = "\(sessionID)_rescued_\(String(format: "%04d", idx))"
                    let destURL = Self.outboxDirectoryURL().appendingPathComponent("\(recID).m4a", isDirectory: false)
                    try? fm.removeItem(at: destURL)
                    if (try? fm.moveItem(at: item.0, to: destURL)) != nil {
                        AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: destURL)
                        let meta = WatchRecordingTransferMetadata(
                            recordingID: recID,
                            title: "（自動救回）手錶會議_\(RecordingNaming.hktTimeHHMM(for: item.2))",
                            recordedAtEpoch: item.2.timeIntervalSince1970,
                            durationSeconds: max(1, item.1),
                            sourceDevice: "AppleWatch",
                            sessionID: total > 1 ? sessionID : nil,
                            segmentIndex: idx,
                            isFinalSegment: idx == total - 1,
                            totalSegments: max(1, total)
                        )
                        rescued.append((destURL, meta))
                    }
                }

                try? fm.removeItem(at: dir)
            }
        }

        if !rescued.isEmpty {
            statusNotice = uiText("已自動救回 {0} 段中斷的手錶錄音，正在傳回 iPhone", rescued.count)
        }
        return rescued
    }

    // MARK: - Recording Lifecycle

    func toggleRecording() async {
        if isRecording {
            stopRecording()
        } else {
            await startRecording()
        }
    }

    func startRecording() async {
        guard !isRecording else { return }
        errorMessage = nil
        statusNotice = nil

        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            errorMessage = uiText("請在手錶設定開啟麥克風權限")
            return
        }

        do {
            try configureAndActivateSession()

            let now = Date()
            let sessionID = "watch_\(RecordingNaming.hktDatePrefix(for: now))_\(RecordingNaming.hktTimeHHMM(for: now))_\(UUID().uuidString.prefix(6))"
            let sessionDir = Self.stagingDirectoryURL().appendingPathComponent(sessionID, isDirectory: true)
            try AudioFileProtectionHelper.createProtectedDirectory(at: sessionDir)
            try AudioFileProtectionHelper.createProtectedDirectory(at: Self.outboxDirectoryURL())

            self.activeSessionID = sessionID
            self.activeSessionDirURL = sessionDir
            self.activeSessionStartedAt = now
            self.activeSessionTitle = "手錶會議_\(RecordingNaming.hktTimeHHMM(for: now))"
            self.currentSegmentIndex = 0
            self.accumulatedSealedSeconds = 0
            self.sealedSegmentCount = 0
            self.elapsedSeconds = 0
            self.audioLevel = 0
            self.isPausedByInterruption = false

            try startNewSegmentRecorder(index: 0, in: sessionDir)

            self.isRecording = true
            startMeteringTimer()
        } catch {
            cleanupAbandonedActiveSession()
            errorMessage = uiText("錄音啟動失敗：{0}", error.localizedDescription)
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        resumeTask?.cancel()
        resumeTask = nil
        stopMeteringTimer()

        let finalSessionID = activeSessionID ?? UUID().uuidString
        let finalSessionDir = activeSessionDirURL
        let startedAt = activeSessionStartedAt ?? Date()
        let title = activeSessionTitle.isEmpty ? "手錶會議_\(RecordingNaming.hktTimeHHMM(for: startedAt))" : activeSessionTitle

        let currentDur = recorder?.currentTime ?? 0
        let totalElapsed = accumulatedSealedSeconds + currentDur
        let segIdx = currentSegmentIndex
        let activeFile = activeRecordingURL

        recorder?.stop()
        recorder = nil
        activeRecordingURL = nil
        activeSessionID = nil
        activeSessionDirURL = nil
        activeSessionStartedAt = nil
        isRecording = false
        isPausedByInterruption = false
        audioLevel = 0
        elapsedSeconds = totalElapsed

        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])

        let totalSegments = max(1, segIdx + 1)
        if let activeFile {
            let emitted = finalizeSegmentIntoOutbox(
                stagingFileURL: activeFile,
                sessionID: finalSessionID,
                title: title,
                startedAt: startedAt,
                segmentIndex: segIdx,
                durationSeconds: currentDur,
                isFinalSegment: true,
                totalSegments: totalSegments
            )
            if !emitted && sealedSegmentCount == 0 {
                errorMessage = uiText("錄音檔案為空，未傳送")
            }
        } else if sealedSegmentCount > 0 {
            // Session was paused by interruption with prior segments already sent; no trailing file to finalize.
            statusNotice = uiText("已結束錄音，先前 {0} 段已排入傳送", sealedSegmentCount)
        }

        if let finalSessionDir {
            try? FileManager.default.removeItem(at: finalSessionDir)
        }
    }

    func resumeIfInterrupted() {
        guard isRecording, isPausedByInterruption else { return }
        scheduleInterruptionResume(immediate: true)
    }

    // MARK: - Rolling Segment Engine

    private func configureAndActivateSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [])
        try session.setActive(true)
    }

    private func makeAACRecorder(at outputURL: URL) throws -> AVAudioRecorder {
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: AudioCaptureConfig.standard48kbpsAAC.sampleRateHz,
            AVNumberOfChannelsKey: AudioCaptureConfig.standard48kbpsAAC.channelCount,
            AVEncoderBitRateKey: AudioCaptureConfig.standard48kbpsAAC.bitrateBps,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
        let rec = try AVAudioRecorder(url: outputURL, settings: settings)
        rec.delegate = self
        rec.isMeteringEnabled = true
        guard rec.prepareToRecord() else {
            throw NSError(
                domain: "WatchAudioRecorder",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: uiText("無法初始化手錶錄音檔")]
            )
        }
        AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: outputURL)
        return rec
    }

    private func startNewSegmentRecorder(index: Int, in sessionDir: URL) throws {
        let fileName = SegmentedAudioSessionStore.segmentFileName(index: index, fileExtension: "m4a")
        let outputURL = sessionDir.appendingPathComponent(fileName, isDirectory: false)
        let newRecorder = try makeAACRecorder(at: outputURL)
        guard newRecorder.record() else {
            throw NSError(
                domain: "WatchAudioRecorder",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: uiText("無法啟動手錶麥克風錄音")]
            )
        }
        self.recorder = newRecorder
        self.activeRecordingURL = outputURL
        self.currentSegmentStartTime = Date()
    }

    /// Seamlessly rotates to the next 3-minute segment: prepares next recorder BEFORE stopping current
    /// one to keep handoff gap minimal, then moves sealed segment to Outbox for immediate transfer.
    private func rotateSegmentIfNeeded() {
        guard isRecording, !isPausedByInterruption, !isRotatingSegment,
              let oldRecorder = recorder,
              let oldURL = activeRecordingURL,
              let sessionID = activeSessionID,
              let sessionDir = activeSessionDirURL,
              let startedAt = activeSessionStartedAt else {
            return
        }

        let currentDuration = oldRecorder.currentTime
        guard currentDuration >= Self.segmentDurationSeconds else { return }

        isRotatingSegment = true
        defer { isRotatingSegment = false }

        let oldIndex = currentSegmentIndex
        let nextIndex = oldIndex + 1
        let nextURL = sessionDir.appendingPathComponent(
            SegmentedAudioSessionStore.segmentFileName(index: nextIndex, fileExtension: "m4a"),
            isDirectory: false
        )

        // Prepare next recorder BEFORE stopping the old one so transition takes milliseconds
        let nextRecorder = try? makeAACRecorder(at: nextURL)

        oldRecorder.stop()
        accumulatedSealedSeconds += currentDuration
        currentSegmentIndex = nextIndex

        if let nextRecorder, nextRecorder.record() {
            self.recorder = nextRecorder
            self.activeRecordingURL = nextURL
            self.currentSegmentStartTime = Date()
        } else {
            self.recorder = nil
            self.activeRecordingURL = nil
            self.isPausedByInterruption = true
            scheduleInterruptionResume(immediate: false)
        }

        _ = finalizeSegmentIntoOutbox(
            stagingFileURL: oldURL,
            sessionID: sessionID,
            title: activeSessionTitle,
            startedAt: startedAt,
            segmentIndex: oldIndex,
            durationSeconds: currentDuration,
            isFinalSegment: false,
            totalSegments: nextIndex + 1
        )
    }

    @discardableResult
    private func finalizeSegmentIntoOutbox(
        stagingFileURL: URL,
        sessionID: String,
        title: String,
        startedAt: Date,
        segmentIndex: Int,
        durationSeconds: TimeInterval,
        isFinalSegment: Bool,
        totalSegments: Int
    ) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagingFileURL.path) else { return false }
        let size = (try? fm.attributesOfItem(atPath: stagingFileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            try? fm.removeItem(at: stagingFileURL)
            return false
        }

        try? AudioFileProtectionHelper.createProtectedDirectory(at: Self.outboxDirectoryURL())
        let recID = "\(sessionID)_seg\(String(format: "%04d", segmentIndex))"
        let outboxURL = Self.outboxDirectoryURL().appendingPathComponent("\(recID).m4a", isDirectory: false)
        try? fm.removeItem(at: outboxURL)

        do {
            try fm.moveItem(at: stagingFileURL, to: outboxURL)
        } catch {
            do {
                try fm.copyItem(at: stagingFileURL, to: outboxURL)
                try? fm.removeItem(at: stagingFileURL)
            } catch {
                return false
            }
        }
        AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: outboxURL)

        sealedSegmentCount += 1
        let effectiveDur = durationSeconds > 0.1 ? durationSeconds : CoreAudioSegmentStitcher.probePlayableDuration(at: outboxURL)
        let metadata = WatchRecordingTransferMetadata(
            recordingID: recID,
            title: title,
            recordedAtEpoch: startedAt.timeIntervalSince1970,
            durationSeconds: max(1, effectiveDur),
            sourceDevice: "AppleWatch",
            sessionID: (totalSegments > 1 || !isFinalSegment || segmentIndex > 0) ? sessionID : nil,
            segmentIndex: segmentIndex,
            isFinalSegment: isFinalSegment,
            totalSegments: max(1, totalSegments)
        )
        onSegmentReadyForTransfer?(outboxURL, metadata)
        return true
    }

    private func sealActiveSegmentForInterruption() {
        guard let oldRecorder = recorder,
              let oldURL = activeRecordingURL,
              let sessionID = activeSessionID,
              let startedAt = activeSessionStartedAt else {
            return
        }
        let dur = oldRecorder.currentTime
        oldRecorder.stop()
        recorder = nil
        activeRecordingURL = nil
        accumulatedSealedSeconds += dur

        let oldIndex = currentSegmentIndex
        currentSegmentIndex += 1
        _ = finalizeSegmentIntoOutbox(
            stagingFileURL: oldURL,
            sessionID: sessionID,
            title: activeSessionTitle,
            startedAt: startedAt,
            segmentIndex: oldIndex,
            durationSeconds: dur,
            isFinalSegment: false,
            totalSegments: currentSegmentIndex + 1
        )
    }

    private func scheduleInterruptionResume(immediate: Bool) {
        resumeTask?.cancel()
        resumeTask = Task { @MainActor [weak self] in
            let delaysMs: [UInt64] = immediate ? [0, 450, 1_500, 3_000] : [450, 1_500, 3_000, 6_000]
            for delay in delaysMs {
                guard !Task.isCancelled else { return }
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay * 1_000_000)
                }
                guard let self, !Task.isCancelled, self.isRecording, self.isPausedByInterruption,
                      let sessionDir = self.activeSessionDirURL else {
                    return
                }
                do {
                    try self.configureAndActivateSession()
                    try self.startNewSegmentRecorder(index: self.currentSegmentIndex, in: sessionDir)
                    self.isPausedByInterruption = false
                    self.statusNotice = uiText("中斷已結束，已自動續錄")
                    return
                } catch {
                    self.recorder = nil
                }
            }
            if let self, self.isRecording, self.isPausedByInterruption {
                self.statusNotice = uiText("錄音暫停中（先前分段已安全保存）")
            }
        }
    }

    private func cleanupAbandonedActiveSession() {
        recorder?.stop()
        recorder = nil
        activeRecordingURL = nil
        if let dir = activeSessionDirURL {
            try? FileManager.default.removeItem(at: dir)
        }
        activeSessionDirURL = nil
        activeSessionID = nil
        activeSessionStartedAt = nil
        isRecording = false
        isPausedByInterruption = false
    }

    private func startMeteringTimer() {
        stopMeteringTimer()
        meteringTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                if self.isPausedByInterruption {
                    self.audioLevel = 0
                    self.elapsedSeconds = self.accumulatedSealedSeconds
                    return
                }
                guard let recorder = self.recorder else { return }
                if !recorder.isRecording {
                    self.sealActiveSegmentForInterruption()
                    self.isPausedByInterruption = true
                    self.scheduleInterruptionResume(immediate: false)
                    return
                }
                recorder.updateMeters()
                self.elapsedSeconds = self.accumulatedSealedSeconds + recorder.currentTime
                let power = recorder.averagePower(forChannel: 0)
                let normalized = max(0, min(1, (power + 55) / 55))
                self.audioLevel = normalized
                self.rotateSegmentIfNeeded()
            }
        }
    }

    private func stopMeteringTimer() {
        meteringTimer?.invalidate()
        meteringTimer = nil
    }

    // MARK: - AVAudioSession & AVAudioRecorderDelegate Observers

    private func installAudioSessionObservers() {
        let session = AVAudioSession.sharedInstance()

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.isRecording,
                      let rawType,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                    return
                }
                switch type {
                case .began:
                    self.resumeTask?.cancel()
                    self.sealActiveSegmentForInterruption()
                    self.isPausedByInterruption = true
                    self.audioLevel = 0
                    self.statusNotice = uiText("偵測到中斷，前段已保存，結束後自動續錄")
                case .ended:
                    guard self.isPausedByInterruption else { return }
                    self.scheduleInterruptionResume(immediate: false)
                @unknown default:
                    break
                }
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                if self.isPausedByInterruption {
                    self.scheduleInterruptionResume(immediate: false)
                } else if self.recorder?.isRecording != true {
                    self.sealActiveSegmentForInterruption()
                    self.isPausedByInterruption = true
                    self.scheduleInterruptionResume(immediate: true)
                }
            }
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                self.sealActiveSegmentForInterruption()
                self.isPausedByInterruption = true
                self.scheduleInterruptionResume(immediate: false)
            }
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.isRecording, !self.isRotatingSegment, self.recorder === recorder else { return }
            self.sealActiveSegmentForInterruption()
            self.isPausedByInterruption = true
            self.statusNotice = flag ? uiText("系統中斷了錄音分段，正在自動續錄…") : uiText("錄音編碼中斷，前段已保存，正在自動續錄…")
            self.scheduleInterruptionResume(immediate: false)
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let msg = error?.localizedDescription ?? uiText("編碼異常")
        Task { @MainActor [weak self] in
            guard let self, self.isRecording, self.recorder === recorder else { return }
            self.sealActiveSegmentForInterruption()
            self.isPausedByInterruption = true
            self.statusNotice = uiText("分段編碼重試中（{0}）", msg)
            self.scheduleInterruptionResume(immediate: false)
        }
    }
}

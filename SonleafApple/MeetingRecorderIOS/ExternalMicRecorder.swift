import AVFoundation
import Foundation
import MeetingRecorderCore
#if canImport(UIKit)
import UIKit

/// Swift 6 strict-concurrency-safe wrapper around UIApplication background task lifecycle.
final class IOSBackgroundTaskToken: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    @MainActor
    static func begin(name: String) -> IOSBackgroundTaskToken {
        let token = IOSBackgroundTaskToken()
        let taskID = UIApplication.shared.beginBackgroundTask(withName: name) {
            token.endIfNeeded()
        }
        token.lock.withLock {
            token.identifier = taskID
        }
        return token
    }

    func endIfNeeded() {
        let idToEnd: UIBackgroundTaskIdentifier = lock.withLock {
            let current = identifier
            identifier = .invalid
            return current
        }
        guard idToEnd != .invalid else { return }
        Task { @MainActor in
            UIApplication.shared.endBackgroundTask(idToEnd)
        }
    }
}
#endif

@MainActor
public protocol ExternalAudioCapturing: AnyObject {
    var isRecording: Bool { get }
    var currentElapsedTime: TimeInterval { get }
    var currentAudioLevel: Float { get }
    var sealedSegmentCount: Int { get }
    var isPausedByInterruption: Bool { get }
    func requestPermission() async -> Bool
    func startRecording(to outputURL: URL, config: AudioCaptureConfig) throws
    func stopRecording() -> TimeInterval
}

public extension ExternalAudioCapturing {
    var sealedSegmentCount: Int { 0 }
    var isPausedByInterruption: Bool { false }
}

private final class AtomicFloatBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Float = 0

    func store(_ newValue: Float) {
        lock.withLock { value = newValue }
    }

    func load() -> Float {
        lock.withLock { value }
    }
}

/// Crash-safe, lock-screen resilient native iOS microphone recorder built on `AVAudioEngine` +
/// `RollingSegmentedAudioWriter` (10-second `movieFragmentInterval` + 3-minute sealed `.m4a` segments).
/// Survives multi-hour meetings, hardware screen lock, Bluetooth AirPods switches, and incoming calls.
@MainActor
public final class ExternalMicRecorder: NSObject, ExternalAudioCapturing {
    public static let defaultSegmentDurationSeconds: TimeInterval = 180.0
    public static let defaultFragmentIntervalSeconds: TimeInterval = 10.0

    private var audioEngine: AVAudioEngine?
    private var rollingWriter: RollingSegmentedAudioWriter?
    private var finalizingSessionDirectoryURL: URL?
    private var activeLegacyOutputURL: URL?
    private var activeConfig: AudioCaptureConfig = .standard48kbpsAAC
    private var activeSessionActive: Bool = false
    private var pausedByInterruption: Bool = false
    private var isReconfiguringEngine: Bool = false
    private var interruptionResumeTask: Task<Void, Never>?
    private let liveRMSBox = AtomicFloatBox()

    nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?
    nonisolated(unsafe) private var routeChangeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var mediaResetObserver: NSObjectProtocol?
    nonisolated(unsafe) private var engineConfigObserver: NSObjectProtocol?

    public var onInterruptionEndedOrStopped: ((String) -> Void)?
    public var onStatusNotice: ((String) -> Void)?
    public var onSegmentSealed: ((URL, Int, TimeInterval) -> Void)?

    public override init() {
        super.init()
        registerAudioSessionObservers()
    }

    deinit {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = routeChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = mediaResetObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = engineConfigObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public var isRecording: Bool {
        activeSessionActive
    }

    public var isPausedByInterruption: Bool {
        pausedByInterruption
    }

    public var sealedSegmentCount: Int {
        rollingWriter?.sealedSegmentCount ?? 0
    }

    public var currentElapsedTime: TimeInterval {
        rollingWriter?.totalElapsedSeconds ?? 0
    }

    public var currentAudioLevel: Float {
        guard activeSessionActive, !pausedByInterruption else { return 0 }
        let rms = liveRMSBox.load()
        guard rms > 0.000_01 else { return 0 }
        let db = 20.0 * log10(rms)
        let clamped = max(-60.0, min(0.0, db))
        return (clamped + 60.0) / 60.0
    }

    public var activeSessionDirectoryURL: URL? {
        rollingWriter?.sessionDirectoryURL ?? finalizingSessionDirectoryURL
    }

    public func requestPermission() async -> Bool {
        if #available(iOS 17.0, *) {
            return await AVAudioApplication.requestRecordPermission()
        } else {
            return await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    /// Starts a crash-safe rolling segmented recording inside `stagingRootURL/session_<id>/`.
    public func startSegmentedSession(
        stagingRootURL: URL,
        title: String,
        meetingApp: String,
        startedAt: Date = Date(),
        config: AudioCaptureConfig = .standard48kbpsAAC
    ) throws -> URL {
        try configureAndActivateAudioSession()
        self.activeConfig = config
        self.activeLegacyOutputURL = nil

        let (engine, hwFormat) = try createConfiguredEngine()
        let writer = try RollingSegmentedAudioWriter(
            stagingRootURL: stagingRootURL,
            title: title,
            meetingApp: meetingApp,
            sourceTag: AudioSourceMode.externalMic.sourceTag,
            startedAt: startedAt,
            inputSampleRate: hwFormat.sampleRate,
            inputChannels: 1,
            config: config,
            segmentDurationSeconds: Self.defaultSegmentDurationSeconds,
            fragmentIntervalSeconds: Self.defaultFragmentIntervalSeconds
        )
        writer.onSegmentSealed = { [weak self] segURL, idx, dur in
            Task { @MainActor [weak self] in
                self?.onSegmentSealed?(segURL, idx, dur)
            }
        }

        Self.installTapAndPrepare(engine: engine, format: hwFormat, writer: writer, rmsBox: liveRMSBox)
        do {
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            throw error
        }

        self.audioEngine = engine
        self.rollingWriter = writer
        self.activeSessionActive = true
        self.pausedByInterruption = false
        self.liveRMSBox.store(0)
        return writer.sessionDirectoryURL
    }

    /// Updates session manifest metadata if the user edits the meeting title mid-recording.
    public func updateActiveSessionMetadata(title: String? = nil, meetingApp: String? = nil) {
        rollingWriter?.updateMetadata(title: title, meetingApp: meetingApp)
    }

    /// Stops recording, finalizes the active segment, and stitches all segments into `outputURL`.
    public func stopSegmentedSession(outputURL: URL) async throws -> StitchedAudioResult {
        #if canImport(UIKit)
        let bgToken = IOSBackgroundTaskToken.begin(name: "FinalizeSegmentedExternalAudioRecording")
        defer { bgToken.endIfNeeded() }
        #endif

        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        activeSessionActive = false
        pausedByInterruption = false
        liveRMSBox.store(0)

        teardownEngine()

        let writer = rollingWriter
        finalizingSessionDirectoryURL = writer?.sessionDirectoryURL
        rollingWriter = nil
        activeLegacyOutputURL = nil
        defer {
            finalizingSessionDirectoryURL = nil
        }

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        guard let writer else {
            throw NSError(
                domain: "ExternalMicRecorder",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: uiText("錄音工作階段尚未啟動。")]
            )
        }
        return try await writer.finishAndStitch(to: outputURL)
    }

    /// Attempts to resume recording if previously paused by an audio interruption (e.g. phone call ended).
    public func resumeIfInterrupted() {
        guard activeSessionActive, pausedByInterruption, rollingWriter != nil else { return }
        scheduleInterruptionResume(immediate: true)
    }

    // MARK: - ExternalAudioCapturing Compatibility

    public func startRecording(to outputURL: URL, config: AudioCaptureConfig = .standard48kbpsAAC) throws {
        let stagingRoot = outputURL.deletingLastPathComponent()
        _ = try startSegmentedSession(
            stagingRootURL: stagingRoot,
            title: outputURL.deletingPathExtension().lastPathComponent,
            meetingApp: SupportedMeetingApp.other.rawValue,
            config: config
        )
        self.activeLegacyOutputURL = outputURL
    }

    @discardableResult
    public func stopRecording() -> TimeInterval {
        let duration = currentElapsedTime
        let targetURL = activeLegacyOutputURL
        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        activeSessionActive = false
        pausedByInterruption = false
        liveRMSBox.store(0)
        teardownEngine()

        let writer = rollingWriter
        finalizingSessionDirectoryURL = writer?.sessionDirectoryURL
        rollingWriter = nil
        activeLegacyOutputURL = nil
        defer {
            finalizingSessionDirectoryURL = nil
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        if let writer, let targetURL {
            Task.detached(priority: .userInitiated) {
                _ = try? await writer.finishAndStitch(to: targetURL)
            }
        }
        return duration
    }

    // MARK: - Audio Session & Engine Management

    private func configureAndActivateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .default,
            options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP, .mixWithOthers]
        )
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
    }

    private func createConfiguredEngine() throws -> (AVAudioEngine, AVAudioFormat) {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(
                domain: "ExternalMicRecorder",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: uiText("目前無法取得 iPhone 麥克風音訊格式，請確認麥克風未被其他通話獨佔。")]
            )
        }
        return (engine, hwFormat)
    }

    /// Must remain `nonisolated` so Swift 6 (`SE-0423`) does not infer `@MainActor` isolation on the
    /// Objective-C `AVAudioNodeTapBlock`, which CoreAudio invokes on its realtime background IO thread.
    nonisolated private static func installTapAndPrepare(
        engine: AVAudioEngine,
        format: AVAudioFormat,
        writer: RollingSegmentedAudioWriter,
        rmsBox: AtomicFloatBox
    ) {
        let inputNode = engine.inputNode
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            guard buffer.frameLength > 0 else { return }
            let rms = writer.append(pcmBuffer: buffer)
            rmsBox.store(rms)
        }
        engine.prepare()
    }

    private func teardownEngine() {
        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
        }
        audioEngine = nil
    }

    private func rebuildEngineForActiveSession(notice: String?) {
        guard activeSessionActive, !pausedByInterruption, !isReconfiguringEngine, let writer = rollingWriter else {
            return
        }
        isReconfiguringEngine = true
        defer { isReconfiguringEngine = false }

        teardownEngine()
        do {
            try configureAndActivateAudioSession()
            let (engine, hwFormat) = try createConfiguredEngine()
            Self.installTapAndPrepare(engine: engine, format: hwFormat, writer: writer, rmsBox: liveRMSBox)
            try engine.start()
            self.audioEngine = engine
            if let notice {
                onStatusNotice?(notice)
            }
        } catch {
            // Do NOT destroy the session; seal prior audio safely and retry via backoff
            pausedByInterruption = true
            Task { await writer.sealCurrentSegmentNow() }
            onStatusNotice?(uiText("音訊裝置切換中，先前分段已安全存檔，正在自動重連麥克風…"))
            scheduleInterruptionResume(immediate: false)
        }
    }

    private func scheduleInterruptionResume(immediate: Bool) {
        interruptionResumeTask?.cancel()
        interruptionResumeTask = Task { @MainActor [weak self] in
            let delaysMs: [UInt64] = immediate ? [0, 400, 1_200, 2_500, 5_000] : [350, 1_000, 2_500, 5_000, 8_000]
            for delay in delaysMs {
                guard !Task.isCancelled else { return }
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay * 1_000_000)
                }
                guard let self, !Task.isCancelled, self.activeSessionActive, self.pausedByInterruption, let writer = self.rollingWriter else {
                    return
                }
                do {
                    try self.configureAndActivateAudioSession()
                    let (engine, hwFormat) = try self.createConfiguredEngine()
                    Self.installTapAndPrepare(engine: engine, format: hwFormat, writer: writer, rmsBox: self.liveRMSBox)
                    try engine.start()
                    self.audioEngine = engine
                    self.pausedByInterruption = false
                    self.onStatusNotice?(uiText("系統音訊中斷已結束，已自動無縫接續下一段錄音。"))
                    return
                } catch {
                    self.teardownEngine()
                }
            }
            if let self, self.activeSessionActive, self.pausedByInterruption {
                self.onStatusNotice?(uiText("錄音暫停中（先前分段已安全保存）；結束通話或回到 App 後將自動續錄，亦可隨時點擊停止儲存。"))
            }
        }
    }

    private func registerAudioSessionObservers() {
        let session = AVAudioSession.sharedInstance()

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self,
                      self.activeSessionActive,
                      let typeValue,
                      let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
                    return
                }
                switch type {
                case .began:
                    self.interruptionResumeTask?.cancel()
                    self.pausedByInterruption = true
                    self.liveRMSBox.store(0)
                    self.teardownEngine()
                    if let writer = self.rollingWriter {
                        Task { await writer.sealCurrentSegmentNow() }
                    }
                    self.onStatusNotice?(uiText("偵測到系統音訊中斷（如來電），先前錄音分段已立即安全保存，結束後將自動續錄。"))
                case .ended:
                    guard self.pausedByInterruption else { return }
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
        ) { [weak self] notification in
            let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionActive else { return }
                let reason = reasonValue.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
                if reason == .oldDeviceUnavailable || reason == .newDeviceAvailable || reason == .categoryChange || reason == .override {
                    if self.pausedByInterruption {
                        self.scheduleInterruptionResume(immediate: false)
                    } else if self.audioEngine?.isRunning != true {
                        self.rebuildEngineForActiveSession(notice: uiText("已偵測到麥克風／藍牙裝置切換，已無縫接續錄音。"))
                    }
                }
            }
        }

        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionActive, !self.pausedByInterruption else { return }
                self.rebuildEngineForActiveSession(notice: uiText("音訊硬體格式已更新，已自動切入新分段並繼續錄音。"))
            }
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionActive else { return }
                self.pausedByInterruption = true
                self.liveRMSBox.store(0)
                self.teardownEngine()
                if let writer = self.rollingWriter {
                    Task { await writer.sealCurrentSegmentNow() }
                }
                self.onStatusNotice?(uiText("iOS 媒體服務已重置，先前分段已安全保存，正在自動重啟麥克風…"))
                self.scheduleInterruptionResume(immediate: false)
            }
        }
    }
}

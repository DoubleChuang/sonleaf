import MeetingRecorderCore
import AVFoundation
import Combine
import Foundation
import MeetingRecorderKit

@MainActor
public final class AudioPlaybackController: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published public private(set) var loadedURL: URL?
    @Published public private(set) var isPlaying: Bool = false
    @Published public var currentTime: TimeInterval = 0
    @Published public private(set) var duration: TimeInterval = 0
    @Published public var playbackRate: Float = 1.0
    @Published public var errorMessage: String?
    @Published public private(set) var activeClipID: String?

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var clipEndTime: TimeInterval?
    nonisolated(unsafe) private var scopedAccessedURL: URL?

    public override init() {
        super.init()
    }

    deinit {
        if let scopedAccessedURL {
            scopedAccessedURL.stopAccessingSecurityScopedResource()
        }
    }

    public func load(url: URL, audioStorageManager: AudioStorageManager? = nil) {
        if loadedURL?.standardizedFileURL == url.standardizedFileURL, player != nil {
            return
        }
        stop()
        errorMessage = nil

        let didStartFileScope = url.startAccessingSecurityScopedResource()
        if didStartFileScope {
            scopedAccessedURL = url
        }

        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP])
            try? session.setActive(true)
            #endif

            let audioPlayer: AVAudioPlayer
            if let audioStorageManager,
               audioStorageManager.loadConfig().activePreset != .appDocuments,
               audioStorageManager.loadConfig().bookmarkData != nil,
               !FileManager.default.isReadableFile(atPath: url.path) {
                audioPlayer = try audioStorageManager.withScopedDirectoryAccess { _ in
                    try AVAudioPlayer(contentsOf: url)
                }
            } else {
                audioPlayer = try AVAudioPlayer(contentsOf: url)
            }

            audioPlayer.delegate = self
            audioPlayer.enableRate = true
            audioPlayer.rate = playbackRate
            audioPlayer.prepareToPlay()
            self.player = audioPlayer
            self.loadedURL = url
            self.duration = audioPlayer.duration
            self.currentTime = 0
        } catch {
            releaseScopedAccess()
            self.errorMessage = uiText("無法播放錄音檔：{0}", error.localizedDescription)
            self.loadedURL = nil
            self.player = nil
            self.duration = 0
            self.currentTime = 0
        }
    }

    public func togglePlayPause(for url: URL, audioStorageManager: AudioStorageManager? = nil) {
        clipEndTime = nil
        activeClipID = nil
        if loadedURL?.standardizedFileURL != url.standardizedFileURL || player == nil {
            load(url: url, audioStorageManager: audioStorageManager)
        }
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            stopTimer()
        } else {
            player.rate = playbackRate
            if player.play() {
                isPlaying = true
                startTimer()
            } else {
                errorMessage = uiText("無法啟動播放。")
            }
        }
    }

    /// Plays a specific voice clip window `[start, end]` for speaker voice auditioning and auto-pauses at `end`.
    public func toggleClip(
        url: URL,
        start: TimeInterval,
        end: TimeInterval,
        clipID: String,
        audioStorageManager: AudioStorageManager? = nil
    ) {
        if isPlaying, activeClipID == clipID {
            player?.pause()
            isPlaying = false
            clipEndTime = nil
            activeClipID = nil
            stopTimer()
            return
        }
        if loadedURL?.standardizedFileURL != url.standardizedFileURL || player == nil {
            load(url: url, audioStorageManager: audioStorageManager)
        }
        guard let player else { return }
        let safeStart = min(max(0, start), max(0, duration - 0.2))
        let safeEnd = min(max(safeStart + 1.5, end), max(safeStart + 0.5, duration))
        player.currentTime = safeStart
        currentTime = safeStart
        clipEndTime = safeEnd
        activeClipID = clipID
        player.rate = 1.0
        if player.play() {
            isPlaying = true
            startTimer()
        } else {
            clipEndTime = nil
            activeClipID = nil
            errorMessage = uiText("無法播放該段語音片段。")
        }
    }

    public func seek(to time: TimeInterval) {
        guard let player else { return }
        clipEndTime = nil
        activeClipID = nil
        let clamped = min(max(0, time), max(0, duration))
        player.currentTime = clamped
        currentTime = clamped
    }

    public func skip(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    public func setRate(_ rate: Float) {
        playbackRate = rate
        player?.rate = rate
    }

    public func stop() {
        stopTimer()
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        loadedURL = nil
        clipEndTime = nil
        activeClipID = nil
        releaseScopedAccess()
    }

    private func releaseScopedAccess() {
        if let scopedAccessedURL {
            scopedAccessedURL.stopAccessingSecurityScopedResource()
            self.scopedAccessedURL = nil
        }
    }

    public nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPlaying = false
            self.currentTime = 0
            self.clipEndTime = nil
            self.activeClipID = nil
            self.stopTimer()
        }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                if let end = self.clipEndTime, player.currentTime >= end {
                    player.pause()
                    self.isPlaying = false
                    self.clipEndTime = nil
                    self.activeClipID = nil
                    self.stopTimer()
                    return
                }
                if !player.isPlaying {
                    self.isPlaying = false
                    self.clipEndTime = nil
                    self.activeClipID = nil
                    self.stopTimer()
                }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    public static func formatClock(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

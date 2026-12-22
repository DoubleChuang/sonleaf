import MeetingRecorderCore
import Foundation
import AVFoundation
import MeetingRecorderKit

@MainActor
final class MacAudioPlayerController: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var loadedURL: URL?
    @Published private(set) var isPlaying: Bool = false
    @Published var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published var playbackRate: Float = 1.0
    @Published var errorMessage: String?
    @Published private(set) var activeClipID: String?

    var storageManager: AudioStorageManager?

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var clipEndTime: TimeInterval?

    func load(url: URL) {
        if loadedURL?.standardizedFileURL == url.standardizedFileURL, player != nil {
            return
        }
        stop()
        errorMessage = nil
        do {
            let loadAudio: (URL) throws -> AVAudioPlayer = { targetURL in
                let didStart = targetURL.startAccessingSecurityScopedResource()
                defer {
                    if didStart {
                        targetURL.stopAccessingSecurityScopedResource()
                    }
                }
                let p = try AVAudioPlayer(contentsOf: targetURL)
                p.prepareToPlay()
                return p
            }

            let newPlayer: AVAudioPlayer
            if let storageManager,
               storageManager.loadConfig().activePreset != .appDocuments {
                newPlayer = try storageManager.withScopedDirectoryAccess { _ in
                    try loadAudio(url)
                }
            } else {
                newPlayer = try loadAudio(url)
            }

            newPlayer.delegate = self
            newPlayer.enableRate = true
            newPlayer.rate = playbackRate
            self.player = newPlayer
            self.loadedURL = url
            self.duration = newPlayer.duration
            self.currentTime = 0
        } catch {
            self.loadedURL = nil
            self.player = nil
            self.duration = 0
            self.currentTime = 0
            self.errorMessage = uiText("無法載入音訊播放：{0}", error.localizedDescription)
        }
    }

    func togglePlayPause(for url: URL) {
        clipEndTime = nil
        activeClipID = nil
        if loadedURL?.standardizedFileURL != url.standardizedFileURL || player == nil {
            load(url: url)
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
                errorMessage = uiText("無法開始播放音訊檔。")
            }
        }
    }

    func toggleClip(url: URL, start: TimeInterval, end: TimeInterval, clipID: String) {
        if isPlaying, activeClipID == clipID {
            player?.pause()
            isPlaying = false
            clipEndTime = nil
            activeClipID = nil
            stopTimer()
            return
        }
        if loadedURL?.standardizedFileURL != url.standardizedFileURL || player == nil {
            load(url: url)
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

    func seek(to time: TimeInterval) {
        guard let player else { return }
        clipEndTime = nil
        activeClipID = nil
        let clamped = min(max(0, time), max(0, duration))
        player.currentTime = clamped
        currentTime = clamped
    }

    func skip(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        player?.rate = rate
    }

    func stop() {
        stopTimer()
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        loadedURL = nil
        clipEndTime = nil
        activeClipID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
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

    static func formatClock(_ seconds: TimeInterval) -> String {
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

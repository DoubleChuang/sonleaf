@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
import Foundation
import MeetingRecorderCore
import ReplayKit

private struct UncheckedSendableSampleBuffer: @unchecked Sendable {
    let buffer: CMSampleBuffer
}

/// Crash-safe ReplayKit Broadcast Upload Extension engineered for multi-hour screen/app audio capture
/// inside iOS's strict 50 MB extension RAM ceiling:
/// - Enables `movieFragmentInterval = 10s` on `AVAssetWriter` so even an instantaneous Jetsam kill
///   leaves a playable `.m4a` on disk up to the last 10 seconds.
/// - Rotates standalone sealed segments every 10 minutes inside `.broadcast_<id>/` to keep RAM flat.
/// - Caps in-flight sample queue depth (`<= 8`) to prevent memory spikes.
/// - Marks every directory and file `completeUntilFirstUserAuthentication` for lock-screen survival.
public final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {
    private static let segmentRotationSeconds: Double = 600.0 // 10 minutes per segment
    private static let fragmentIntervalSeconds: Double = 10.0
    private static let maxPendingSampleBuffers: Int = 8

    private let writeQueue = DispatchQueue(label: "dev.olk.sonleaf.broadcast.writer", qos: .userInitiated)
    private let backlogLock = NSLock()
    private var pendingSampleCount: Int = 0

    private let appGroupStorage = AppGroupStorage()
    private var sessionStore: SegmentedAudioSessionStore?
    private var sessionDirURL: URL?
    private var finalOutputURL: URL?
    private var manifest: RecordingSessionManifest?

    private var assetWriter: AVAssetWriter?
    private var appAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var currentSegmentIndex: Int = 0
    private var currentSegmentURL: URL?
    private var sessionStarted = false
    private var segmentStartPTS: CMTime = .invalid
    private var lastAppPTS: CMTime = .invalid
    private var lastMicPTS: CMTime = .invalid
    private var hasReceivedAnyAudio = false

    public override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        writeQueue.sync {
            do {
                let urls = try appGroupStorage.makeTemporaryBroadcastURL()
                self.finalOutputURL = urls.finalURL
                let recordingsDir = urls.finalURL.deletingLastPathComponent()
                try AudioFileProtectionHelper.createProtectedDirectory(at: recordingsDir)

                let store = SegmentedAudioSessionStore(rootDirectoryURL: recordingsDir)
                let pendingMeta = appGroupStorage.readPendingMetadata()
                let title = pendingMeta?.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? pendingMeta!.title
                    : urls.finalURL.deletingPathExtension().lastPathComponent
                let appName = pendingMeta?.meetingApp.rawValue ?? SupportedMeetingApp.other.rawValue
                let created = try store.createSession(
                    sessionID: UUID().uuidString.prefix(12).lowercased(),
                    title: title,
                    meetingApp: appName,
                    sourceTag: AudioSourceMode.internalReplayKit.sourceTag,
                    startedAt: Date(),
                    segmentIntervalSeconds: Self.segmentRotationSeconds,
                    prefix: SegmentedAudioSessionStore.broadcastPrefix
                )

                self.sessionStore = store
                self.sessionDirURL = created.directoryURL
                self.manifest = created.manifest
                self.currentSegmentIndex = 0
                self.hasReceivedAnyAudio = false

                try openNextWriterLocked()

                appGroupStorage.writeBroadcastStatus(
                    BroadcastSessionStatus(isBroadcasting: true)
                )
            } catch {
                appGroupStorage.writeBroadcastStatus(
                    BroadcastSessionStatus(
                        isBroadcasting: false,
                        lastErrorMessage: "ReplayKit 啟動失敗：\(error.localizedDescription)"
                    )
                )
                finishBroadcastWithError(error)
            }
        }
    }

    public override func broadcastPaused() {
        // AVAssetWriter real-time inputs remain open across brief pauses.
    }

    public override func broadcastResumed() {
        // Resumes appending incoming CMSampleBuffers seamlessly.
    }

    public override func broadcastFinished() {
        let semaphore = DispatchSemaphore(value: 0)

        writeQueue.async { [weak self] in
            guard let self else {
                semaphore.signal()
                return
            }

            defer {
                self.assetWriter = nil
                self.appAudioInput = nil
                self.micAudioInput = nil
                self.sessionStarted = false
                semaphore.signal()
            }

            // Finalize current trailing segment quickly (small <=10m tail finishes in <0.5s)
            self.finishCurrentWriterLocked(timeoutSeconds: 12.0)

            guard let store = self.sessionStore,
                  let sessionDir = self.sessionDirURL,
                  let finalURL = self.finalOutputURL else {
                self.appGroupStorage.writeBroadcastStatus(
                    BroadcastSessionStatus(isBroadcasting: false)
                )
                return
            }

            if var updated = self.manifest {
                updated.isActive = false
                updated.updatedAtEpoch = Date().timeIntervalSince1970
                try? store.saveManifest(updated, in: sessionDir)
                self.manifest = updated
            }

            let segments = store.listSegmentURLs(in: sessionDir)
            guard !segments.isEmpty else {
                store.removeSessionDirectory(sessionDir)
                self.appGroupStorage.writeBroadcastStatus(
                    BroadcastSessionStatus(
                        isBroadcasting: false,
                        lastErrorMessage: "廣播期間未收到任何可用的音訊緩衝區（App 可能限制 ReplayKit 音訊輸出）。"
                    )
                )
                return
            }

            // Fast path: 1 segment -> move directly into finalized Recordings/ in <5ms
            if segments.count == 1 {
                let fm = FileManager.default
                do {
                    if fm.fileExists(atPath: finalURL.path) {
                        try fm.removeItem(at: finalURL)
                    }
                    try fm.moveItem(at: segments[0], to: finalURL)
                    AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: finalURL)
                    store.removeSessionDirectory(sessionDir)
                    self.appGroupStorage.writeBroadcastStatus(
                        BroadcastSessionStatus(
                            isBroadcasting: false,
                            lastFinalizedFileName: finalURL.lastPathComponent
                        )
                    )
                    return
                } catch {
                    // Fall through to let main app recover the session directory cleanly
                }
            }

            // Multi-segment long broadcast: leave finalized `.broadcast_<id>/` segments intact for the main app
            // to stitch losslessly without risking ReplayKit's short extension shutdown timeout.
            self.appGroupStorage.writeBroadcastStatus(
                BroadcastSessionStatus(
                    isBroadcasting: false,
                    lastFinalizedFileName: finalURL.lastPathComponent
                )
            )
        }

        _ = semaphore.wait(timeout: .now() + 14.0)
    }

    public override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        switch sampleBufferType {
        case .audioApp:
            appendAudioSample(sampleBuffer, isMicrophone: false)
        case .audioMic:
            appendAudioSample(sampleBuffer, isMicrophone: true)
        case .video:
            // Audio-only meeting recorder ignores screen video frames to stay well under 50 MB RAM.
            break
        @unknown default:
            break
        }
    }

    private func openNextWriterLocked() throws {
        guard let store = sessionStore, let sessionDir = sessionDirURL else {
            throw NSError(
                domain: "SampleHandler",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Broadcast session folder missing."]
            )
        }

        let segURL = store.segmentURL(in: sessionDir, index: currentSegmentIndex, fileExtension: "m4a")
        let fm = FileManager.default
        if fm.fileExists(atPath: segURL.path) {
            try? fm.removeItem(at: segURL)
        }

        let writer = try AVAssetWriter(outputURL: segURL, fileType: .m4a)
        writer.movieFragmentInterval = CMTime(seconds: Self.fragmentIntervalSeconds, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false

        let aacSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: AudioCaptureConfig.standard48kbpsAAC.sampleRateHz,
            AVNumberOfChannelsKey: AudioCaptureConfig.standard48kbpsAAC.channelCount,
            AVEncoderBitRateKey: AudioCaptureConfig.standard48kbpsAAC.bitrateBps
        ]

        let appInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        appInput.expectsMediaDataInRealTime = true
        if writer.canAdd(appInput) {
            writer.add(appInput)
        }

        let micInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        micInput.expectsMediaDataInRealTime = true
        if writer.canAdd(micInput) {
            writer.add(micInput)
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(
                domain: "SampleHandler",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter 無法開始寫入。"]
            )
        }
        AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: segURL)

        self.assetWriter = writer
        self.appAudioInput = appInput
        self.micAudioInput = micInput
        self.currentSegmentURL = segURL
        self.sessionStarted = false
        self.segmentStartPTS = .invalid
        self.lastAppPTS = .invalid
        self.lastMicPTS = .invalid
    }

    private func finishCurrentWriterLocked(timeoutSeconds: Double) {
        guard let writer = self.assetWriter else { return }
        let segURL = self.currentSegmentURL
        let segIdx = self.currentSegmentIndex
        let hadStarted = self.sessionStarted

        self.assetWriter = nil
        self.appAudioInput = nil
        self.micAudioInput = nil
        self.currentSegmentURL = nil
        self.sessionStarted = false

        if hadStarted && writer.status == .writing {
            self.appAudioInput?.markAsFinished()
            self.micAudioInput?.markAsFinished()
            let group = DispatchGroup()
            group.enter()
            writer.finishWriting {
                group.leave()
            }
            _ = group.wait(timeout: .now() + timeoutSeconds)
        } else if writer.status == .writing {
            writer.cancelWriting()
            if let segURL {
                try? FileManager.default.removeItem(at: segURL)
            }
        }

        if let segURL,
           FileManager.default.fileExists(atPath: segURL.path),
           let store = self.sessionStore,
           let sessionDir = self.sessionDirURL {
            AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: segURL)
            let size = (try? FileManager.default.attributesOfItem(atPath: segURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            if size > 0, var updated = self.manifest {
                updated.segments.append(RecordedSegmentEntry(
                    index: segIdx,
                    fileName: segURL.lastPathComponent,
                    durationSeconds: 0,
                    byteSize: size,
                    createdAtEpoch: Date().timeIntervalSince1970,
                    finalized: true
                ))
                updated.updatedAtEpoch = Date().timeIntervalSince1970
                self.manifest = updated
                try? store.saveManifest(updated, in: sessionDir)
            }
        }
    }

    private func rotateSegmentLocked() {
        finishCurrentWriterLocked(timeoutSeconds: 6.0)
        currentSegmentIndex += 1
        try? openNextWriterLocked()
    }

    private func appendAudioSample(_ sampleBuffer: CMSampleBuffer, isMicrophone: Bool) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid && !pts.isIndefinite else { return }

        // Backpressure guard keeps memory safely below iOS's 50 MB Broadcast Extension cap.
        let allowed: Bool = backlogLock.withLock {
            if pendingSampleCount >= Self.maxPendingSampleBuffers {
                return false
            }
            pendingSampleCount += 1
            return true
        }
        guard allowed else { return }

        let sendableSample = UncheckedSendableSampleBuffer(buffer: sampleBuffer)
        writeQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.backlogLock.withLock {
                    self.pendingSampleCount = max(0, self.pendingSampleCount - 1)
                }
            }

            // If writer faulted or exceeded 10-minute segment window, rotate seamlessly to a fresh segment
            if let w = self.assetWriter, w.status == .failed {
                self.rotateSegmentLocked()
            } else if self.sessionStarted,
                      self.segmentStartPTS.isValid,
                      CMTimeGetSeconds(CMTimeSubtract(pts, self.segmentStartPTS)) >= Self.segmentRotationSeconds {
                self.rotateSegmentLocked()
            }

            guard let writer = self.assetWriter, writer.status == .writing else {
                return
            }

            let buffer = sendableSample.buffer
            if !self.sessionStarted {
                writer.startSession(atSourceTime: pts)
                self.sessionStarted = true
                self.segmentStartPTS = pts
            }

            if isMicrophone {
                guard let micInput = self.micAudioInput, micInput.isReadyForMoreMediaData else { return }
                if self.lastMicPTS.isValid && CMTimeCompare(pts, self.lastMicPTS) <= 0 {
                    return
                }
                if micInput.append(buffer) {
                    self.lastMicPTS = pts
                    self.hasReceivedAnyAudio = true
                }
            } else {
                guard let appInput = self.appAudioInput, appInput.isReadyForMoreMediaData else { return }
                if self.lastAppPTS.isValid && CMTimeCompare(pts, self.lastAppPTS) <= 0 {
                    return
                }
                if appInput.append(buffer) {
                    self.lastAppPTS = pts
                    self.hasReceivedAnyAudio = true
                }
            }
        }
    }
}

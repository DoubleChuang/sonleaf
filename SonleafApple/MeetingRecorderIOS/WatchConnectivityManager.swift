import Foundation
import MeetingRecorderCore
#if canImport(WatchConnectivity)
@preconcurrency import WatchConnectivity
#endif

/// Snapshot of WatchConnectivity pairing and reachability state on iPhone.
public struct WatchConnectionState: Equatable, Sendable {
    public var isSupported: Bool
    public var isPaired: Bool
    public var isWatchAppInstalled: Bool
    public var isReachable: Bool

    public init(
        isSupported: Bool = false,
        isPaired: Bool = false,
        isWatchAppInstalled: Bool = false,
        isReachable: Bool = false
    ) {
        self.isSupported = isSupported
        self.isPaired = isPaired
        self.isWatchAppInstalled = isWatchAppInstalled
        self.isReachable = isReachable
    }
}

/// Bridges Apple Watch (`WCSession`) file transfers and remote-control commands with `RecorderViewModel`.
/// Persists every incoming Watch file + sidecar `.meta.json` into `WatchInbox/` synchronously during
/// `didReceive file:` so even if iOS suspends or terminates the iPhone app immediately after delivery,
/// the recording is guaranteed to be recovered on the next launch.
public final class WatchConnectivityManager: NSObject, @unchecked Sendable {
    public var onConnectionStateChange: (@MainActor @Sendable (WatchConnectionState) -> Void)?
    public var onWatchRecordingReceived: (@MainActor @Sendable (URL, WatchRecordingTransferMetadata) -> Void)?
    public var onRemoteCommand: (@MainActor @Sendable (WatchRemoteCommand, String?) async -> WatchPhoneStatusSnapshot)?

    public let inboxDirectoryURL: URL

    public init(inboxDirectoryURL: URL? = nil) {
        if let inboxDirectoryURL {
            self.inboxDirectoryURL = inboxDirectoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.inboxDirectoryURL = appSupport
                .appendingPathComponent("MeetingRecorderStaging", isDirectory: true)
                .appendingPathComponent("WatchInbox", isDirectory: true)
        }
        super.init()
    }

    public func activate() {
        #if canImport(WatchConnectivity) && os(iOS)
        guard WCSession.isSupported() else {
            notifyState(WatchConnectionState(isSupported: false))
            return
        }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        publishCurrentSessionState(session)
        #else
        notifyState(WatchConnectionState(isSupported: false))
        #endif
    }

    public func pushPhoneStatus(_ snapshot: WatchPhoneStatusSnapshot) {
        #if canImport(WatchConnectivity) && os(iOS)
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired else { return }

        let payload = snapshot.toDictionary()
        try? session.updateApplicationContext(payload)
        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil, errorHandler: nil)
        }
        #endif
    }

    /// Scans `WatchInbox/` for any Watch audio files that arrived while the iPhone app was
    /// backgrounded or terminated before `RecorderViewModel` could import them.
    public func scanPendingInboxItems() -> [(fileURL: URL, metadata: WatchRecordingTransferMetadata)] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: inboxDirectoryURL.path),
              let entries = try? fm.contentsOfDirectory(
                at: inboxDirectoryURL,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        let audioURLs = entries
            .filter { ["m4a", "wav", "caf", "aac"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        var items: [(URL, WatchRecordingTransferMetadata)] = []
        for audioURL in audioURLs {
            let size = (try? audioURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0 else {
                removeInboxItem(audioURL)
                continue
            }
            let sidecar = sidecarURL(for: audioURL)
            let meta: WatchRecordingTransferMetadata
            if let data = try? Data(contentsOf: sidecar),
               let decoded = try? JSONDecoder().decode(WatchRecordingTransferMetadata.self, from: data) {
                meta = decoded
            } else {
                let created = (try? audioURL.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                meta = WatchRecordingTransferMetadata(
                    recordingID: audioURL.deletingPathExtension().lastPathComponent,
                    title: "AppleWatch錄音",
                    recordedAtEpoch: created.timeIntervalSince1970,
                    durationSeconds: CoreAudioSegmentStitcher.probePlayableDuration(at: audioURL),
                    sourceDevice: "AppleWatch"
                )
            }
            items.append((audioURL, meta))
        }
        return items
    }

    public func removeInboxItem(_ audioURL: URL) {
        try? FileManager.default.removeItem(at: audioURL)
        try? FileManager.default.removeItem(at: sidecarURL(for: audioURL))
    }

    private func sidecarURL(for audioURL: URL) -> URL {
        audioURL.appendingPathExtension("meta.json")
    }

    private func notifyState(_ state: WatchConnectionState) {
        let handler = onConnectionStateChange
        Task { @MainActor in
            handler?(state)
        }
    }

    #if canImport(WatchConnectivity) && os(iOS)
    private func publishCurrentSessionState(_ session: WCSession) {
        let state = WatchConnectionState(
            isSupported: WCSession.isSupported(),
            isPaired: session.isPaired,
            isWatchAppInstalled: session.isWatchAppInstalled,
            isReachable: session.isReachable
        )
        notifyState(state)
    }

    private func copyIncomingWatchFile(_ sourceURL: URL, metadata: WatchRecordingTransferMetadata) -> URL? {
        let fm = FileManager.default
        do {
            try AudioFileProtectionHelper.createProtectedDirectory(at: inboxDirectoryURL)
            let ext = sourceURL.pathExtension.isEmpty ? "m4a" : sourceURL.pathExtension
            let safeID = metadata.recordingID.replacingOccurrences(of: "/", with: "_")
            let destinationURL = inboxDirectoryURL.appendingPathComponent("\(safeID).\(ext)", isDirectory: false)
            if fm.fileExists(atPath: destinationURL.path) {
                try? fm.removeItem(at: destinationURL)
            }
            try fm.copyItem(at: sourceURL, to: destinationURL)
            AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: destinationURL)

            if let metaData = try? JSONEncoder().encode(metadata) {
                let metaURL = sidecarURL(for: destinationURL)
                try? metaData.write(to: metaURL, options: .atomic)
                AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: metaURL)
            }
            return destinationURL
        } catch {
            return nil
        }
    }
    #endif
}

#if canImport(WatchConnectivity) && os(iOS)
extension WatchConnectivityManager: WCSessionDelegate {
    public func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        publishCurrentSessionState(session)
    }

    public func sessionDidBecomeInactive(_ session: WCSession) {
        publishCurrentSessionState(session)
    }

    public func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
        publishCurrentSessionState(session)
    }

    public func sessionWatchStateDidChange(_ session: WCSession) {
        publishCurrentSessionState(session)
    }

    public func sessionReachabilityDidChange(_ session: WCSession) {
        publishCurrentSessionState(session)
    }

    public func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let metadata = WatchRecordingTransferMetadata.fromDictionary(file.metadata)
        // Must copy synchronously before this delegate callback returns, or WatchConnectivity removes the temp file.
        guard let copiedURL = copyIncomingWatchFile(file.fileURL, metadata: metadata) else {
            return
        }
        let handler = onWatchRecordingReceived
        Task { @MainActor in
            handler?(copiedURL, metadata)
        }
    }

    public func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard let rawCommand = message[WatchSyncKeys.command] as? String,
              let command = WatchRemoteCommand(rawValue: rawCommand) else {
            replyHandler([:])
            return
        }
        let title = message[WatchSyncKeys.commandTitle] as? String
        let handler = onRemoteCommand
        nonisolated(unsafe) let reply = replyHandler

        Task { @MainActor in
            if let snapshot = await handler?(command, title) {
                reply(snapshot.toDictionary())
            } else {
                reply([:])
            }
        }
    }

    public func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let rawCommand = message[WatchSyncKeys.command] as? String,
              let command = WatchRemoteCommand(rawValue: rawCommand) else {
            return
        }
        let title = message[WatchSyncKeys.commandTitle] as? String
        let handler = onRemoteCommand

        Task { @MainActor in
            _ = await handler?(command, title)
        }
    }
}
#endif

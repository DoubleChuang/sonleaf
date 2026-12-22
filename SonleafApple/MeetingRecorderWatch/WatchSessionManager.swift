import Foundation
import MeetingRecorderCore
@preconcurrency import WatchConnectivity

/// Manages WatchConnectivity transfers strictly from the isolated `WatchRecordings/Outbox/` folder
/// so active recordings in `WatchRecordings/Staging/` can NEVER be touched or deleted prematurely.
@MainActor
final class WatchSessionManager: NSObject, ObservableObject {
    @Published private(set) var isPhoneReachable: Bool = false
    @Published private(set) var phoneStatus: WatchPhoneStatusSnapshot = WatchPhoneStatusSnapshot()
    @Published private(set) var pendingLocalFileCount: Int = 0
    @Published private(set) var activeTransferCount: Int = 0
    @Published var statusMessage: String = uiText("待命")
    @Published var isSendingCommand: Bool = false

    override init() {
        super.init()
        try? AudioFileProtectionHelper.createProtectedDirectory(at: WatchAudioRecorder.outboxDirectoryURL())
        activate()
        refreshPendingCount()
    }

    func activate() {
        guard WCSession.isSupported() else {
            statusMessage = uiText("此裝置不支援連線")
            return
        }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        if session.activationState == .activated {
            isPhoneReachable = session.isReachable
            if let snapshot = WatchPhoneStatusSnapshot.fromDictionary(session.receivedApplicationContext) {
                phoneStatus = snapshot
            }
            activeTransferCount = session.outstandingFileTransfers.count
        }
    }

    func enqueueRecordingTransfer(fileURL: URL, metadata: WatchRecordingTransferMetadata) {
        saveSidecarMetadata(metadata, for: fileURL)
        refreshPendingCount()

        guard WCSession.isSupported() else {
            statusMessage = uiText("已儲存在手錶本機")
            return
        }
        let session = WCSession.default
        guard session.activationState == .activated else {
            session.activate()
            statusMessage = uiText("已暫存，連線後自動傳回 iPhone")
            return
        }

        let alreadyQueued = session.outstandingFileTransfers.contains {
            $0.file.fileURL.standardizedFileURL.path == fileURL.standardizedFileURL.path
        }
        if !alreadyQueued {
            session.transferFile(fileURL, metadata: metadata.toDictionary())
        }
        activeTransferCount = session.outstandingFileTransfers.count
        statusMessage = metadata.isMultiSegmentSession
            ? uiText("背景傳送第 {0} 段至 iPhone…", metadata.segmentIndex + 1)
            : uiText("正在傳回 iPhone…")
    }

    func retryPendingTransfers() {
        let dir = WatchAudioRecorder.outboxDirectoryURL()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            refreshPendingCount()
            return
        }

        guard WCSession.isSupported() else {
            refreshPendingCount()
            return
        }
        let session = WCSession.default
        guard session.activationState == .activated else {
            session.activate()
            refreshPendingCount()
            return
        }

        let inflightPaths = Set(session.outstandingFileTransfers.map { $0.file.fileURL.standardizedFileURL.path })
        var queued = 0

        let sortedEntries = entries
            .filter { $0.pathExtension.lowercased() == "m4a" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        for url in sortedEntries {
            if inflightPaths.contains(url.standardizedFileURL.path) {
                continue
            }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0 else {
                cleanupTransferredFile(url)
                continue
            }
            let meta = loadSidecarMetadata(for: url) ?? WatchRecordingTransferMetadata(
                recordingID: url.deletingPathExtension().lastPathComponent,
                title: "手錶會議",
                durationSeconds: max(1, CoreAudioSegmentStitcher.probePlayableDuration(at: url))
            )
            session.transferFile(url, metadata: meta.toDictionary())
            queued += 1
        }

        activeTransferCount = session.outstandingFileTransfers.count
        refreshPendingCount()
        if queued > 0 {
            statusMessage = uiText("已重新傳送 {0} 筆錄音至 iPhone", queued)
        } else if activeTransferCount > 0 {
            statusMessage = uiText("背景傳送中（{0} 筆）", activeTransferCount)
        } else {
            statusMessage = uiText("所有手錶錄音皆已同步")
        }
    }

    func sendRemoteCommand(_ command: WatchRemoteCommand) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else {
            session.activate()
            if command != .requestStatus {
                statusMessage = uiText("連線中，請稍後再試")
            }
            return
        }
        guard session.isReachable else {
            if command != .requestStatus {
                statusMessage = uiText("請先開啟 iPhone 上的 Sonleaf")
            }
            return
        }

        if command != .requestStatus {
            isSendingCommand = true
        }
        let payload: [String: Any] = [WatchSyncKeys.command: command.rawValue]
        Self.dispatchWatchMessage(
            session,
            payload: payload,
            onReply: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSendingCommand = false
                    if let snapshot {
                        self.phoneStatus = snapshot
                        if !snapshot.lastStatusMessage.isEmpty {
                            self.statusMessage = snapshot.lastStatusMessage
                        }
                    }
                }
            },
            onError: { [weak self] errorDescription in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSendingCommand = false
                    if command != .requestStatus {
                        self.statusMessage = uiText("連線 iPhone 失敗：{0}", errorDescription)
                    }
                }
            }
        )
    }

    /// Must remain `nonisolated` so Swift 6 (`SE-0423`) does not infer `@MainActor` isolation on the
    /// Objective-C `replyHandler` / `errorHandler` blocks, which `WatchConnectivity` invokes on a
    /// background `NSOperationQueue (QOS: UTILITY)`.
    nonisolated private static func dispatchWatchMessage(
        _ session: WCSession,
        payload: [String: Any],
        onReply: @escaping @Sendable (WatchPhoneStatusSnapshot?) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        session.sendMessage(
            payload,
            replyHandler: { reply in
                let snapshot = WatchPhoneStatusSnapshot.fromDictionary(reply)
                onReply(snapshot)
            },
            errorHandler: { error in
                onError(error.localizedDescription)
            }
        )
    }

    func refreshPendingCount() {
        let dir = WatchAudioRecorder.outboxDirectoryURL()
        let entries = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        pendingLocalFileCount = entries.filter { $0.pathExtension.lowercased() == "m4a" }.count
        if WCSession.isSupported(), WCSession.default.activationState == .activated {
            activeTransferCount = WCSession.default.outstandingFileTransfers.count
        }
    }

    private func sidecarURL(for audioURL: URL) -> URL {
        audioURL.appendingPathExtension("meta.json")
    }

    private func saveSidecarMetadata(_ metadata: WatchRecordingTransferMetadata, for audioURL: URL) {
        if let data = try? JSONEncoder().encode(metadata) {
            let url = sidecarURL(for: audioURL)
            try? data.write(to: url, options: .atomic)
            AudioFileProtectionHelper.markAccessibleAfterFirstUnlock(at: url)
        }
    }

    private func loadSidecarMetadata(for audioURL: URL) -> WatchRecordingTransferMetadata? {
        guard let data = try? Data(contentsOf: sidecarURL(for: audioURL)) else { return nil }
        return try? JSONDecoder().decode(WatchRecordingTransferMetadata.self, from: data)
    }

    private func cleanupTransferredFile(_ fileURL: URL) {
        // Double-check we only ever delete files inside Outbox/, never Staging/
        let outboxPrefix = WatchAudioRecorder.outboxDirectoryURL().standardizedFileURL.path
        guard fileURL.standardizedFileURL.path.hasPrefix(outboxPrefix) else { return }
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: sidecarURL(for: fileURL))
        refreshPendingCount()
    }
}

extension WatchSessionManager: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let isActivated = (activationState == .activated)
        let reachable = isActivated ? session.isReachable : false
        let contextSnapshot = isActivated ? WatchPhoneStatusSnapshot.fromDictionary(session.receivedApplicationContext) : nil
        let transferCount = isActivated ? session.outstandingFileTransfers.count : 0
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPhoneReachable = reachable
            self.activeTransferCount = transferCount
            if let contextSnapshot {
                self.phoneStatus = contextSnapshot
            }
            if isActivated {
                self.refreshPendingCount()
                if self.pendingLocalFileCount > 0 {
                    self.retryPendingTransfers()
                }
                if reachable {
                    self.sendRemoteCommand(.requestStatus)
                }
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.activationState == .activated ? session.isReachable : false
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPhoneReachable = reachable
            if reachable {
                self.sendRemoteCommand(.requestStatus)
                if self.pendingLocalFileCount > 0 {
                    self.retryPendingTransfers()
                }
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let snapshot = WatchPhoneStatusSnapshot.fromDictionary(applicationContext) else { return }
        Task { @MainActor [weak self] in
            self?.phoneStatus = snapshot
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let snapshot = WatchPhoneStatusSnapshot.fromDictionary(message) else { return }
        Task { @MainActor [weak self] in
            self?.phoneStatus = snapshot
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let snapshot = WatchPhoneStatusSnapshot.fromDictionary(message)
        replyHandler([:])
        if let snapshot {
            Task { @MainActor [weak self] in
                self?.phoneStatus = snapshot
            }
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let fileURL = fileTransfer.file.fileURL
        let transferErrorDescription = error?.localizedDescription
        let remaining = session.activationState == .activated ? session.outstandingFileTransfers.count : 0
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.activeTransferCount = remaining
            if let transferErrorDescription {
                self.statusMessage = uiText("傳回失敗（已保留）：{0}", transferErrorDescription)
                self.refreshPendingCount()
            } else {
                self.cleanupTransferredFile(fileURL)
                self.statusMessage = remaining > 0
                    ? uiText("已傳回一段，尚有 {0} 段同步中…", remaining)
                    : uiText("已傳回 iPhone 並自動同步")
            }
        }
    }
}

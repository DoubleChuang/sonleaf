import Foundation

public struct AppGroupStorage: Sendable {
    public static let appGroupIdentifier = "group.dev.olk.sonleaf"
    public static let broadcastExtensionBundleIdentifier = "dev.olk.sonleaf.broadcast"
    public static let recordingsSubdirectory = "Recordings"
    public static let broadcastStatusFileName = "broadcast-status.json"
    public static let exportLedgerFileName = "exported-recordings.json"
    public static let pendingMetadataFileName = "pending-recording-metadata.json"

    private let containerURL: URL?

    public init(containerURL: URL? = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: AppGroupStorage.appGroupIdentifier
    )) {
        self.containerURL = containerURL
    }

    public var recordingsDirectoryURL: URL? {
        containerURL?.appendingPathComponent(Self.recordingsSubdirectory, isDirectory: true)
    }

    public var broadcastStatusURL: URL? {
        containerURL?.appendingPathComponent(Self.broadcastStatusFileName, isDirectory: false)
    }

    public var exportLedgerURL: URL? {
        containerURL?.appendingPathComponent(Self.exportLedgerFileName, isDirectory: false)
    }

    public var pendingMetadataURL: URL? {
        containerURL?.appendingPathComponent(Self.pendingMetadataFileName, isDirectory: false)
    }

    /// Ensures the shared `Recordings/` folder exists in the App Group container (or custom test directory).
    @discardableResult
    public func ensureRecordingsDirectory() throws -> URL {
        guard let dir = recordingsDirectoryURL else {
            throw AppGroupStorageError.containerUnavailable(Self.appGroupIdentifier)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Creates a temporary file URL inside the shared container for ReplayKit `.m4a.tmp` writing.
    /// Automatically inherits user-typed meeting topic & app from `pending-recording-metadata.json` when omitted.
    public func makeTemporaryBroadcastURL(
        title: String? = nil,
        meetingApp: SupportedMeetingApp? = nil,
        date: Date = Date()
    ) throws -> (tempURL: URL, finalURL: URL) {
        let dir = try ensureRecordingsDirectory()
        let pending = readPendingMetadata()
        let explicitTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pendingTitle = pending?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = !explicitTitle.isEmpty
            ? explicitTitle
            : (!pendingTitle.isEmpty ? pendingTitle : "iPhone_ReplayKit")
        let resolvedApp = meetingApp ?? pending?.meetingApp

        let finalName = RecordingNaming.makeRecordingFileName(
            title: resolvedTitle,
            meetingApp: resolvedApp,
            sourceMode: .internalReplayKit,
            date: date,
            fileExtension: "m4a"
        )
        let finalURL = dir.appendingPathComponent(finalName, isDirectory: false)
        let tempURL = dir.appendingPathComponent(finalName + ".tmp", isDirectory: false)
        return (tempURL, finalURL)
    }

    /// Scans the shared `Recordings/` folder (or a specified directory) for finalized `.m4a` files,
    /// ignoring `.tmp`, `.part`, dotfiles, and 0-byte incomplete files.
    public func scanFinalizedRecordings(
        in directoryURL: URL? = nil,
        isAppGroupSource: Bool = true
    ) -> [RecordingItem] {
        guard let targetDir = directoryURL ?? recordingsDirectoryURL else {
            return []
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: targetDir.path) else {
            return []
        }

        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]
        guard let entries = try? fm.contentsOfDirectory(
            at: targetDir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let allowedExtensions = Set(["m4a", "wav", "caf", "aac"])
        var items: [RecordingItem] = []

        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix(".") || name.hasPrefix("._") { continue }
            let lower = name.lowercased()
            if lower.hasSuffix(".tmp") || lower.hasSuffix(".part") || lower.hasSuffix(".crdownload") {
                continue
            }
            let ext = url.pathExtension.lowercased()
            guard allowedExtensions.contains(ext) else { continue }

            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }
            let sizeBytes = Int64(values?.fileSize ?? 0)
            guard sizeBytes > 0 else { continue }

            let createdAt = values?.creationDate ?? values?.contentModificationDate ?? Date()
            let sourceMode = RecordingItem.inferSourceMode(from: name)
            items.append(RecordingItem(
                fileName: name,
                filePath: url.path,
                sourceMode: sourceMode,
                createdAt: createdAt,
                fileSizeBytes: sizeBytes,
                durationSeconds: 0,
                exportStatus: .pending,
                isFromAppGroup: isAppGroupSource
            ))
        }

        return items.sorted { $0.createdAt > $1.createdAt }
    }

    /// Persists finalized broadcast status for UI display when the user switches back to the main app.
    public func writeBroadcastStatus(_ status: BroadcastSessionStatus) {
        guard let url = broadcastStatusURL else { return }
        if let data = try? JSONEncoder().encode(status) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func readBroadcastStatus() -> BroadcastSessionStatus? {
        guard let url = broadcastStatusURL,
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(BroadcastSessionStatus.self, from: data)
    }

    public func loadExportedMap() -> [String: String] {
        guard let url = exportLedgerURL,
              let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return map
    }

    public func recordExport(fileName: String, destinationName: String) {
        guard let url = exportLedgerURL else { return }
        var map = loadExportedMap()
        map[fileName] = destinationName
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func writePendingMetadata(_ metadata: PendingRecordingMetadata) {
        guard let url = pendingMetadataURL else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(metadata) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func readPendingMetadata() -> PendingRecordingMetadata? {
        guard let url = pendingMetadataURL,
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(PendingRecordingMetadata.self, from: data)
    }
}

public struct PendingRecordingMetadata: Codable, Equatable, Sendable {
    public let title: String
    public let meetingApp: SupportedMeetingApp
    public let updatedAt: Date

    public init(
        title: String,
        meetingApp: SupportedMeetingApp = .other,
        updatedAt: Date = Date()
    ) {
        self.title = title
        self.meetingApp = meetingApp
        self.updatedAt = updatedAt
    }
}

public struct BroadcastSessionStatus: Codable, Equatable, Sendable {
    public let isBroadcasting: Bool
    public let updatedAt: Date
    public let lastFinalizedFileName: String?
    public let lastErrorMessage: String?

    public init(
        isBroadcasting: Bool,
        updatedAt: Date = Date(),
        lastFinalizedFileName: String? = nil,
        lastErrorMessage: String? = nil
    ) {
        self.isBroadcasting = isBroadcasting
        self.updatedAt = updatedAt
        self.lastFinalizedFileName = lastFinalizedFileName
        self.lastErrorMessage = lastErrorMessage
    }
}

public enum AppGroupStorageError: Error, LocalizedError, Equatable {
    case containerUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .containerUnavailable(let identifier):
            return uiText("無法存取 App Group 共享空間 ({0})，請確認 Xcode Signing & Capabilities 已啟用相同 App Group。", identifier)
        }
    }
}

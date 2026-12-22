import MeetingRecorderCore
import Foundation

public struct TrashedRecordingItem: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let fileName: String
    public let title: String
    public let dateString: String
    public let timeString: String?
    public let sourceTag: String
    public let fileSizeBytes: Int64
    public let durationSeconds: Double
    public let originalRelativePath: String
    public let trashedAudioFileName: String
    public let trashedScreenVideoFileName: String?
    public let trashedSlidesDirectoryName: String?
    public let trashedSlidesManifestFileName: String?
    public let deletedAt: Date
    public let expiresAt: Date

    public init(
        id: String,
        fileName: String,
        title: String,
        dateString: String,
        timeString: String?,
        sourceTag: String,
        fileSizeBytes: Int64,
        durationSeconds: Double,
        originalRelativePath: String,
        trashedAudioFileName: String,
        trashedScreenVideoFileName: String? = nil,
        trashedSlidesDirectoryName: String? = nil,
        trashedSlidesManifestFileName: String? = nil,
        deletedAt: Date,
        expiresAt: Date
    ) {
        self.id = id
        self.fileName = fileName
        self.title = title
        self.dateString = dateString
        self.timeString = timeString
        self.sourceTag = sourceTag
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
        self.originalRelativePath = originalRelativePath
        self.trashedAudioFileName = trashedAudioFileName
        self.trashedScreenVideoFileName = trashedScreenVideoFileName
        self.trashedSlidesDirectoryName = trashedSlidesDirectoryName
        self.trashedSlidesManifestFileName = trashedSlidesManifestFileName
        self.deletedAt = deletedAt
        self.expiresAt = expiresAt
    }

    public func isExpired(now: Date = Date()) -> Bool {
        now >= expiresAt
    }

    public func remainingDays(now: Date = Date()) -> Int {
        let remaining = expiresAt.timeIntervalSince(now)
        if remaining <= 0 { return 0 }
        let days = Int(ceil(remaining / 86_400.0))
        return min(RecordingTrashManager.retentionDays, max(1, days))
    }

    public func trashedFolderURL(storageRoot: URL) -> URL {
        RecordingTrashManager.trashRootURL(storageRoot: storageRoot)
            .appendingPathComponent(id, isDirectory: true)
    }

    public func trashedAudioURL(storageRoot: URL) -> URL {
        trashedFolderURL(storageRoot: storageRoot)
            .appendingPathComponent(trashedAudioFileName, isDirectory: false)
    }

    public var sourceBadgeLabel: String {
        switch sourceTag.lowercased() {
        case "internal": return uiText("電腦內部")
        case "external": return uiText("外部麥克風")
        case "both": return uiText("雙軌混音")
        case "iphone_internal": return uiText("iPhone 內部")
        case "iphone_external", "iphone_mic": return uiText("iPhone 錄音")
        default: return uiText("會議錄音")
        }
    }

    public var sourceSymbolName: String {
        switch sourceTag.lowercased() {
        case "internal": return "desktopcomputer"
        case "external": return "mic.fill"
        case "both": return "person.wave.2.fill"
        case "iphone_internal", "iphone_external", "iphone_mic": return "iphone"
        default: return "waveform"
        }
    }

    public var formattedDateTime: String {
        if let t = timeString, !t.isEmpty {
            return "\(dateString) \(t)"
        }
        return dateString
    }

    public var formattedDeletedAt: String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Hong_Kong") ?? .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: deletedAt)
    }

    public var formattedDuration: String {
        guard durationSeconds > 0 else { return "--:--" }
        let total = Int(durationSeconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    public var formattedFileSize: String {
        let mb = Double(fileSizeBytes) / 1_000_000.0
        if mb >= 1.0 {
            return String(format: "%.2f MB", mb)
        }
        let kb = max(1, fileSizeBytes / 1_000)
        return "\(kb) KB"
    }
}

private struct TrashManifest: Codable {
    var version: Int = 1
    var items: [TrashedRecordingItem] = []
}

public enum RecordingTrashError: Error, LocalizedError, Sendable {
    case sourceFileMissing(String)
    case trashedFileMissing(String)

    public var errorDescription: String? {
        switch self {
        case .sourceFileMissing(let name):
            return uiText("找不到要移至垃圾桶的錄音檔：{0}", name)
        case .trashedFileMissing(let name):
            return uiText("垃圾桶中的錄音檔已遺失，無法還原：{0}", name)
        }
    }
}

/// Manages soft-deleted meeting recordings inside a hidden `.RecentlyDeleted/` folder under the
/// active storage root (so Google Drive watchers and library scanners ignore trashed items).
/// Items not manually restored or deleted are automatically permanently purged after 30 days.
public enum RecordingTrashManager {
    public static let trashDirectoryName = ".RecentlyDeleted"
    public static let manifestFileName = "trash-manifest.json"
    public static let retentionDays = 30
    public static let retentionSeconds: TimeInterval = TimeInterval(retentionDays) * 86_400.0

    public static func trashRootURL(storageRoot: URL) -> URL {
        storageRoot.appendingPathComponent(trashDirectoryName, isDirectory: true)
    }

    public static func manifestURL(storageRoot: URL) -> URL {
        trashRootURL(storageRoot: storageRoot).appendingPathComponent(manifestFileName, isDirectory: false)
    }

    private static func loadManifest(storageRoot: URL) -> TrashManifest {
        let url = manifestURL(storageRoot: storageRoot)
        guard let data = try? Data(contentsOf: url) else {
            return TrashManifest()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(TrashManifest.self, from: data)) ?? TrashManifest()
    }

    private static func saveManifest(_ manifest: TrashManifest, storageRoot: URL) throws {
        let root = trashRootURL(storageRoot: storageRoot)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        try data.write(to: manifestURL(storageRoot: storageRoot), options: .atomic)
    }

    /// Moves a recording (and any companion screen video/slides) into `.RecentlyDeleted/<id>/`.
    @discardableResult
    public static func moveToTrash(
        _ item: ArchivedRecordingItem,
        storageRoot: URL,
        now: Date = Date()
    ) throws -> TrashedRecordingItem {
        let fm = FileManager.default
        guard fm.fileExists(atPath: item.fileURL.path) else {
            throw RecordingTrashError.sourceFileMissing(item.fileName)
        }

        let id = UUID().uuidString
        let itemDir = trashRootURL(storageRoot: storageRoot).appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: itemDir, withIntermediateDirectories: true)

        let destAudio = itemDir.appendingPathComponent(item.fileName, isDirectory: false)
        try fm.moveItem(at: item.fileURL, to: destAudio)

        var trashedVideoName: String? = nil
        if let videoURL = item.screenVideoURL, fm.fileExists(atPath: videoURL.path) {
            let destVideo = itemDir.appendingPathComponent(videoURL.lastPathComponent, isDirectory: false)
            if (try? fm.moveItem(at: videoURL, to: destVideo)) != nil {
                trashedVideoName = videoURL.lastPathComponent
            }
        }

        var trashedSlidesDirName: String? = nil
        if let slidesDir = item.slidesDirectoryURL, fm.fileExists(atPath: slidesDir.path) {
            let destSlides = itemDir.appendingPathComponent(slidesDir.lastPathComponent, isDirectory: true)
            if (try? fm.moveItem(at: slidesDir, to: destSlides)) != nil {
                trashedSlidesDirName = slidesDir.lastPathComponent
            }
        }

        var trashedManifestName: String? = nil
        if let manifestURL = item.slidesManifestURL, fm.fileExists(atPath: manifestURL.path) {
            let destManifest = itemDir.appendingPathComponent(manifestURL.lastPathComponent, isDirectory: false)
            if (try? fm.moveItem(at: manifestURL, to: destManifest)) != nil {
                trashedManifestName = manifestURL.lastPathComponent
            }
        }

        let trashed = TrashedRecordingItem(
            id: id,
            fileName: item.fileName,
            title: item.title,
            dateString: item.dateString,
            timeString: item.timeString,
            sourceTag: item.sourceTag,
            fileSizeBytes: item.fileSizeBytes,
            durationSeconds: item.durationSeconds,
            originalRelativePath: item.relativePath,
            trashedAudioFileName: item.fileName,
            trashedScreenVideoFileName: trashedVideoName,
            trashedSlidesDirectoryName: trashedSlidesDirName,
            trashedSlidesManifestFileName: trashedManifestName,
            deletedAt: now,
            expiresAt: now.addingTimeInterval(retentionSeconds)
        )

        var manifest = loadManifest(storageRoot: storageRoot)
        manifest.items.removeAll { $0.id == id }
        manifest.items.insert(trashed, at: 0)
        try saveManifest(manifest, storageRoot: storageRoot)
        return trashed
    }

    /// Restores a trashed recording (and any companion screen/slides artifacts) back to its original path.
    /// Uses collision-safe `_v2` naming if another recording already occupies the original path.
    @discardableResult
    public static func restore(
        _ trashed: TrashedRecordingItem,
        storageRoot: URL
    ) throws -> URL {
        let fm = FileManager.default
        let itemDir = trashed.trashedFolderURL(storageRoot: storageRoot)
        let sourceAudio = trashed.trashedAudioURL(storageRoot: storageRoot)
        guard fm.fileExists(atPath: sourceAudio.path) else {
            // Remove broken manifest entry so UI stays clean
            var manifest = loadManifest(storageRoot: storageRoot)
            manifest.items.removeAll { $0.id == trashed.id }
            try? saveManifest(manifest, storageRoot: storageRoot)
            throw RecordingTrashError.trashedFileMissing(trashed.fileName)
        }

        let relTrimmed = trashed.originalRelativePath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetCandidate = relTrimmed.isEmpty
            ? storageRoot.appendingPathComponent(trashed.fileName, isDirectory: false)
            : storageRoot.appendingPathComponent(relTrimmed, isDirectory: false)
        let targetParent = targetCandidate.deletingLastPathComponent()
        try fm.createDirectory(at: targetParent, withIntermediateDirectories: true)

        let restoredAudioURL = uniqueDestinationURL(for: targetCandidate)
        try fm.moveItem(at: sourceAudio, to: restoredAudioURL)

        if let videoName = trashed.trashedScreenVideoFileName {
            let srcVideo = itemDir.appendingPathComponent(videoName, isDirectory: false)
            if fm.fileExists(atPath: srcVideo.path) {
                let dstVideo = uniqueDestinationURL(for: targetParent.appendingPathComponent(videoName, isDirectory: false))
                try? fm.moveItem(at: srcVideo, to: dstVideo)
            }
        }
        if let slidesName = trashed.trashedSlidesDirectoryName {
            let srcSlides = itemDir.appendingPathComponent(slidesName, isDirectory: true)
            if fm.fileExists(atPath: srcSlides.path) {
                let dstSlides = uniqueDestinationURL(for: targetParent.appendingPathComponent(slidesName, isDirectory: true))
                try? fm.moveItem(at: srcSlides, to: dstSlides)
            }
        }
        if let slidesManifestName = trashed.trashedSlidesManifestFileName {
            let srcManifest = itemDir.appendingPathComponent(slidesManifestName, isDirectory: false)
            if fm.fileExists(atPath: srcManifest.path) {
                let dstManifest = uniqueDestinationURL(for: targetParent.appendingPathComponent(slidesManifestName, isDirectory: false))
                try? fm.moveItem(at: srcManifest, to: dstManifest)
            }
        }

        try? fm.removeItem(at: itemDir)

        var manifest = loadManifest(storageRoot: storageRoot)
        manifest.items.removeAll { $0.id == trashed.id }
        try saveManifest(manifest, storageRoot: storageRoot)
        return restoredAudioURL
    }

    /// Permanently deletes a single trashed recording and all of its companion artifacts.
    public static func permanentlyDelete(
        _ trashed: TrashedRecordingItem,
        storageRoot: URL
    ) throws {
        let fm = FileManager.default
        let itemDir = trashed.trashedFolderURL(storageRoot: storageRoot)
        if fm.fileExists(atPath: itemDir.path) {
            try fm.removeItem(at: itemDir)
        }
        var manifest = loadManifest(storageRoot: storageRoot)
        manifest.items.removeAll { $0.id == trashed.id }
        try saveManifest(manifest, storageRoot: storageRoot)
    }

    /// Permanently deletes all items currently in the Trash.
    @discardableResult
    public static func emptyTrash(storageRoot: URL) throws -> Int {
        let fm = FileManager.default
        let manifest = loadManifest(storageRoot: storageRoot)
        let count = manifest.items.count
        let root = trashRootURL(storageRoot: storageRoot)
        if let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent != manifestFileName {
                try? fm.removeItem(at: entry)
            }
        }
        try saveManifest(TrashManifest(), storageRoot: storageRoot)
        return count
    }

    /// Automatically permanently removes any trashed recordings older than 30 days.
    @discardableResult
    public static func purgeExpired(storageRoot: URL, now: Date = Date()) -> Int {
        let fm = FileManager.default
        let root = trashRootURL(storageRoot: storageRoot)
        guard fm.fileExists(atPath: root.path) else { return 0 }

        var manifest = loadManifest(storageRoot: storageRoot)
        var kept: [TrashedRecordingItem] = []
        var purgedCount = 0

        for item in manifest.items {
            let audioExists = fm.fileExists(atPath: item.trashedAudioURL(storageRoot: storageRoot).path)
            if item.isExpired(now: now) || !audioExists {
                let itemDir = item.trashedFolderURL(storageRoot: storageRoot)
                try? fm.removeItem(at: itemDir)
                if item.isExpired(now: now) {
                    purgedCount += 1
                }
            } else {
                kept.append(item)
            }
        }

        if kept.count != manifest.items.count {
            manifest.items = kept
            try? saveManifest(manifest, storageRoot: storageRoot)
        }

        // Clean up any orphaned subdirectories older than retention period
        let activeIDs = Set(kept.map(\.id))
        if let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) {
            for entry in entries {
                let name = entry.lastPathComponent
                if name == manifestFileName || activeIDs.contains(name) { continue }
                let mtime = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
                if now.timeIntervalSince(mtime) >= retentionSeconds {
                    try? fm.removeItem(at: entry)
                    purgedCount += 1
                }
            }
        }

        return purgedCount
    }

    /// Purges expired items (>= 30 days) and returns remaining trashed recordings sorted newest-deleted first.
    public static func listTrashed(storageRoot: URL, now: Date = Date()) -> [TrashedRecordingItem] {
        _ = purgeExpired(storageRoot: storageRoot, now: now)
        let manifest = loadManifest(storageRoot: storageRoot)
        let fm = FileManager.default
        return manifest.items
            .filter { fm.fileExists(atPath: $0.trashedAudioURL(storageRoot: storageRoot).path) }
            .sorted { $0.deletedAt > $1.deletedAt }
    }

    private static func uniqueDestinationURL(for desired: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: desired.path) {
            return desired
        }
        let parent = desired.deletingLastPathComponent()
        let ext = desired.pathExtension
        let stem = ext.isEmpty ? desired.lastPathComponent : desired.deletingPathExtension().lastPathComponent
        var version = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem)_v\(version)" : "\(stem)_v\(version).\(ext)"
            let candidate = parent.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            version += 1
        }
    }
}

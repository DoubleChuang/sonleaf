import MeetingRecorderCore
import CryptoKit
import Foundation

public enum AudioStoragePreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case appDocuments
    case iCloudDrive
    case googleDriveSync
    case customFolder

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appDocuments:
            return uiText("App 檔案空間（預設）")
        case .iCloudDrive:
            return uiText("iCloud Drive 資料夾")
        case .googleDriveSync:
            return uiText("Google Drive 同步資料夾")
        case .customFolder:
            return uiText("自訂本機資料夾")
        }
    }

    public var summaryDescription: String {
        switch self {
        case .appDocuments:
            return uiText("儲存在應用程式專屬的檔案空間中，無須額外授權即可穩定存取。")
        case .iCloudDrive:
            return uiText("選擇您的 iCloud Drive 資料夾，跨裝置自動同步錄音檔。")
        case .googleDriveSync:
            return uiText("選擇 Google Drive 桌面或檔案 App 同步資料夾進行自動備份。")
        case .customFolder:
            return uiText("選擇電腦或裝置上的任何指定資料夾儲存錄音。")
        }
    }
}

public struct AudioStorageConfig: Codable, Equatable, Sendable {
    /// Localize only the built-in location. Folder names belong to the user.
    public var interfaceName: String {
        activePreset == .appDocuments ? activePreset.displayName : displayName
    }

    public var activePreset: AudioStoragePreset
    public var displayName: String
    public var archiveByDateSubfolders: Bool
    public var bookmarkData: Data?

    public init(
        activePreset: AudioStoragePreset = .appDocuments,
        displayName: String = "App 檔案空間（預設）",
        archiveByDateSubfolders: Bool = true,
        bookmarkData: Data? = nil
    ) {
        self.activePreset = activePreset
        self.displayName = displayName
        self.archiveByDateSubfolders = archiveByDateSubfolders
        self.bookmarkData = bookmarkData
    }
}

public struct SavedAudioArchiveResult: Equatable, Sendable {
    public let finalURL: URL
    public let fileName: String
    public let relativeSubpath: String
    public let sha256: String
    public let byteSize: Int64
    public let usedFallbackToAppDocuments: Bool
    public let warningMessage: String?

    public init(
        finalURL: URL,
        fileName: String,
        relativeSubpath: String,
        sha256: String,
        byteSize: Int64,
        usedFallbackToAppDocuments: Bool,
        warningMessage: String?
    ) {
        self.finalURL = finalURL
        self.fileName = fileName
        self.relativeSubpath = relativeSubpath
        self.sha256 = sha256
        self.byteSize = byteSize
        self.usedFallbackToAppDocuments = usedFallbackToAppDocuments
        self.warningMessage = warningMessage
    }
}

public struct StoredAudioItem: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let fileName: String
    public let fileURL: URL
    public let relativePath: String
    public let fileSizeBytes: Int64
    public let createdAt: Date
    public let preset: AudioStoragePreset

    public init(
        id: String? = nil,
        fileName: String,
        fileURL: URL,
        relativePath: String,
        fileSizeBytes: Int64,
        createdAt: Date,
        preset: AudioStoragePreset
    ) {
        self.id = id ?? fileURL.path
        self.fileName = fileName
        self.fileURL = fileURL
        self.relativePath = relativePath
        self.fileSizeBytes = fileSizeBytes
        self.createdAt = createdAt
        self.preset = preset
    }
}

public protocol BookmarkResolving: Sendable {
    func createBookmark(for url: URL) throws -> Data
    func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool)
    func startAccessing(_ url: URL) -> Bool
    func stopAccessing(_ url: URL)
}

public struct DefaultBookmarkResolver: BookmarkResolving {
    public init() {}

    public func createBookmark(for url: URL) throws -> Data {
        #if os(macOS)
        return try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #else
        return try url.bookmarkData(
            options: [.minimalBookmark],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #endif
    }

    public func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool) {
        var isStale = false
        #if os(macOS)
        let url = try URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #else
        let url = try URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #endif
        return (url, isStale)
    }

    public func startAccessing(_ url: URL) -> Bool {
        url.startAccessingSecurityScopedResource()
    }

    public func stopAccessing(_ url: URL) {
        url.stopAccessingSecurityScopedResource()
    }
}

public final class AudioStorageManager: @unchecked Sendable {
    public static let defaultUserDefaultsKey = "dev.olk.sonleaf.audioStorageConfig.v1"

    private let appDocumentsRootURL: URL
    private let userDefaults: UserDefaults
    private let defaultsKey: String
    private let bookmarkResolver: any BookmarkResolving
    private let lock = NSLock()
    private let writeLock = NSLock()

    public init(
        appDocumentsRootURL: URL? = nil,
        userDefaults: UserDefaults = .standard,
        defaultsKey: String = AudioStorageManager.defaultUserDefaultsKey,
        bookmarkResolver: any BookmarkResolving = DefaultBookmarkResolver()
    ) {
        if let appDocumentsRootURL {
            self.appDocumentsRootURL = appDocumentsRootURL
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.appDocumentsRootURL = docs.appendingPathComponent("Recordings", isDirectory: true)
        }
        self.userDefaults = userDefaults
        self.defaultsKey = defaultsKey
        self.bookmarkResolver = bookmarkResolver
    }

    public var defaultDocumentsDirectoryURL: URL {
        appDocumentsRootURL
    }

    public func loadConfig() -> AudioStorageConfig {
        lock.lock()
        defer { lock.unlock() }
        guard let data = userDefaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(AudioStorageConfig.self, from: data)
        else {
            return AudioStorageConfig()
        }
        return decoded
    }

    public func saveConfig(_ config: AudioStorageConfig) throws {
        let data = try JSONEncoder().encode(config)
        lock.lock()
        defer { lock.unlock() }
        userDefaults.set(data, forKey: defaultsKey)
    }

    @discardableResult
    public func switchDestination(
        preset: AudioStoragePreset,
        folderURL: URL? = nil,
        displayName: String? = nil,
        archiveByDateSubfolders: Bool? = nil
    ) throws -> AudioStorageConfig {
        let current = loadConfig()
        let keepSubfolders = archiveByDateSubfolders ?? current.archiveByDateSubfolders

        if preset == .appDocuments {
            try FileManager.default.createDirectory(at: appDocumentsRootURL, withIntermediateDirectories: true)
            try verifyDirectoryWritable(at: appDocumentsRootURL)
            let updated = AudioStorageConfig(
                activePreset: .appDocuments,
                displayName: displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? displayName!
                    : preset.displayName,
                archiveByDateSubfolders: keepSubfolders,
                bookmarkData: nil
            )
            try saveConfig(updated)
            return updated
        }

        guard let folderURL else {
            throw AppStoreError.invalidInput(uiText("請先選擇要儲存錄音檔的資料夾。"))
        }

        let didStart = bookmarkResolver.startAccessing(folderURL)
        defer {
            if didStart {
                bookmarkResolver.stopAccessing(folderURL)
            }
        }

        try verifyDirectoryWritable(at: folderURL)
        let bookmark = try bookmarkResolver.createBookmark(for: folderURL)
        let resolvedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalDisplayName = (resolvedName?.isEmpty == false) ? resolvedName! : folderURL.lastPathComponent

        let updated = AudioStorageConfig(
            activePreset: preset,
            displayName: finalDisplayName,
            archiveByDateSubfolders: keepSubfolders,
            bookmarkData: bookmark
        )
        try saveConfig(updated)
        return updated
    }

    public func withScopedDirectoryAccess<T>(_ body: (URL) throws -> T) throws -> T {
        let config = loadConfig()
        if config.activePreset == .appDocuments {
            try FileManager.default.createDirectory(at: appDocumentsRootURL, withIntermediateDirectories: true)
            return try body(appDocumentsRootURL)
        }

        guard let bookmarkData = config.bookmarkData else {
            throw AppStoreError.storagePermissionDenied(uiText("尚未取得「{0}」的資料夾授權書籤。", config.displayName))
        }

        let resolved: (url: URL, isStale: Bool)
        do {
            resolved = try bookmarkResolver.resolveBookmark(bookmarkData)
        } catch {
            throw AppStoreError.storagePermissionDenied(uiText("無法解析「{0}」的資料夾授權：{1}", config.displayName, error.localizedDescription))
        }

        let didStart = bookmarkResolver.startAccessing(resolved.url)
        defer {
            if didStart {
                bookmarkResolver.stopAccessing(resolved.url)
            }
        }

        if resolved.isStale, let refreshed = try? bookmarkResolver.createBookmark(for: resolved.url) {
            var updated = config
            updated.bookmarkData = refreshed
            try? saveConfig(updated)
        }

        return try body(resolved.url)
    }

    public func withScopedDirectoryAccess<T: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: (URL) async throws -> T
    ) async throws -> T {
        let config = loadConfig()
        if config.activePreset == .appDocuments {
            try FileManager.default.createDirectory(at: appDocumentsRootURL, withIntermediateDirectories: true)
            return try await body(appDocumentsRootURL)
        }

        guard let bookmarkData = config.bookmarkData else {
            throw AppStoreError.storagePermissionDenied(uiText("尚未取得「{0}」的資料夾授權書籤。", config.displayName))
        }

        let resolved: (url: URL, isStale: Bool)
        do {
            resolved = try bookmarkResolver.resolveBookmark(bookmarkData)
        } catch {
            throw AppStoreError.storagePermissionDenied(uiText("無法解析「{0}」的資料夾授權：{1}", config.displayName, error.localizedDescription))
        }

        let didStart = bookmarkResolver.startAccessing(resolved.url)
        defer {
            if didStart {
                bookmarkResolver.stopAccessing(resolved.url)
            }
        }

        if resolved.isStale, let refreshed = try? bookmarkResolver.createBookmark(for: resolved.url) {
            var updated = config
            updated.bookmarkData = refreshed
            try? saveConfig(updated)
        }

        return try await body(resolved.url)
    }

    public func saveAudioFile(
        from stagingURL: URL,
        title: String,
        sourceTag: String,
        date: Date = Date()
    ) throws -> SavedAudioArchiveResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagingURL.path) else {
            throw AppStoreError.invalidInput(uiText("找不到暫存錄音檔案：{0}", stagingURL.lastPathComponent))
        }

        let (sha256Hex, byteSize) = try computeSHA256AndSize(of: stagingURL)
        guard byteSize > 0 else {
            throw AppStoreError.invalidInput(uiText("暫存錄音檔案為空（0 位元組），已中止封存。"))
        }

        let config = loadConfig()
        let fileExtension = stagingURL.pathExtension.isEmpty ? "m4a" : stagingURL.pathExtension.lowercased()
        let preferredName = Self.makeHKTFileName(
            title: title,
            sourceTag: sourceTag,
            date: date,
            fileExtension: fileExtension
        )
        let dateSubpath = config.archiveByDateSubfolders ? Self.hktArchiveSubpath(for: date) : ""

        if config.activePreset == .appDocuments {
            let saved = try writeAudioAtomically(
                from: stagingURL,
                toRoot: appDocumentsRootURL,
                preferredSubpath: dateSubpath,
                preferredFileName: preferredName,
                allowSubfolderFallback: false,
                expectedSHA256: sha256Hex,
                expectedByteSize: byteSize
            )
            // Audio-Preservation Invariant: remove stagingURL ONLY after destination verification succeeds.
            if stagingURL.standardizedFileURL != saved.finalURL.standardizedFileURL {
                try? fm.removeItem(at: stagingURL)
            }
            return SavedAudioArchiveResult(
                finalURL: saved.finalURL,
                fileName: saved.fileName,
                relativeSubpath: saved.relativeSubpath,
                sha256: sha256Hex,
                byteSize: byteSize,
                usedFallbackToAppDocuments: false,
                warningMessage: nil
            )
        }

        do {
            let saved = try withScopedDirectoryAccess { rootURL in
                try verifyDirectoryWritable(at: rootURL)
                return try writeAudioAtomically(
                    from: stagingURL,
                    toRoot: rootURL,
                    preferredSubpath: dateSubpath,
                    preferredFileName: preferredName,
                    allowSubfolderFallback: true,
                    expectedSHA256: sha256Hex,
                    expectedByteSize: byteSize
                )
            }
            // Audio-Preservation Invariant: remove stagingURL ONLY after destination verification succeeds.
            if stagingURL.standardizedFileURL != saved.finalURL.standardizedFileURL {
                try? fm.removeItem(at: stagingURL)
            }
            return SavedAudioArchiveResult(
                finalURL: saved.finalURL,
                fileName: saved.fileName,
                relativeSubpath: saved.relativeSubpath,
                sha256: sha256Hex,
                byteSize: byteSize,
                usedFallbackToAppDocuments: false,
                warningMessage: nil
            )
        } catch {
            // Audio-Preservation Invariant: external write failed -> fall back to App Documents before touching stagingURL!
            let fallbackSaved = try writeAudioAtomically(
                from: stagingURL,
                toRoot: appDocumentsRootURL,
                preferredSubpath: dateSubpath,
                preferredFileName: preferredName,
                allowSubfolderFallback: true,
                expectedSHA256: sha256Hex,
                expectedByteSize: byteSize
            )
            if stagingURL.standardizedFileURL != fallbackSaved.finalURL.standardizedFileURL {
                try? fm.removeItem(at: stagingURL)
            }
            let warning = uiText("無法寫入「{0}」（{1}），已自動將錄音安全備份至 App 檔案空間，錄音資料並未遺失。", config.displayName, error.localizedDescription)
            return SavedAudioArchiveResult(
                finalURL: fallbackSaved.finalURL,
                fileName: fallbackSaved.fileName,
                relativeSubpath: fallbackSaved.relativeSubpath,
                sha256: sha256Hex,
                byteSize: byteSize,
                usedFallbackToAppDocuments: true,
                warningMessage: warning
            )
        }
    }

    /// Safely deletes a stored audio recording across both App Documents and security-scoped external folders.
    public func deleteAudioFile(at fileURL: URL) throws {
        let fm = FileManager.default
        let removeAction: () throws -> Void = {
            guard fm.fileExists(atPath: fileURL.path) else { return }
            var coordError: NSError?
            var removeError: Error?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(writingItemAt: fileURL, options: .forDeleting, error: &coordError) { coordinatedURL in
                do {
                    if fm.fileExists(atPath: coordinatedURL.path) {
                        try fm.removeItem(at: coordinatedURL)
                    }
                } catch {
                    removeError = error
                }
            }
            if let coordError { throw coordError }
            if let removeError { throw removeError }
        }

        let config = loadConfig()
        if config.activePreset != .appDocuments, config.bookmarkData != nil {
            do {
                try withScopedDirectoryAccess { _ in
                    try removeAction()
                }
                return
            } catch {
                // Fall back to direct removal if the file actually resides in App Documents or App Group
                if fm.fileExists(atPath: fileURL.path) {
                    try removeAction()
                    return
                }
                throw error
            }
        }
        try removeAction()
    }

    public func scanRecordings() throws -> [StoredAudioItem] {
        let config = loadConfig()
        return try withScopedDirectoryAccess { rootURL in
            let fm = FileManager.default
            let standardizedRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
            guard fm.fileExists(atPath: standardizedRoot.path) else {
                return []
            }
            let keys: [URLResourceKey] = [
                .isRegularFileKey,
                .fileSizeKey,
                .creationDateKey,
                .contentModificationDateKey
            ]
            guard let enumerator = fm.enumerator(
                at: standardizedRoot,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            ) else {
                return []
            }

            let rootPrefix = standardizedRoot.path.hasSuffix("/")
                ? standardizedRoot.path
                : standardizedRoot.path + "/"
            let allowed = AudioTranscriptionLimits.supportedExtensions
            var items: [StoredAudioItem] = []

            for case let fileURL as URL in enumerator {
                let name = fileURL.lastPathComponent
                if name.hasPrefix(".") || name.hasPrefix("._") { continue }
                let lowerName = name.lowercased()
                if lowerName.hasSuffix(".tmp") || lowerName.hasSuffix(".part") || lowerName.hasSuffix(".crdownload") {
                    continue
                }
                let ext = fileURL.pathExtension.lowercased()
                guard allowed.contains(ext) else { continue }

                let values = try? fileURL.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile == true else { continue }
                let sizeBytes = Int64(values?.fileSize ?? 0)
                guard sizeBytes > 0 else { continue }

                let createdAt = values?.creationDate ?? values?.contentModificationDate ?? Date()
                let standardizedFile = fileURL.resolvingSymlinksInPath().standardizedFileURL
                let relative: String
                if standardizedFile.path.hasPrefix(rootPrefix) {
                    relative = String(standardizedFile.path.dropFirst(rootPrefix.count))
                } else {
                    relative = name
                }
                items.append(StoredAudioItem(
                    fileName: name,
                    fileURL: fileURL,
                    relativePath: relative,
                    fileSizeBytes: sizeBytes,
                    createdAt: createdAt,
                    preset: config.activePreset
                ))
            }

            return items.sorted { $0.createdAt > $1.createdAt }
        }
    }

    // MARK: - Helpers

    public static func makeHKTFileName(
        title: String,
        sourceTag: String,
        date: Date = Date(),
        fileExtension: String = "m4a"
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        formatter.dateFormat = "yyyyMMdd_HHmm"
        let stamp = formatter.string(from: date)

        let sanitizedTitle = sanitizeFileComponent(title, fallback: "Meeting")
        let cleanSource = sanitizeFileComponent(sourceTag, fallback: "audio")
        let cleanExt = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        let ext = cleanExt.isEmpty ? "m4a" : cleanExt
        return "\(stamp)_\(sanitizedTitle)_\(cleanSource).\(ext)"
    }

    public static func hktArchiveSubpath(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        formatter.dateFormat = "yyyy-MM/yyyy-MM-dd"
        return formatter.string(from: date)
    }

    public static func resolveUniqueFileURL(in directory: URL, preferredFileName: String) -> URL {
        let fm = FileManager.default
        let candidate = directory.appendingPathComponent(preferredFileName, isDirectory: false)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let baseName = (preferredFileName as NSString).deletingPathExtension
        let ext = (preferredFileName as NSString).pathExtension
        var version = 2
        while true {
            let nextName = ext.isEmpty ? "\(baseName)_v\(version)" : "\(baseName)_v\(version).\(ext)"
            let nextURL = directory.appendingPathComponent(nextName, isDirectory: false)
            if !fm.fileExists(atPath: nextURL.path) {
                return nextURL
            }
            version += 1
        }
    }

    private static func sanitizeFileComponent(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        let replaced = trimmed.replacingOccurrences(
            of: #"[/:\\?*\"<>|\s]+"#,
            with: "_",
            options: .regularExpression
        )
        let stripped = replaced.trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        return stripped.isEmpty ? fallback : String(stripped.prefix(64))
    }

    private func verifyDirectoryWritable(at directoryURL: URL) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw AppStoreError.storagePermissionDenied(uiText("目標資料夾不存在：{0}", directoryURL.path))
        }
        let probeURL = directoryURL.appendingPathComponent(".mmp_write_probe_\(UUID().uuidString)", isDirectory: false)
        do {
            try Data("ok".utf8).write(to: probeURL, options: .atomic)
            try? fm.removeItem(at: probeURL)
        } catch {
            throw AppStoreError.storagePermissionDenied(uiText("目標資料夾無法寫入：{0}", error.localizedDescription))
        }
    }

    private func writeAudioAtomically(
        from stagingURL: URL,
        toRoot rootURL: URL,
        preferredSubpath: String,
        preferredFileName: String,
        allowSubfolderFallback: Bool,
        expectedSHA256: String,
        expectedByteSize: Int64
    ) throws -> (finalURL: URL, fileName: String, relativeSubpath: String) {
        writeLock.lock()
        defer { writeLock.unlock() }

        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)

        var targetDir = rootURL
        var usedSubpath = ""
        if !preferredSubpath.isEmpty {
            let candidateDir = rootURL.appendingPathComponent(preferredSubpath, isDirectory: true)
            do {
                try fm.createDirectory(at: candidateDir, withIntermediateDirectories: true)
                targetDir = candidateDir
                usedSubpath = preferredSubpath
            } catch {
                if !allowSubfolderFallback {
                    throw error
                }
                targetDir = rootURL
                usedSubpath = ""
            }
        }

        // Content-hash deduplication: if an identical recording already exists in targetDir, reuse it instead of spawning _v2/_v3 copies.
        if !expectedSHA256.isEmpty, expectedByteSize > 0,
           let existingEntries = try? fm.contentsOfDirectory(
               at: targetDir,
               includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
               options: [.skipsHiddenFiles]
           ) {
            for existingURL in existingEntries {
                let name = existingURL.lastPathComponent
                if name.hasPrefix(".") || name.hasPrefix("._") { continue }
                let vals = try? existingURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard vals?.isRegularFile == true, Int64(vals?.fileSize ?? 0) == expectedByteSize else { continue }
                if let (existingHash, _) = try? computeSHA256AndSize(of: existingURL),
                   existingHash == expectedSHA256 {
                    let relative = usedSubpath.isEmpty ? name : "\(usedSubpath)/\(name)"
                    return (existingURL, name, relative)
                }
            }
        }

        let tempPartURL = targetDir.appendingPathComponent(".\(preferredFileName).tmp-\(UUID().uuidString)")
        try fm.copyItem(at: stagingURL, to: tempPartURL)

        var finalDestinationURL: URL?
        let coordinator = NSFileCoordinator(filePresenter: nil)

        do {
            for _ in 0..<1000 {
                let candidateURL = Self.resolveUniqueFileURL(in: targetDir, preferredFileName: preferredFileName)
                var coordinationError: NSError?
                var moveError: Error?
                var movedSuccessfully = false

                coordinator.coordinate(writingItemAt: candidateURL, options: [], error: &coordinationError) { coordinatedDest in
                    do {
                        try fm.moveItem(at: tempPartURL, to: coordinatedDest)
                        movedSuccessfully = true
                    } catch {
                        moveError = error
                    }
                }

                if movedSuccessfully {
                    finalDestinationURL = candidateURL
                    break
                }
                if let coordinationError {
                    throw coordinationError
                }
                if let nsErr = moveError as NSError?,
                   nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileWriteFileExistsError {
                    continue
                }
                if let moveError {
                    throw moveError
                }
            }
        } catch {
            try? fm.removeItem(at: tempPartURL)
            throw error
        }

        guard let destinationURL = finalDestinationURL else {
            try? fm.removeItem(at: tempPartURL)
            throw AppStoreError.storagePermissionDenied(uiText("無法取得唯一的目標錄音檔名。"))
        }

        let attrs = try fm.attributesOfItem(atPath: destinationURL.path)
        let writtenSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard writtenSize > 0 else {
            throw AppStoreError.storagePermissionDenied(uiText("目標檔案寫入後大小為 0 位元組。"))
        }

        let relative = usedSubpath.isEmpty
            ? destinationURL.lastPathComponent
            : "\(usedSubpath)/\(destinationURL.lastPathComponent)"
        return (destinationURL, destinationURL.lastPathComponent, relative)
    }

    private func computeSHA256AndSize(of fileURL: URL) throws -> (String, Int64) {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (hex, size)
    }
}

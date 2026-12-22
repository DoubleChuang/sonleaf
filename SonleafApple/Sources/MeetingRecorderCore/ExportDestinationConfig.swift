import Foundation

public enum ExportDestinationConfig {
    public static let defaultDriveFolderDisplayName = "Google Drive → My Drive → Meeting Minutes"
    public static let expectedFolderName = "Meeting Minutes"
    public static let bookmarkDefaultsKey = "dev.olk.sonleaf.driveFolderBookmark"
    public static let bookmarkDisplayNameKey = "dev.olk.sonleaf.driveFolderName"
    public static let autoExportDefaultsKey = "dev.olk.sonleaf.autoExportEnabled"

    /// Resolves a collision-safe destination URL inside the chosen Google Drive folder
    /// (appending `_v2`, `_v3`, ... if a different file with the same name already exists).
    public static func resolveUniqueDestinationURL(
        in folderURL: URL,
        preferredFileName: String,
        fileManager: FileManager = .default
    ) -> URL {
        let candidate = folderURL.appendingPathComponent(preferredFileName, isDirectory: false)
        if !fileManager.fileExists(atPath: candidate.path) {
            return candidate
        }

        let nsName = preferredFileName as NSString
        let ext = nsName.pathExtension
        let stem = nsName.deletingPathExtension

        for version in 2...999 {
            let nextName = ext.isEmpty ? "\(stem)_v\(version)" : "\(stem)_v\(version).\(ext)"
            let nextURL = folderURL.appendingPathComponent(nextName, isDirectory: false)
            if !fileManager.fileExists(atPath: nextURL.path) {
                return nextURL
            }
        }
        return folderURL.appendingPathComponent("\(UUID().uuidString)_\(preferredFileName)", isDirectory: false)
    }
}

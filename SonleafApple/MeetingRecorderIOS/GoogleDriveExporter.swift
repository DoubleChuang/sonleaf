import Foundation
import MeetingRecorderCore
import MeetingRecorderKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
public protocol DriveExporting: AnyObject {
    var linkedFolderDisplayName: String? { get }
    var hasLinkedFolder: Bool { get }
    func saveLinkedFolderBookmark(for folderURL: URL) throws
    func clearLinkedFolderBookmark()
    func exportRecording(_ item: RecordingItem) throws -> String
}

@MainActor
public final class GoogleDriveExporter: DriveExporting {
    private let userDefaults: UserDefaults

    public private(set) var linkedFolderDisplayName: String?

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.linkedFolderDisplayName = userDefaults.string(forKey: ExportDestinationConfig.bookmarkDisplayNameKey)
    }

    public var hasLinkedFolder: Bool {
        userDefaults.data(forKey: ExportDestinationConfig.bookmarkDefaultsKey) != nil
    }

    public func saveLinkedFolderBookmark(for folderURL: URL) throws {
        let accessed = folderURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                folderURL.stopAccessingSecurityScopedResource()
            }
        }

        let bookmarkData = try folderURL.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let displayName = folderURL.lastPathComponent.isEmpty
            ? ExportDestinationConfig.expectedFolderName
            : folderURL.lastPathComponent

        userDefaults.set(bookmarkData, forKey: ExportDestinationConfig.bookmarkDefaultsKey)
        userDefaults.set(displayName, forKey: ExportDestinationConfig.bookmarkDisplayNameKey)
        self.linkedFolderDisplayName = displayName
    }

    public func clearLinkedFolderBookmark() {
        userDefaults.removeObject(forKey: ExportDestinationConfig.bookmarkDefaultsKey)
        userDefaults.removeObject(forKey: ExportDestinationConfig.bookmarkDisplayNameKey)
        self.linkedFolderDisplayName = nil
    }

    public func exportRecording(_ item: RecordingItem) throws -> String {
        guard let bookmarkData = userDefaults.data(forKey: ExportDestinationConfig.bookmarkDefaultsKey) else {
            throw DriveExportError.folderNotLinked
        }

        var isStale = false
        let folderURL = try URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )

        let accessed = folderURL.startAccessingSecurityScopedResource()
        guard accessed else {
            throw DriveExportError.permissionLost
        }
        defer { folderURL.stopAccessingSecurityScopedResource() }

        if isStale, let refreshed = try? folderURL.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            userDefaults.set(refreshed, forKey: ExportDestinationConfig.bookmarkDefaultsKey)
        }

        let archiveSubpath = RecordingNaming.inferArchiveSubpath(
            from: item.fileName,
            fallbackDate: item.createdAt
        )
        let archiveFolderURL = folderURL.appendingPathComponent(archiveSubpath, isDirectory: true)
        let effectiveTargetFolder: URL
        let usedArchiveSubfolder: Bool
        do {
            try FileManager.default.createDirectory(at: archiveFolderURL, withIntermediateDirectories: true)
            effectiveTargetFolder = archiveFolderURL
            usedArchiveSubfolder = true
        } catch {
            // Fall back to linked folder root if iOS FileProvider blocks subfolder creation;
            // Mac pipeline watch/ingest will auto-archive it into YYYY-MM/YYYY-MM-DD/.
            effectiveTargetFolder = folderURL
            usedArchiveSubfolder = false
        }

        let destinationURL = ExportDestinationConfig.resolveUniqueDestinationURL(
            in: effectiveTargetFolder,
            preferredFileName: item.fileName
        )

        var coordinationError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: destinationURL, options: .forReplacing, error: &coordinationError) { targetURL in
            do {
                try FileManager.default.copyItem(at: item.fileURL, to: targetURL)
            } catch {
                copyError = error
            }
        }

        if let coordinationError {
            throw coordinationError
        }
        if let copyError {
            throw copyError
        }

        let baseDisplayName = folderURL.lastPathComponent.isEmpty
            ? ExportDestinationConfig.expectedFolderName
            : folderURL.lastPathComponent
        return usedArchiveSubfolder ? "\(baseDisplayName)/\(archiveSubpath)" : baseDisplayName
    }
}

public enum DriveExportError: Error, LocalizedError {
    case folderNotLinked
    case permissionLost

    public var errorDescription: String? {
        switch self {
        case .folderNotLinked:
            return uiText("尚未連結 Google Drive 的「Meeting Minutes」資料夾，請先點擊選擇資料夾。")
        case .permissionLost:
            return uiText("Google Drive 資料夾存取權限已失效，請重新選取「Meeting Minutes」資料夾。")
        }
    }
}

/// Presents `UIDocumentPickerViewController` in folder-selection mode so the user
/// can pick `Google Drive → My Drive → Meeting Minutes`.
public struct DocumentFolderPicker: UIViewControllerRepresentable {
    public var onFolderPicked: (Result<URL, Error>) -> Void

    public init(onFolderPicked: @escaping (Result<URL, Error>) -> Void) {
        self.onFolderPicked = onFolderPicked
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onFolderPicked: onFolderPicked)
    }

    public func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    public func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    public final class Coordinator: NSObject, @preconcurrency UIDocumentPickerDelegate {
        private let onFolderPicked: (Result<URL, Error>) -> Void

        init(onFolderPicked: @escaping (Result<URL, Error>) -> Void) {
            self.onFolderPicked = onFolderPicked
        }

        public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let first = urls.first else { return }
            onFolderPicked(.success(first))
        }

        public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            // User cancelled folder selection; no error surfaced.
        }
    }
}

/// Fallback iOS Share Sheet (`UIActivityViewController`) when user prefers manual
/// sharing to Google Drive, AirDrop, or Files.
public struct ShareSheetView: UIViewControllerRepresentable {
    public let activityItems: [Any]
    public let scopedFolderBookmarkData: Data?
    public let bookmarkResolver: any BookmarkResolving

    public init(
        activityItems: [Any],
        scopedFolderBookmarkData: Data? = nil,
        bookmarkResolver: any BookmarkResolving = DefaultBookmarkResolver()
    ) {
        self.activityItems = activityItems
        self.scopedFolderBookmarkData = scopedFolderBookmarkData
        self.bookmarkResolver = bookmarkResolver
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(
            activityItems: activityItems,
            scopedFolderBookmarkData: scopedFolderBookmarkData,
            bookmarkResolver: bookmarkResolver
        )
    }

    public func makeUIViewController(context: Context) -> UIActivityViewController {
        context.coordinator.beginScopedAccessIfNeeded()
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
        let accessToken = context.coordinator.accessToken
        controller.completionWithItemsHandler = { _, _, _, _ in
            accessToken.releaseAll()
        }
        return controller
    }

    public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}

    public final class ScopedAccessToken: @unchecked Sendable {
        private let lock = NSLock()
        private var directScopedURLs: [URL] = []
        private var folderScopedURLs: [URL] = []
        private let bookmarkResolver: any BookmarkResolving

        init(bookmarkResolver: any BookmarkResolving) {
            self.bookmarkResolver = bookmarkResolver
        }

        func addDirectURL(_ url: URL) {
            lock.lock()
            defer { lock.unlock() }
            directScopedURLs.append(url)
        }

        func addFolderURL(_ url: URL) {
            lock.lock()
            defer { lock.unlock() }
            folderScopedURLs.append(url)
        }

        func releaseAll() {
            lock.lock()
            let direct = directScopedURLs
            let folders = folderScopedURLs
            directScopedURLs.removeAll()
            folderScopedURLs.removeAll()
            lock.unlock()

            for url in direct {
                url.stopAccessingSecurityScopedResource()
            }
            for url in folders {
                bookmarkResolver.stopAccessing(url)
            }
        }

        deinit {
            releaseAll()
        }
    }

    @MainActor
    public final class Coordinator: NSObject {
        private let activityItems: [Any]
        private let scopedFolderBookmarkData: Data?
        private let bookmarkResolver: any BookmarkResolving
        let accessToken: ScopedAccessToken

        init(
            activityItems: [Any],
            scopedFolderBookmarkData: Data?,
            bookmarkResolver: any BookmarkResolving
        ) {
            self.activityItems = activityItems
            self.scopedFolderBookmarkData = scopedFolderBookmarkData
            self.bookmarkResolver = bookmarkResolver
            self.accessToken = ScopedAccessToken(bookmarkResolver: bookmarkResolver)
        }

        func beginScopedAccessIfNeeded() {
            for item in activityItems {
                if let url = item as? URL, url.startAccessingSecurityScopedResource() {
                    accessToken.addDirectURL(url)
                }
            }
            if let bookmarkData = scopedFolderBookmarkData,
               let resolved = try? bookmarkResolver.resolveBookmark(bookmarkData),
               bookmarkResolver.startAccessing(resolved.url) {
                accessToken.addFolderURL(resolved.url)
            }
        }
    }
}

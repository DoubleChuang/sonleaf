import MeetingRecorderCore
import CryptoKit
import Foundation

public final class GoogleDriveDeliveryService: @unchecked Sendable {
    public static let defaultAPIBaseURL = "https://www.googleapis.com"

    private let httpTransport: any HTTPTransport
    private let bookmarkResolver: any BookmarkResolving
    private let apiBaseURLString: String

    public init(
        httpTransport: any HTTPTransport = URLSessionHTTPTransport(),
        bookmarkResolver: any BookmarkResolving = DefaultBookmarkResolver(),
        apiBaseURLString: String = GoogleDriveDeliveryService.defaultAPIBaseURL
    ) {
        self.httpTransport = httpTransport
        self.bookmarkResolver = bookmarkResolver
        self.apiBaseURLString = apiBaseURLString
    }

    public func deliver(
        config: GoogleDriveDeliveryConfig,
        context: DeliveryContext,
        keychain: any KeychainStoring,
        folderURLOverride: URL? = nil,
        onBookmarkRefreshed: (@Sendable (Data) -> Void)? = nil
    ) async -> DeliveryDestinationResult {
        guard config.enabled else {
            return DeliveryDestinationResult(
                destination: .googleDrive,
                status: .skipped,
                summary: uiText("未啟用 Google Drive 備份。")
            )
        }

        switch config.mode {
        case .localSyncedFolder:
            do {
                let outcome = try deliverToLocalSyncedFolder(
                    config: config,
                    context: context,
                    folderURLOverride: folderURLOverride,
                    onBookmarkRefreshed: onBookmarkRefreshed
                )
                return DeliveryDestinationResult(
                    destination: .googleDrive,
                    status: .succeeded,
                    summary: outcome.summary,
                    localPath: outcome.primaryLocalPath
                )
            } catch {
                return DeliveryDestinationResult(
                    destination: .googleDrive,
                    status: .failed,
                    summary: uiText("Google Drive 本機同步資料夾寫入失敗。"),
                    errorMessage: SecretRedactor.redact(error.localizedDescription)
                )
            }

        case .restAPI:
            var tokenForRedaction = ""
            do {
                guard let token = try keychain.loadSecret(for: .googleDriveAccessToken)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      !token.isEmpty
                else {
                    throw AppStoreError.missingCredentials(uiText("尚未儲存 Google Drive 存取權杖，請先完成授權或改用「本機同步資料夾」模式。"))
                }
                tokenForRedaction = token

                let outcome = try await deliverViaRestAPI(
                    config: config,
                    context: context,
                    accessToken: token
                )
                return DeliveryDestinationResult(
                    destination: .googleDrive,
                    status: .succeeded,
                    summary: outcome.summary,
                    externalURL: outcome.webViewLink
                )
            } catch {
                let redacted = SecretRedactor.redact(
                    error.localizedDescription,
                    knownSecrets: tokenForRedaction.isEmpty ? [] : [tokenForRedaction]
                )
                return DeliveryDestinationResult(
                    destination: .googleDrive,
                    status: .failed,
                    summary: uiText("Google Drive 雲端上傳失敗。"),
                    errorMessage: redacted
                )
            }
        }
    }

    // MARK: - Local Synced Folder Mode

    private struct LocalDriveOutcome {
        let primaryLocalPath: String?
        let summary: String
    }

    private func deliverToLocalSyncedFolder(
        config: GoogleDriveDeliveryConfig,
        context: DeliveryContext,
        folderURLOverride: URL?,
        onBookmarkRefreshed: (@Sendable (Data) -> Void)?
    ) throws -> LocalDriveOutcome {
        return try withFolderAccess(
            config: config,
            folderURLOverride: folderURLOverride,
            onBookmarkRefreshed: onBookmarkRefreshed
        ) { rootURL in
            let fm = FileManager.default
            let archiveSubdir = DeliveryHKTDate.archiveSubdir(fromISODate: context.date)
            var targetDir = rootURL
            for component in archiveSubdir.split(separator: "/") {
                targetDir = targetDir.appendingPathComponent(String(component), isDirectory: true)
            }
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

            let datePrefix = DeliveryHKTDate.yyyymmdd(fromISODate: context.date)
            let normalizedTime = DeliveryHKTDate.normalizeTime(context.time)
            let cleanTitle = sanitizeFileStem(context.title, fallback: "Meeting")
            let stemPrefix = normalizedTime.map { "\(datePrefix)_\($0.hhmm)_\(cleanTitle)" } ?? "\(datePrefix)_\(cleanTitle)"

            var archivedAudioPath: String?
            var archivedMinutesPath: String?
            var details: [String] = []

            if config.uploadAudioFile, let audioURL = context.audioFileURL, fm.fileExists(atPath: audioURL.path) {
                let resolvedAudio = audioURL.resolvingSymlinksInPath().path
                let resolvedRoot = rootURL.resolvingSymlinksInPath().path
                if resolvedAudio.hasPrefix(resolvedRoot + "/") && audioURL.deletingLastPathComponent().resolvingSymlinksInPath().path != resolvedRoot {
                    // Already archived inside a subfolder of the Google Drive synced root
                    archivedAudioPath = audioURL.path
                    details.append(uiText("錄音檔已位於 Google Drive 同步目錄"))
                } else {
                    let ext = audioURL.pathExtension.isEmpty ? "m4a" : audioURL.pathExtension.lowercased()
                    let tag = sanitizeSourceTag(context.sourceTag)
                    let audioStem = tag.isEmpty ? stemPrefix : "\(stemPrefix)_\(tag)"
                    let sha = context.audioSHA256.isEmpty ? (try computeSHA256(of: audioURL)) : context.audioSHA256.lowercased()
                    let destAudioURL = try copyAudioIdempotently(
                        from: audioURL,
                        toDirectory: targetDir,
                        baseStem: audioStem,
                        ext: ext,
                        sourceSHA256: sha
                    )
                    archivedAudioPath = destAudioURL.path
                    details.append(uiText("已封存錄音檔（{0}）", destAudioURL.lastPathComponent))
                }
            }

            if config.uploadMinutesMarkdown {
                let mdURL = targetDir.appendingPathComponent("\(stemPrefix)_會議紀要.md", isDirectory: false)
                let mdContent = MinutesMarkdownRenderer.renderWrittenChinese(
                    minutes: context.minutes,
                    driveLink: context.driveURL ?? archivedAudioPath ?? context.driveLocalPath,
                    obsidianPath: context.obsidianPath,
                    meetingApp: context.meetingApp,
                    sourceTag: context.sourceTag
                )
                try ObsidianDeliveryService.atomicWriteText(mdContent, to: mdURL)

                let jsonURL = targetDir.appendingPathComponent("\(stemPrefix)_會議紀要.json", isDirectory: false)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let jsonData = try encoder.encode(context.minutes)
                let jsonString = String(data: jsonData, encoding: .utf8) ?? "{}"
                try ObsidianDeliveryService.atomicWriteText(jsonString, to: jsonURL)

                archivedMinutesPath = mdURL.path
                details.append(uiText("已寫入會議紀要 Markdown 與 JSON"))
            }

            if details.isEmpty {
                details.append(uiText("未指定需備份的檔案項目"))
            }

            return LocalDriveOutcome(
                primaryLocalPath: archivedAudioPath ?? archivedMinutesPath ?? targetDir.path,
                summary: uiText("Google Drive 本機同步：{0}。", details.joined(separator: "、"))
            )
        }
    }

    // MARK: - REST API Mode

    private struct RestDriveOutcome {
        let webViewLink: String?
        let summary: String
    }

    private func deliverViaRestAPI(
        config: GoogleDriveDeliveryConfig,
        context: DeliveryContext,
        accessToken: String
    ) async throws -> RestDriveOutcome {
        let validatedBase = try URLSecurityValidator.validateHTTPSOrLoopback(apiBaseURLString)
        let trimmedBase = validatedBase.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let uploadURL = URL(string: "\(trimmedBase)/upload/drive/v3/files?uploadType=multipart&fields=id,name,webViewLink") else {
            throw AppStoreError.invalidInput(uiText("無效的 Google Drive 上傳網址。"))
        }

        let datePrefix = DeliveryHKTDate.yyyymmdd(fromISODate: context.date)
        let normalizedTime = DeliveryHKTDate.normalizeTime(context.time)
        let cleanTitle = sanitizeFileStem(context.title, fallback: "Meeting")
        let stemPrefix = normalizedTime.map { "\(datePrefix)_\($0.hhmm)_\(cleanTitle)" } ?? "\(datePrefix)_\(cleanTitle)"

        var audioLink: String?
        var minutesLink: String?
        var uploadedItems: [String] = []

        if config.uploadAudioFile, let audioURL = context.audioFileURL, FileManager.default.fileExists(atPath: audioURL.path) {
            let ext = audioURL.pathExtension.isEmpty ? "m4a" : audioURL.pathExtension.lowercased()
            let mimeType = AudioTranscriptionLimits.mimeTypesByExtension[ext] ?? "audio/mp4"
            let fileData = try Data(contentsOf: audioURL)
            let remoteName = "\(stemPrefix).\(ext)"
            let uploaded = try await uploadMultipartFile(
                uploadURL: uploadURL,
                accessToken: accessToken,
                fileName: remoteName,
                mimeType: mimeType,
                folderId: config.driveFolderId,
                fileData: fileData
            )
            audioLink = uploaded.webViewLink
            uploadedItems.append(uiText("錄音檔（{0}）", uploaded.name))
        }

        if config.uploadMinutesMarkdown {
            let mdText = MinutesMarkdownRenderer.renderWrittenChinese(
                minutes: context.minutes,
                driveLink: audioLink ?? context.driveURL,
                obsidianPath: context.obsidianPath,
                meetingApp: context.meetingApp,
                sourceTag: context.sourceTag
            )
            let uploaded = try await uploadMultipartFile(
                uploadURL: uploadURL,
                accessToken: accessToken,
                fileName: "\(stemPrefix)_會議紀要.md",
                mimeType: "text/markdown; charset=utf-8",
                folderId: config.driveFolderId,
                fileData: Data(mdText.utf8)
            )
            minutesLink = uploaded.webViewLink
            uploadedItems.append(uiText("會議紀要（{0}）", uploaded.name))
        }

        let primaryLink = audioLink ?? minutesLink
        let summary = uploadedItems.isEmpty
            ? uiText("未選擇任何要上傳至 Google Drive 的檔案。")
            : uiText("已上傳至 Google Drive 雲端：{0}。", uploadedItems.joined(separator: "、"))
        return RestDriveOutcome(webViewLink: primaryLink, summary: summary)
    }

    private func uploadMultipartFile(
        uploadURL: URL,
        accessToken: String,
        fileName: String,
        mimeType: String,
        folderId: String?,
        fileData: Data
    ) async throws -> (id: String, name: String, webViewLink: String?) {
        let boundary = "DriveBoundary-\(UUID().uuidString)"
        var metadata: [String: Any] = [
            "name": fileName,
            "mimeType": mimeType
        ]
        if let folderId = folderId?.trimmingCharacters(in: .whitespacesAndNewlines), !folderId.isEmpty {
            metadata["parents"] = [folderId]
        }
        let metadataData = try JSONSerialization.data(withJSONObject: metadata)

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/json; charset=UTF-8\r\n\r\n".data(using: .utf8)!)
        body.append(metadataData)
        body.append("\r\n--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: uploadURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await httpTransport.send(request)
        if response.statusCode == 401 {
            throw AppStoreError.authenticationFailed(
                provider: "Google Drive",
                statusCode: 401,
                message: uiText("Google Drive 存取權杖已過期或無效，請重新進行 Google 授權，或改用「本機同步資料夾」模式。")
            )
        }
        try throwIfErrorResponse(response, data: data, provider: "Google Drive", knownSecret: accessToken)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppStoreError.providerBadResponse(
                provider: "Google Drive",
                message: uiText("Google Drive 上傳回應格式不正確。")
            )
        }
        let fileId = (json["id"] as? String) ?? ""
        let resolvedName = (json["name"] as? String) ?? fileName
        let webViewLink = (json["webViewLink"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (fileId, resolvedName, (webViewLink?.isEmpty == false) ? webViewLink : nil)
    }

    // MARK: - Helpers

    private func withFolderAccess<T>(
        config: GoogleDriveDeliveryConfig,
        folderURLOverride: URL?,
        onBookmarkRefreshed: (@Sendable (Data) -> Void)?,
        _ body: (URL) throws -> T
    ) throws -> T {
        if let folderURLOverride {
            return try body(folderURLOverride)
        }
        guard let bookmarkData = config.bookmarkData else {
            throw AppStoreError.storagePermissionDenied(uiText("尚未選擇 Google Drive 同步資料夾，請先於設定中授權。"))
        }
        let resolved: (url: URL, isStale: Bool)
        do {
            resolved = try bookmarkResolver.resolveBookmark(bookmarkData)
        } catch {
            throw AppStoreError.storagePermissionDenied(uiText("無法解析「{0}」資料夾授權：{1}", config.folderDisplayName, error.localizedDescription))
        }
        let started = bookmarkResolver.startAccessing(resolved.url)
        defer {
            if started {
                bookmarkResolver.stopAccessing(resolved.url)
            }
        }
        if resolved.isStale, let refreshed = try? bookmarkResolver.createBookmark(for: resolved.url) {
            onBookmarkRefreshed?(refreshed)
        }
        return try body(resolved.url)
    }

    private func copyAudioIdempotently(
        from sourceURL: URL,
        toDirectory dir: URL,
        baseStem: String,
        ext: String,
        sourceSHA256: String
    ) throws -> URL {
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent("\(baseStem).\(ext)", isDirectory: false)
        var version = 2

        while fm.fileExists(atPath: candidate.path) {
            if !sourceSHA256.isEmpty, let existingSHA = try? computeSHA256(of: candidate), existingSHA == sourceSHA256 {
                return candidate
            }
            candidate = dir.appendingPathComponent("\(baseStem)_v\(version).\(ext)", isDirectory: false)
            version += 1
        }

        let tmpURL = dir.appendingPathComponent(".\(candidate.lastPathComponent).tmp-\(UUID().uuidString)", isDirectory: false)
        do {
            try fm.copyItem(at: sourceURL, to: tmpURL)
            try fm.moveItem(at: tmpURL, to: candidate)
            return candidate
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw error
        }
    }

    private func computeSHA256(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func sanitizeFileStem(_ raw: String, fallback: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[/:\\?*\"<>|\s]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(64))
    }

    private func sanitizeSourceTag(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9_-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

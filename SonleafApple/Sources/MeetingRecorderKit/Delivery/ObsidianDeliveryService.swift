import MeetingRecorderCore
import Foundation

public final class ObsidianDeliveryService: @unchecked Sendable {
    private let bookmarkResolver: any BookmarkResolving

    public init(bookmarkResolver: any BookmarkResolving = DefaultBookmarkResolver()) {
        self.bookmarkResolver = bookmarkResolver
    }

    public func deliver(
        config: ObsidianDeliveryConfig,
        context: DeliveryContext,
        vaultURLOverride: URL? = nil,
        onBookmarkRefreshed: (@Sendable (Data) -> Void)? = nil
    ) async -> DeliveryDestinationResult {
        guard config.enabled else {
            return DeliveryDestinationResult(
                destination: .obsidian,
                status: .skipped,
                summary: uiText("未啟用 Obsidian 同步。")
            )
        }

        do {
            let outcome = try writeFiles(
                config: config,
                context: context,
                vaultURLOverride: vaultURLOverride,
                onBookmarkRefreshed: onBookmarkRefreshed
            )
            var summary = uiText("已儲存逐字稿至 Obsidian（{0}）", outcome.transcriptFileName)
            if let minutesName = outcome.minutesFileName {
                summary += uiText("與會議紀要（{0}）", minutesName)
            }
            summary += "。"
            return DeliveryDestinationResult(
                destination: .obsidian,
                status: .succeeded,
                summary: summary,
                localPath: outcome.transcriptURL.path
            )
        } catch {
            return DeliveryDestinationResult(
                destination: .obsidian,
                status: .failed,
                summary: uiText("Obsidian 同步失敗。"),
                errorMessage: SecretRedactor.redact(error.localizedDescription)
            )
        }
    }

    public struct ObsidianWriteOutcome: Equatable, Sendable {
        public let transcriptURL: URL
        public let transcriptFileName: String
        public let minutesURL: URL?
        public let minutesFileName: String?
        public let action: String
    }

    public func writeFiles(
        config: ObsidianDeliveryConfig,
        context: DeliveryContext,
        vaultURLOverride: URL? = nil,
        onBookmarkRefreshed: (@Sendable (Data) -> Void)? = nil
    ) throws -> ObsidianWriteOutcome {
        try withVaultAccess(
            config: config,
            vaultURLOverride: vaultURLOverride,
            onBookmarkRefreshed: onBookmarkRefreshed
        ) { vaultURL in
            let fm = FileManager.default
            let effectiveDate = context.date
            let normalizedTime = DeliveryHKTDate.normalizeTime(context.time)
            let archiveSubdir = DeliveryHKTDate.archiveSubdir(fromISODate: effectiveDate)

            var targetDir = vaultURL
            let subfolder = config.transcriptsSubfolder.trimmingCharacters(in: .whitespacesAndNewlines)
            if !subfolder.isEmpty {
                for rawComponent in subfolder.split(separator: "/") {
                    let component = String(rawComponent).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !component.isEmpty, component != ".", component != ".." else { continue }
                    targetDir = targetDir.appendingPathComponent(component, isDirectory: true)
                }
            }
            for component in archiveSubdir.split(separator: "/") {
                targetDir = targetDir.appendingPathComponent(String(component), isDirectory: true)
            }
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

            let cleanTitle = Self.sanitizeObsidianTitle(context.title, fallback: "會議錄音")
            let datePrefix = DeliveryHKTDate.yyyymmdd(fromISODate: effectiveDate)
            let stemPrefix = normalizedTime.map { "\(datePrefix)_\($0.hhmm)_\(cleanTitle)" } ?? "\(datePrefix)_\(cleanTitle)"
            let transcriptBaseStem = "\(stemPrefix) 逐字稿"
            let sha = context.audioSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            var versionSuffix = ""
            var version = 2
            var transcriptURL = targetDir.appendingPathComponent("\(transcriptBaseStem).md", isDirectory: false)
            var existingContent: String?

            while fm.fileExists(atPath: transcriptURL.path) {
                let current = try String(contentsOf: transcriptURL, encoding: .utf8)
                let existingSha = Self.extractFrontmatterSHA256(current)
                if !sha.isEmpty && existingSha == sha {
                    existingContent = current
                    break
                }
                versionSuffix = "_v\(version)"
                transcriptURL = targetDir.appendingPathComponent("\(transcriptBaseStem)\(versionSuffix).md", isDirectory: false)
                version += 1
            }

            let transcriptMarkdown = Self.renderTranscriptMarkdown(
                title: cleanTitle,
                date: effectiveDate,
                time: normalizedTime?.time,
                archiveFolder: archiveSubdir,
                attendees: context.attendees,
                audioSource: context.sourceTag,
                meetingApp: context.meetingApp,
                drivePath: context.driveLocalPath ?? context.audioFileURL?.path ?? context.recordingFileName,
                driveURL: context.driveURL,
                sha256: sha,
                byteSize: context.audioByteSize,
                transcript: context.transcript,
                visualBrief: context.minutes.visualBrief
            )

            let action: String
            if let existingContent, existingContent == transcriptMarkdown {
                action = "unchanged"
            } else {
                try Self.atomicWriteText(transcriptMarkdown, to: transcriptURL)
                action = existingContent != nil ? "updated" : "created"
            }

            var minutesURL: URL?
            var minutesFileName: String?
            if config.saveMinutesSummaryFile {
                let candidateMinutesName = "\(stemPrefix) 會議紀要\(versionSuffix).md"
                let targetMinutesURL = targetDir.appendingPathComponent(candidateMinutesName, isDirectory: false)
                let minutesMarkdown = MinutesMarkdownRenderer.renderWrittenChinese(
                    minutes: context.minutes,
                    driveLink: context.driveURL ?? context.driveLocalPath,
                    obsidianPath: transcriptURL.path,
                    meetingApp: context.meetingApp,
                    sourceTag: context.sourceTag
                )
                try Self.atomicWriteText(minutesMarkdown, to: targetMinutesURL)
                minutesURL = targetMinutesURL
                minutesFileName = candidateMinutesName
            }

            return ObsidianWriteOutcome(
                transcriptURL: transcriptURL,
                transcriptFileName: transcriptURL.lastPathComponent,
                minutesURL: minutesURL,
                minutesFileName: minutesFileName,
                action: action
            )
        }
    }

    public static func sanitizeObsidianTitle(_ title: String, fallback: String = "會議錄音") -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        let replaced = trimmed
            .replacingOccurrences(of: #"[\/\\:*?"<>|#^\[\]]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return replaced.isEmpty ? fallback : replaced
    }

    public static func renderTranscriptMarkdown(
        title: String,
        date: String,
        time: String?,
        archiveFolder: String,
        attendees: [String],
        audioSource: String,
        meetingApp: String,
        drivePath: String,
        driveURL: String?,
        sha256: String,
        byteSize: Int64,
        transcript: TranscriptResult,
        visualBrief: VisualPresentationBrief? = nil
    ) -> String {
        let normalizedTime = DeliveryHKTDate.normalizeTime(time)
        let cleanDriveURL = driveURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effectiveDriveLink = cleanDriveURL.isEmpty ? drivePath : cleanDriveURL

        var frontmatter: [String] = [
            "---",
            "tags: [逐字稿]",
            "meeting_title: \(yamlQuote(title))",
            "meeting_date: \(yamlQuote(date))"
        ]
        if let normalizedTime {
            frontmatter.append("meeting_time: \(yamlQuote(normalizedTime.time))")
        }
        if !archiveFolder.isEmpty {
            frontmatter.append("archive_folder: \(yamlQuote(archiveFolder))")
        }
        if attendees.isEmpty {
            frontmatter.append("attendees: []")
        } else {
            frontmatter.append("attendees:")
            for person in attendees {
                frontmatter.append("  - \(yamlQuote(person))")
            }
        }
        frontmatter.append("audio_source: \(yamlQuote(audioSource.isEmpty ? "unknown" : audioSource))")
        frontmatter.append("meeting_app: \(yamlQuote(meetingApp.isEmpty ? "unknown" : meetingApp))")
        frontmatter.append("audio_drive_path: \(yamlQuote(drivePath))")
        frontmatter.append("audio_drive_link: \(yamlQuote(effectiveDriveLink))")
        frontmatter.append("transcription_provider: \(yamlQuote(transcript.providerUsed))")
        frontmatter.append("transcription_model: \(yamlQuote(transcript.modelUsed))")
        frontmatter.append("language: \(yamlQuote(transcript.language))")
        frontmatter.append("source_audio_sha256: \(yamlQuote(sha256))")
        if let vb = visualBrief {
            if let screenPath = vb.screenVideoPath, !screenPath.isEmpty {
                frontmatter.append("screen_video_path: \(yamlQuote(screenPath))")
            }
            frontmatter.append("screen_slides_count: \(vb.capturedSlidesCount)")
            frontmatter.append("screen_capture_target: \(yamlQuote(vb.captureTarget))")
        }
        frontmatter.append("---")
        frontmatter.append("")

        let driveLinkDisplay = cleanDriveURL.isEmpty
            ? "本機／同步雲端目錄（僅保留連結，未複製音訊檔至筆記庫）"
            : "[Google Drive 雲端錄音連結](\(cleanDriveURL))"

        let shaSegment = sha256.isEmpty ? "" : "｜SHA-256：`\(sha256)`"
        var body: [String] = [
            "# \(title) 逐字稿",
            "",
            "> [!info] 錄音檔位置（僅保留連結）",
            "> - 錄音檔案位置：`\(drivePath)`",
            "> - 雲端分享連結：\(driveLinkDisplay)",
            "> - 檔案大小：\(formatByteSize(byteSize))\(shaSegment)",
            "",
            "- **會議日期：** \(date)"
        ]
        if let normalizedTime {
            body.append("- **會議時間：** \(normalizedTime.time)（香港時間 HKT）")
        }
        body.append("- **錄音來源：** \(formatAudioSourceLabel(audioSource))")
        body.append("- **會議軟體：** \(meetingApp.isEmpty ? "未指定" : meetingApp)")
        body.append("- **轉錄引擎：** \(transcript.providerUsed)（\(transcript.modelUsed)）")
        body.append("- **偵測語言：** \(transcript.language)")
        if !attendees.isEmpty {
            body.append("- **與會人員：** \(attendees.joined(separator: "、"))")
        }
        if let vb = visualBrief {
            body.append("")
            body.append("## 對方展示畫面分析 Brief")
            body.append("")
            body.append("- **擷取目標：** \(vb.captureTarget)（共擷取 \(vb.capturedSlidesCount) 張關鍵畫面）")
            if let videoRef = vb.screenVideoUrl ?? vb.screenVideoPath, !videoRef.isEmpty {
                body.append("- **錄屏影片位置（僅保留連結）：** `\(videoRef)`")
            }
            if !vb.overview.isEmpty {
                body.append("")
                body.append(vb.overview)
            }
            if !vb.screenOnlyDetails.isEmpty {
                body.append("")
                body.append("### 畫面上有但口頭未詳述的關鍵細節")
                for detail in vb.screenOnlyDetails where !detail.isEmpty {
                    body.append("- \(detail)")
                }
            }
            if !vb.slideHighlights.isEmpty {
                body.append("")
                body.append("### 分頁畫面重點")
                for slide in vb.slideHighlights {
                    let ts = slide.timestamp.isEmpty ? "" : "[\(slide.timestamp)] "
                    body.append("- **\(ts)\(slide.slideTitle)：** \(slide.visualContent)")
                }
            }
        }
        body.append("")
        body.append("## 完整逐字稿")
        body.append("")

        if !transcript.turns.isEmpty {
            for turn in transcript.turns {
                let text = TraditionalChineseNormalizer.normalize(turn.text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let stamp = turn.start.isEmpty ? "[00:00:00]" : "[\(turn.start)]"
                let speaker = turn.speaker?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? "\(turn.speaker!.trimmingCharacters(in: .whitespacesAndNewlines)): "
                    : ""
                body.append("\(stamp) \(speaker)\(text)")
            }
        } else {
            let trimmedText = TraditionalChineseNormalizer.normalize(transcript.text).trimmingCharacters(in: .whitespacesAndNewlines)
            body.append(trimmedText.isEmpty ? "（無可解析之語音逐字稿內容）" : trimmedText)
        }
        body.append("")

        return (frontmatter + body).joined(separator: "\n")
    }

    private func withVaultAccess<T>(
        config: ObsidianDeliveryConfig,
        vaultURLOverride: URL?,
        onBookmarkRefreshed: (@Sendable (Data) -> Void)?,
        _ body: (URL) throws -> T
    ) throws -> T {
        if let vaultURLOverride {
            return try body(vaultURLOverride)
        }
        guard let bookmarkData = config.vaultBookmarkData else {
            throw AppStoreError.storagePermissionDenied(uiText("尚未選擇或授權 Obsidian 筆記庫資料夾。"))
        }
        let resolved: (url: URL, isStale: Bool)
        do {
            resolved = try bookmarkResolver.resolveBookmark(bookmarkData)
        } catch {
            throw AppStoreError.storagePermissionDenied(uiText("無法解析「{0}」資料夾授權：{1}", config.vaultDisplayName, error.localizedDescription))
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

    static func extractFrontmatterSHA256(_ markdown: String) -> String? {
        guard markdown.hasPrefix("---\n") else { return nil }
        guard let endRange = markdown.range(of: "\n---", range: markdown.index(markdown.startIndex, offsetBy: 4)..<markdown.endIndex) else {
            return nil
        }
        let frontmatter = String(markdown[markdown.index(markdown.startIndex, offsetBy: 4)..<endRange.lowerBound])
        for line in frontmatter.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("source_audio_sha256:") {
                let rawValue = trimmed.dropFirst("source_audio_sha256:".count)
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    .lowercased()
                return rawValue.count >= 16 ? rawValue : nil
            }
        }
        return nil
    }

    static func atomicWriteText(_ content: String, to destinationURL: URL) throws {
        let fm = FileManager.default
        let dir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpURL = dir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)", isDirectory: false)
        do {
            try Data(content.utf8).write(to: tmpURL, options: .atomic)
            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: destinationURL)
            }
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw error
        }
    }

    private static func yamlQuote(_ value: String) -> String {
        let cleaned = value.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        if let data = try? JSONSerialization.data(withJSONObject: [cleaned]),
           let jsonArray = String(data: data, encoding: .utf8),
           jsonArray.count >= 2 {
            return String(jsonArray.dropFirst().dropLast())
        }
        return "\"\(cleaned.replacingOccurrences(of: "\"", with: "\\\""))\""
    }

    private static func formatByteSize(_ bytes: Int64) -> String {
        guard bytes >= 0 else { return "0 B" }
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024.0)
        }
        return String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    private static func formatAudioSourceLabel(_ audioSource: String) -> String {
        switch audioSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "internal": return "系統內部音訊 (internal)"
        case "external": return "麥克風／外部音訊 (external)"
        case "both":     return "系統音訊 + 麥克風混音 (both)"
        default:         return audioSource.isEmpty ? "未指定" : audioSource
        }
    }
}

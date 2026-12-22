import MeetingRecorderCore
import Foundation
import AVFoundation

public struct ArchivedRecordingItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let fileURL: URL
    public let fileName: String
    public let relativePath: String
    public let title: String
    public let dateString: String
    public let timeString: String?
    public let yearMonth: String
    public let sourceTag: String
    public let fileSizeBytes: Int64
    public let durationSeconds: Double
    public let modifiedAt: Date
    public let obsidianTranscriptURL: URL?
    public let localMinutesMarkdownURL: URL?
    public let localMinutesJSONURL: URL?
    public let localEnglishMinutesJSONURL: URL?
    public let screenVideoURL: URL?
    public let slidesDirectoryURL: URL?
    public let slidesManifestURL: URL?
    public let visualBriefMarkdownURL: URL?
    public let notionPageURL: URL?
    public let notionSyncStatus: String?

    public init(
        id: String,
        fileURL: URL,
        fileName: String,
        relativePath: String,
        title: String,
        dateString: String,
        timeString: String?,
        yearMonth: String,
        sourceTag: String,
        fileSizeBytes: Int64,
        durationSeconds: Double,
        modifiedAt: Date,
        obsidianTranscriptURL: URL?,
        localMinutesMarkdownURL: URL?,
        localMinutesJSONURL: URL? = nil,
        localEnglishMinutesJSONURL: URL? = nil,
        screenVideoURL: URL? = nil,
        slidesDirectoryURL: URL? = nil,
        slidesManifestURL: URL? = nil,
        visualBriefMarkdownURL: URL? = nil,
        notionPageURL: URL? = nil,
        notionSyncStatus: String? = nil
    ) {
        self.id = id
        self.fileURL = fileURL
        self.fileName = fileName
        self.relativePath = relativePath
        self.title = title
        self.dateString = dateString
        self.timeString = timeString
        self.yearMonth = yearMonth
        self.sourceTag = sourceTag
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
        self.modifiedAt = modifiedAt
        self.obsidianTranscriptURL = obsidianTranscriptURL
        self.localMinutesMarkdownURL = localMinutesMarkdownURL
        self.localMinutesJSONURL = localMinutesJSONURL
        self.localEnglishMinutesJSONURL = localEnglishMinutesJSONURL
        self.screenVideoURL = screenVideoURL
        self.slidesDirectoryURL = slidesDirectoryURL
        self.slidesManifestURL = slidesManifestURL
        self.visualBriefMarkdownURL = visualBriefMarkdownURL
        self.notionPageURL = notionPageURL
        self.notionSyncStatus = notionSyncStatus
    }

    public var isNotionSynced: Bool {
        if notionPageURL != nil { return true }
        let s = (notionSyncStatus ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return s == "synced" || s == "updated" || s == "created" || s == "succeeded"
    }

    public var hasScreenCapture: Bool {
        screenVideoURL != nil || slidesManifestURL != nil || slidesDirectoryURL != nil
    }

    public var sourceBadgeLabel: String {
        switch sourceTag.lowercased() {
        case "internal":
            return uiText("電腦內部")
        case "external":
            return uiText("外部麥克風")
        case "both":
            return uiText("雙軌混音")
        case "iphone_internal":
            return uiText("iPhone 內部")
        case "iphone_external", "iphone_mic":
            return uiText("iPhone 錄音")
        default:
            return uiText("會議錄音")
        }
    }

    public var sourceSymbolName: String {
        switch sourceTag.lowercased() {
        case "internal":
            return "desktopcomputer"
        case "external":
            return "mic.fill"
        case "both":
            return "person.wave.2.fill"
        case "iphone_internal", "iphone_external", "iphone_mic":
            return "iphone"
        default:
            return "waveform"
        }
    }

    public var isIPhoneSource: Bool {
        sourceTag.lowercased().hasPrefix("iphone")
    }

    public var formattedDateTime: String {
        if let t = timeString, !t.isEmpty {
            return "\(dateString) \(t)"
        }
        return dateString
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

public enum RecordingLibraryScanner {
    public static let supportedAudioExtensions: Set<String> = [
        "m4a", "mp4", "wav", "mp3", "aac", "caf", "ogg", "flac", "webm"
    ]

    public static var defaultObsidianTranscriptDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs
            .appendingPathComponent("MeetingRecorder", isDirectory: true)
            .appendingPathComponent("Transcripts", isDirectory: true)
    }

    public static var defaultLocalOutputDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("MeetingMinutesCache", isDirectory: true)
    }

    public struct NotionLedgerInfo: Equatable, Sendable {
        public let pageURL: URL?
        public let status: String?

        public init(pageURL: URL?, status: String?) {
            self.pageURL = pageURL
            self.status = status
        }
    }

    public static func loadProcessedLedgerNotionMap(
        from ledgerURL: URL?,
        sharedSyncDir: URL? = nil
    ) -> [String: NotionLedgerInfo] {
        var map: [String: NotionLedgerInfo] = [:]

        func mergeEntry(relKey: String, entry: [String: Any]) {
            let status = (entry["notionStatus"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let urlStr = (entry["notionPageUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedURL = (urlStr?.isEmpty == false) ? URL(string: urlStr!) : nil
            let url: URL? = {
                guard let candidate = parsedURL,
                      candidate.scheme?.lowercased() == "https",
                      let host = candidate.host, !host.isEmpty else {
                    return nil
                }
                return candidate
            }()
            let info = NotionLedgerInfo(pageURL: url, status: status)
            if let existing = map[relKey] {
                if existing.pageURL == nil && info.pageURL != nil {
                    map[relKey] = info
                }
            } else {
                map[relKey] = info
            }
            let baseName = URL(fileURLWithPath: relKey).lastPathComponent
            if !baseName.isEmpty {
                if let existing = map[baseName] {
                    if existing.pageURL == nil && info.pageURL != nil {
                        map[baseName] = info
                    }
                } else {
                    map[baseName] = info
                }
            }
        }

        if let ledgerURL,
           let data = try? Data(contentsOf: ledgerURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let entries = root["entries"] as? [String: [String: Any]] {
            for (relKey, entry) in entries {
                mergeEntry(relKey: relKey, entry: entry)
            }
        }

        // Cross-Mac shared receipts in `<driveRoot>/.mmp-sync/processed/*.json`
        if let sharedSyncDir {
            let processedDir = sharedSyncDir.appendingPathComponent("processed", isDirectory: true)
            if let files = try? FileManager.default.contentsOfDirectory(
                at: processedDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for fileURL in files where fileURL.pathExtension.lowercased() == "json" {
                    guard let data = try? Data(contentsOf: fileURL),
                          let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let relKey = entry["relativePath"] as? String,
                          !relKey.isEmpty else {
                        continue
                    }
                    mergeEntry(relKey: relKey, entry: entry)
                }
            }
        }

        return map
    }

    public struct ParsedAudioFilename: Equatable, Sendable {
        public let title: String
        public let dateString: String
        public let timeString: String?
        public let yearMonth: String
        public let sourceTag: String
    }

    public static func parseAudioFilename(_ fileName: String, fallbackDate: Date = Date()) -> ParsedAudioFilename {
        let stem = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        var dateString = RecordingOutputNaming.hktIsoDateString(from: fallbackDate)
        var timeString: String? = nil
        var rest = stem

        let parts = stem.split(separator: "_", omittingEmptySubsequences: false).map(String.init)
        if parts.count >= 3,
           parts[0].count == 8, parts[0].allSatisfy(\.isNumber),
           parts[1].count == 4, parts[1].allSatisfy(\.isNumber) {
            let y = parts[0].prefix(4)
            let m = parts[0].dropFirst(4).prefix(2)
            let d = parts[0].dropFirst(6).prefix(2)
            dateString = "\(y)-\(m)-\(d)"
            let hh = parts[1].prefix(2)
            let mm = parts[1].dropFirst(2).prefix(2)
            timeString = "\(hh):\(mm)"
            rest = parts.dropFirst(2).joined(separator: "_")
        } else if parts.count >= 2,
                  parts[0].count == 8, parts[0].allSatisfy(\.isNumber) {
            let y = parts[0].prefix(4)
            let m = parts[0].dropFirst(4).prefix(2)
            let d = parts[0].dropFirst(6).prefix(2)
            dateString = "\(y)-\(m)-\(d)"
            rest = parts.dropFirst(1).joined(separator: "_")
        }

        // Strip trailing version _v2 etc. for source matching
        var working = rest
        if let vRange = working.range(of: #"_v\d+$"#, options: .regularExpression) {
            working.removeSubrange(vRange)
        }

        var sourceTag = "unknown"
        let knownSuffixes = ["iphone_internal", "iphone_external", "iphone_mic", "internal", "external", "both"]
        for suffix in knownSuffixes {
            let lowered = working.lowercased()
            if lowered == suffix {
                sourceTag = suffix
                working = ""
                break
            } else if lowered.hasSuffix("_\(suffix)") {
                sourceTag = suffix
                working = String(working.dropLast(suffix.count + 1))
                break
            }
        }

        let cleanedTitle = working
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = cleanedTitle.isEmpty ? stem : cleanedTitle
        let yearMonth = String(dateString.prefix(7))
        return ParsedAudioFilename(
            title: title,
            dateString: dateString,
            timeString: timeString,
            yearMonth: yearMonth,
            sourceTag: sourceTag
        )
    }

    private static func normalizeMatchKey(_ raw: String) -> String {
        let disallowed = CharacterSet(charactersIn: " _-./()（）【】[]「」")
        return raw.lowercased().components(separatedBy: disallowed).joined()
    }

    private static func stripMeetingAppSuffix(from normalizedTitleKey: String) -> String {
        let appSuffixes = [
            "microsoftteams", "msteams", "teams",
            "googlemeet", "meet",
            "zoommeeting", "zoom",
            "webexmeeting", "webex",
            "tencentmeeting", "voovmeeting", "voov",
            "wechat", "feishu", "lark", "slack", "facetime", "dingtalk"
        ]
        for suffix in appSuffixes where normalizedTitleKey.hasSuffix(suffix) {
            let trimmed = String(normalizedTitleKey.dropLast(suffix.count))
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return normalizedTitleKey
    }

    private static func findBestArtifactMatch(
        in candidates: [URL],
        includeParent: Bool,
        dateCompact: String,
        dateISO: String,
        timeCompact: String?,
        titleKey: String,
        strippedTitleKey: String
    ) -> URL? {
        var bestURL: URL? = nil
        var bestScore = -1

        for url in candidates {
            let hint = includeParent
                ? "\(url.deletingLastPathComponent().lastPathComponent) \(url.lastPathComponent)"
                : url.lastPathComponent
            guard hint.contains(dateCompact) || hint.contains(dateISO) else { continue }

            let key = normalizeMatchKey(hint)
            let matchesFullTitle = !titleKey.isEmpty && key.contains(titleKey)
            let matchesStrippedTitle = !strippedTitleKey.isEmpty && key.contains(strippedTitleKey)
            let matchesExactTime: Bool = {
                guard let timeCompact, !timeCompact.isEmpty else { return false }
                return hint.contains("\(dateCompact)_\(timeCompact)")
                    || hint.contains("\(dateCompact)-\(timeCompact)")
                    || hint.contains("\(dateISO)_\(timeCompact)")
                    || hint.contains("\(dateISO) \(timeCompact)")
            }()

            // A title alone cannot identify two consecutive recordings. Keep legacy date-only notes.
            if timeCompact != nil, !matchesExactTime,
               hint.range(of: "(?:\(dateCompact)|\(dateISO))[_ -][0-9]{4}(?![0-9])",
                          options: .regularExpression) != nil { continue }
            guard matchesFullTitle || matchesStrippedTitle || matchesExactTime else { continue }

            var score = 0
            if matchesExactTime { score += 10 }
            if matchesFullTitle { score += 5 }
            else if matchesStrippedTitle { score += 3 }

            if url.lastPathComponent.lowercased().hasSuffix(".minutes.md") { score += 1 }
            if score > bestScore {
                bestScore = score
                bestURL = url
            }
        }
        return bestURL
    }

    private static func collectFiles(in root: URL, matchingExtensions exts: Set<String>) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        var found: [URL] = []
        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            if name.hasPrefix(".") || name.hasPrefix("._") { continue }
            let lowerName = name.lowercased()
            if lowerName.hasSuffix(".tmp") || lowerName.hasSuffix(".part") || lowerName.hasSuffix(".crdownload") {
                continue
            }
            if ScreenArtifactNaming.isCompanionScreenVideoFilename(lowerName) {
                continue
            }
            let ext = fileURL.pathExtension.lowercased()
            if exts.contains(ext) {
                found.append(fileURL)
            }
        }
        return found
    }

    public static func probeDurationSeconds(for url: URL) -> Double {
        let asset = AVURLAsset(url: url)
        let duration = asset.duration
        guard duration.isNumeric, duration.timescale > 0 else { return 0 }
        let sec = CMTimeGetSeconds(duration)
        return sec.isFinite && sec > 0 ? sec : 0
    }

    public static func scanRecordings(
        driveRoot: URL = RecordingOutputNaming.defaultMeetingMinutesDirectory,
        obsidianRoot: URL = RecordingLibraryScanner.defaultObsidianTranscriptDirectory,
        localOutputRoot: URL = RecordingLibraryScanner.defaultLocalOutputDirectory,
        includeExternalVaults: Bool = true,
        processedLedgerURL: URL? = nil
    ) -> [ArchivedRecordingItem] {
        let audioFiles = collectFiles(in: driveRoot, matchingExtensions: supportedAudioExtensions)
        let obsidianNotes = includeExternalVaults ? collectFiles(in: obsidianRoot, matchingExtensions: ["md"]) : []
        let minutesFiles = includeExternalVaults
            ? collectFiles(in: localOutputRoot, matchingExtensions: ["md"])
                .filter { $0.lastPathComponent.lowercased().contains("minutes") }
            : []
        let allJSONFiles = includeExternalVaults
            ? collectFiles(in: localOutputRoot, matchingExtensions: ["json"])
            : []
        let jsonPaths = Set(allJSONFiles.map { $0.standardizedFileURL.path })
        let minutesJSONFiles = allJSONFiles.filter {
            let lower = $0.lastPathComponent.lowercased()
            return lower.hasSuffix(".minutes.json") && !lower.hasSuffix(".minutes.en.json")
        }
        let englishMinutesJSONFiles = allJSONFiles.filter {
            $0.lastPathComponent.lowercased().hasSuffix(".minutes.en.json")
        }
        let briefFiles = includeExternalVaults
            ? collectFiles(in: localOutputRoot, matchingExtensions: ["md"])
                .filter { $0.lastPathComponent.lowercased().contains("visual-brief") }
            : []
        let resolvedLedgerURL = processedLedgerURL
        let sharedSyncDir = driveRoot.appendingPathComponent(".mmp-sync", isDirectory: true)
        let notionLedgerMap = loadProcessedLedgerNotionMap(from: resolvedLedgerURL, sharedSyncDir: sharedSyncDir)

        let rootPath = driveRoot.standardizedFileURL.path

        var items: [ArchivedRecordingItem] = []
        items.reserveCapacity(audioFiles.count)

        for fileURL in audioFiles {
            let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sizeBytes = Int64(vals?.fileSize ?? 0)
            guard sizeBytes > 0 else { continue }
            let modifiedAt = vals?.contentModificationDate ?? Date()
            let parsed = parseAudioFilename(fileURL.lastPathComponent, fallbackDate: modifiedAt)
            let dateCompact = parsed.dateString.replacingOccurrences(of: "-", with: "")
            let timeCompact = parsed.timeString?.replacingOccurrences(of: ":", with: "")
            let titleKey = normalizeMatchKey(parsed.title)
            let strippedTitleKey = stripMeetingAppSuffix(from: titleKey)

            let matchedObsidian = findBestArtifactMatch(
                in: obsidianNotes,
                includeParent: false,
                dateCompact: dateCompact,
                dateISO: parsed.dateString,
                timeCompact: timeCompact,
                titleKey: titleKey,
                strippedTitleKey: strippedTitleKey
            )

            let matchedMinutes = findBestArtifactMatch(
                in: minutesFiles,
                includeParent: true,
                dateCompact: dateCompact,
                dateISO: parsed.dateString,
                timeCompact: timeCompact,
                titleKey: titleKey,
                strippedTitleKey: strippedTitleKey
            )

            // Native caches may hold many meetings in one folder. Pair files by
            // their common stem, even when the requested translation is absent.
            let minutesStem = matchedMinutes.flatMap {
                $0.lastPathComponent.lowercased().hasSuffix(".minutes.md") ? $0.deletingPathExtension() : nil
            }
            let matchedMinutesJSON: URL? = {
                if let stem = minutesStem {
                    let sibling = stem.appendingPathExtension("json")
                    return jsonPaths.contains(sibling.standardizedFileURL.path) ? sibling : nil
                }
                return findBestArtifactMatch(
                    in: minutesJSONFiles,
                    includeParent: true,
                    dateCompact: dateCompact,
                    dateISO: parsed.dateString,
                    timeCompact: timeCompact,
                    titleKey: titleKey,
                    strippedTitleKey: strippedTitleKey
                )
            }()

            let matchedEnglishMinutesJSON: URL? = {
                if let stem = matchedMinutesJSON?.deletingPathExtension() ?? minutesStem {
                    let sibling = stem.appendingPathExtension("en.json")
                    return jsonPaths.contains(sibling.standardizedFileURL.path) ? sibling : nil
                }
                return findBestArtifactMatch(
                    in: englishMinutesJSONFiles,
                    includeParent: true,
                    dateCompact: dateCompact,
                    dateISO: parsed.dateString,
                    timeCompact: timeCompact,
                    titleKey: titleKey,
                    strippedTitleKey: strippedTitleKey
                )
            }()

            let matchedVisualBrief = findBestArtifactMatch(
                in: briefFiles,
                includeParent: true,
                dateCompact: dateCompact,
                dateISO: parsed.dateString,
                timeCompact: timeCompact,
                titleKey: titleKey,
                strippedTitleKey: strippedTitleKey
            )

            let fm = FileManager.default
            let candidateScreenVideo = ScreenArtifactNaming.companionScreenVideoURL(forAudioURL: fileURL)
            let matchedScreenVideo = fm.fileExists(atPath: candidateScreenVideo.path) ? candidateScreenVideo : nil
            let candidateSlidesDir = ScreenArtifactNaming.companionSlidesDirectoryURL(forAudioURL: fileURL)
            let matchedSlidesDir = fm.fileExists(atPath: candidateSlidesDir.path) ? candidateSlidesDir : nil
            let candidateManifest = ScreenArtifactNaming.companionSlidesManifestURL(forAudioURL: fileURL)
            let matchedManifest = fm.fileExists(atPath: candidateManifest.path) ? candidateManifest : nil

            let stdPath = fileURL.standardizedFileURL.path
            let relPath = stdPath.hasPrefix(rootPath + "/")
                ? String(stdPath.dropFirst(rootPath.count + 1))
                : fileURL.lastPathComponent

            let duration = probeDurationSeconds(for: fileURL)
            let ledgerNotion = notionLedgerMap[relPath] ?? notionLedgerMap[fileURL.lastPathComponent]

            items.append(
                ArchivedRecordingItem(
                    id: stdPath,
                    fileURL: fileURL,
                    fileName: fileURL.lastPathComponent,
                    relativePath: relPath,
                    title: parsed.title,
                    dateString: parsed.dateString,
                    timeString: parsed.timeString,
                    yearMonth: parsed.yearMonth,
                    sourceTag: parsed.sourceTag,
                    fileSizeBytes: sizeBytes,
                    durationSeconds: duration,
                    modifiedAt: modifiedAt,
                    obsidianTranscriptURL: matchedObsidian,
                    localMinutesMarkdownURL: matchedMinutes,
                    localMinutesJSONURL: matchedMinutesJSON,
                    localEnglishMinutesJSONURL: matchedEnglishMinutesJSON,
                    screenVideoURL: matchedScreenVideo,
                    slidesDirectoryURL: matchedSlidesDir,
                    slidesManifestURL: matchedManifest,
                    visualBriefMarkdownURL: matchedVisualBrief,
                    notionPageURL: ledgerNotion?.pageURL,
                    notionSyncStatus: ledgerNotion?.status
                )
            )
        }

        items.sort { lhs, rhs in
            if lhs.dateString != rhs.dateString {
                return lhs.dateString > rhs.dateString
            }
            if let lt = lhs.timeString, let rt = rhs.timeString, lt != rt {
                return lt > rt
            }
            return lhs.modifiedAt > rhs.modifiedAt
        }
        return items
    }
}

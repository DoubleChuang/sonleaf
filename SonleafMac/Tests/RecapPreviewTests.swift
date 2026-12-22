import Foundation
import Testing
import MacRecorderCore
import MeetingRecorderKit
@testable import MeetingRecorderMac

struct RecapPreviewTests {
    @Test func sameFolderDoesNotMixMeetings() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = root.appendingPathComponent("drive")
        let cache = root.appendingPathComponent("cache")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)

        let stem = "20261214_1400_Review"
        try Data(repeating: 1, count: 1024).write(to: drive.appendingPathComponent(stem + "_external.m4a"))
        let md = cache.appendingPathComponent(stem + ".minutes.md")
        let json = cache.appendingPathComponent(stem + ".minutes.json")
        let en = cache.appendingPathComponent(stem + ".minutes.en.json")
        try Data("Markdown only".utf8).write(to: md)
        try Data(#"{"metadata":{},"executiveSummary":"本次會議"}"#.utf8).write(to: json)
        try Data(#"{"metadata":{},"executiveSummary":"Other"}"#.utf8)
            .write(to: cache.appendingPathComponent("20261214_1410_Review.minutes.en.json"))

        let items = RecordingLibraryScanner.scanRecordings(
            driveRoot: drive, obsidianRoot: root.appendingPathComponent("empty"),
            localOutputRoot: cache, processedLedgerURL: root.appendingPathComponent("missing.json")
        )
        let item = try #require(items.first)
        #expect(item.localMinutesJSONURL?.standardizedFileURL == json.standardizedFileURL)
        #expect(item.localEnglishMinutesJSONURL == nil)
        func read(preview: Bool = true) throws -> ResolvedEmailMinutesData {
            try MacWorkflowController.resolveMinutes(for: item, record: nil, vaultBookmark: nil,
                                                     bookmarkResolver: DefaultBookmarkResolver(), previewOnly: preview)
        }
        let zh = try read()
        #expect(zh.chineseMinutes.executiveSummary == "本次會議")
        #expect(zh.englishMinutes == nil)
        #expect(zh.minutesMarkdown.isEmpty)
        #expect(try read(preview: false).minutesMarkdown == "Markdown only")

        // A translation written after the library scan is still discoverable.
        try Data(#"{"metadata":{},"executiveSummary":"This meeting"}"#.utf8).write(to: en)
        let both = try read()
        #expect(both.englishMinutes?.executiveSummary == "This meeting")
        #expect(both.englishMinutes?.metadata.time == both.chineseMinutes.metadata.time)

        try Data("malformed".utf8).write(to: json)
        #expect(try read().chineseMinutes.executiveSummary == "Markdown only")
        let stale = RecordingWorkflowRecord(recordingFileName: item.fileName, transcriptText: "",
            minutesMarkdownPath: cache.appendingPathComponent("missing.minutes.md").path,
            minutesJSONPath: nil, deliveryReport: .init(recordingFileName: item.fileName, results: []))
        let fallback = try MacWorkflowController.resolveMinutes(for: item, record: stale, vaultBookmark: nil,
                                                               bookmarkResolver: DefaultBookmarkResolver())
        #expect(fallback.minutesMarkdownURL?.standardizedFileURL == md.standardizedFileURL)
        #expect(fallback.minutesMarkdown == "Markdown only")
        try Data().write(to: md)
        #expect(throws: AppStoreError.self) { try read() }
    }

    @Test func bodiesMatchEmailAndRespectCurrentOptions() async throws {
        let zh = MeetingMinutesDocument(
            metadata: MinutesMetadata(title: "規劃", date: "2026-12-14", sourceFile: "sample", generatedAt: ""),
            executiveSummary: "确认星期五交付"
        )
        var en = zh
        en.executiveSummary = "Delivery on Friday"
        let url = "https://example.org/recap"
        let data = ResolvedEmailMinutesData(chineseMinutes: zh, englishMinutes: nil, minutesMarkdown: "",
                                           minutesMarkdownURL: nil, minutesJSONURL: nil, englishMinutesJSONURL: nil,
                                           driveURL: url, notionPageURL: nil)
        for language in EmailRecapLanguage.allCases {
            for includeLinks in [true, false] {
                let key = RecapPreview.Key(language: language, includeLinks: includeLinks, hasTranslation: true)
                let preview = try await RecapPreview.render(key: key, minutes: data, english: en, sourceTag: "external")
                #expect(preview.key == key)
                #expect(preview.htmlBody.contains(url) == includeLinks)
                #expect(preview.plainTextBody.contains(url) == includeLinks)
                #expect(preview.htmlBody.contains(en.executiveSummary) == (language != .chinese))
                #expect(preview.plainTextBody.contains("確認星期五交付") == (language != .english))
                #expect(preview.htmlBody == EmailMIMEBuilder.renderHTMLBody(
                    minutes: zh, englishMinutes: en, language: language,
                    driveURL: includeLinks ? url : nil, sourceTag: "external"
                ))
            }
        }
    }

    @Test func cancelledRenderCannotPublish() async {
        let doc = MeetingMinutesDocument(
            metadata: MinutesMetadata(title: "Sample", date: "2026-12-14", sourceFile: "demo", generatedAt: ""),
            executiveSummary: "Preview"
        )
        let data = ResolvedEmailMinutesData(chineseMinutes: doc, englishMinutes: nil, minutesMarkdown: "",
                                           minutesMarkdownURL: nil, minutesJSONURL: nil, englishMinutesJSONURL: nil,
                                           driveURL: nil, notionPageURL: nil)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await RecapPreview.render(key: .init(language: .chinese, includeLinks: true, hasTranslation: false),
                                                 minutes: data, english: nil, sourceTag: "external")
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}

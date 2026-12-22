import WebKit
import Foundation
import AppKit
import SwiftUI
import Testing
import MeetingRecorderKit
@testable import MeetingRecorderMac

struct RecapWebPreviewTests {
    private static func fixture() -> MeetingMinutesDocument {
        let topics = (0..<12).map { i in
            MinutesTopic(title: "議題 \(i)", summary: "追蹤上次會議的進度，並確認下次的安排。", keyPoints: (0..<26).map { j in
                String(format: "[%02d:%02d:15] 第 %d 項。", i / 6, (i % 6) * 10 + j / 3, j) + "各小組將在星期五再次確認詳細資料、數量、交貨日期和下一次會議的安排。"
            })
        }
        return MeetingMinutesDocument(
            metadata: MinutesMetadata(title: "季度會議", date: "2026-12-14", time: "09:00", duration: "02:00:00", sourceFile: "sample.m4a", generatedAt: ""),
            executiveSummary: "會議進度及交付安排", topics: topics,
            actionItems: (1...20).map { MinutesActionItem(id: "ACT-\($0)", task: "更新資料 \($0)", owner: "Sample", dueDate: "2026-12-18") }
        )
    }

    @Test func longRecapRenderContainsAllSectionsAndCSP() async throws {
        let doc = Self.fixture()
        let minutes = ResolvedEmailMinutesData(
            chineseMinutes: doc, englishMinutes: nil, minutesMarkdown: "", minutesMarkdownURL: nil,
            minutesJSONURL: nil, englishMinutesJSONURL: nil, driveURL: nil, notionPageURL: nil
        )
        let key = RecapPreview.Key(language: .chinese, includeLinks: true, hasTranslation: false)
        let preview = try await RecapPreview.render(key: key, minutes: minutes, english: nil, sourceTag: "external")
        #expect(preview.htmlBody.count > 12000)
        #expect(preview.htmlBody.contains("季度會議"))
        #expect(preview.htmlBody.contains("<head>"))
        #expect(preview.htmlBody.contains("更新資料 20"))
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil))
    func longRecapStaysLoadedAcrossUnrelatedUpdates() async throws {
        _ = NSApplication.shared
        let doc = Self.fixture()
        let minutes = ResolvedEmailMinutesData(
            chineseMinutes: doc, englishMinutes: nil, minutesMarkdown: "", minutesMarkdownURL: nil,
            minutesJSONURL: nil, englishMinutesJSONURL: nil, driveURL: nil, notionPageURL: nil
        )
        let start = ContinuousClock.now
        let key = RecapPreview.Key(language: .chinese, includeLinks: true, hasTranslation: false)
        let preview = try await RecapPreview.render(key: key, minutes: minutes, english: nil, sourceTag: "external")
        var failed = false
        let host = NSHostingView(rootView: RichHTMLRecapPreviewView(html: preview.htmlBody) { failed = true })
        host.frame = NSRect(x: 0, y: 0, width: 740, height: 300)
        host.layoutSubtreeIfNeeded()
        func web(_ node: NSView) -> WKWebView? {
            if let wk = node as? WKWebView { return wk }
            for child in node.subviews { if let wk = web(child) { return wk } }
            return nil
        }
        let wk = try #require(web(host))
        for _ in 0..<400 {
            if failed || (!wk.isLoading && wk.title == "季度會議") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        print("Recap preview (312 points, 20 actions)", ContinuousClock.now - start)
        #expect(wk.title == "季度會議")
        #expect(!failed)
        let length = try await wk.evaluateJavaScript("document.body.innerText.length") as? Int
        #expect((length ?? 0) > 12000)
        #expect(wk.configuration.defaultWebpagePreferences.allowsContentJavaScript == false)
        #expect(!wk.configuration.websiteDataStore.isPersistent)
        #expect(wk.url?.absoluteString == "about:blank")
        let csp = try await wk.evaluateJavaScript("document.querySelector('meta[http-equiv]').content") as? String
        #expect(csp?.contains("default-src 'none'") == true)
        _ = try await wk.evaluateJavaScript("document.body.dataset.live = 'kept'")
        for _ in 0..<10 {
            host.rootView = RichHTMLRecapPreviewView(html: preview.htmlBody) { failed = true }
            host.layoutSubtreeIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(200))
        let marker = try await wk.evaluateJavaScript("document.body.dataset.live") as? String
        #expect(marker == "kept")
    }
}

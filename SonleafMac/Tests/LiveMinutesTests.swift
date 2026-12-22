import Foundation
import AVFoundation
import SwiftUI
import Testing
@testable import MacRecorderCore
@testable import MeetingRecorderMac

@Suite(.serialized)
struct LiveMinutesTests {
    @Test func audioOverflowPreservesSourceClock() async throws {
        let feed = LiveAudioFeed(capacity: 2)
        for value in 1...4 { feed.offer([Float(value)], rate: 2) }
        feed.finish()
        feed.offer([5], rate: 2)
        var retained: [Double] = []
        for await p in feed.packets { retained.append(p.start) }
        #expect(retained == [1, 1.5])
    }

    @Test func archiveContainsAllFramesEvenWithSlowDraft() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let feed = LiveAudioFeed(capacity: 2)
        let writer = try AudioSampleFileWriter(
            outputURL: temp.appendingPathComponent("test.m4a"),
            encoding: AudioEncodingConfig(format: .m4a, bitrateBps: 48_000, sampleRateHz: 48_000, channelCount: 1),
            sessionStagingRootURL: temp.appendingPathComponent("stage"), segmentDurationSeconds: 1, preview: feed)
        let wave = (0..<4800).map { Float(sin(Double($0) * 0.1) * 0.5) }
        for _ in 0..<24 { try writer.append(interleavedFloatSamples: wave, sourceSampleRate: 48_000) }
        let result = try await writer.finish()
        #expect(result.durationSeconds >= 2.35 && result.durationSeconds <= 2.55)
        #expect(result.fileSizeBytes > 1000)
        var packets = 0
        var last = 0.0
        for await p in feed.packets { packets += 1; last = p.end }
        #expect(packets == 2)
        #expect(abs(last - 2.4) < 0.001)
        #expect(writer.framesCapturedCount == 115_200)
    }

    @Test func speechWindowPrefersPausesWithHardLimit() {
        var silence = DraftWindowClock(start: 0)
        let result41 = !silence.shouldClose(end: 11.9, duration: 0.5, rms: 0)
        #expect(result41)
        let result42 = silence.shouldClose(end: 12.1, duration: 0.2, rms: 0)
        #expect(result42)
        var continuous = DraftWindowClock(start: 100)
        let result44 = !continuous.shouldClose(end: 124.9, duration: 0.1, rms: 0.5)
        #expect(result44)
        let result45 = continuous.shouldClose(end: 125, duration: 0.1, rms: 0.5)
        #expect(result45)
    }

    @Test func separateTrialStartFromUnqualifiedDeadline() {
        let source = "下星期開始試行，請在星期五前提交。"
        let note = LiveBilingualNotes.validated(kind: .action, zh: "下星期五之前提交。",
            en: "Submit before Friday next week.", source: source)
        #expect(note?.chinese == "星期五之前提交。")
        #expect(note?.english == "Submit before Friday.")
        #expect(LiveBilingualNotes.alignWeekday("下星期五提交。", source: "Submit next Friday.") == "下星期五提交。")
        #expect(LiveBilingualNotes.alignWeekday("Submit next Friday.", source: "下週五提交") == "Submit next Friday.")
    }

    @Test func amountAndLanguagePairs() {
        #expect(LiveBilingualNotes.validated(kind: .action, zh: "週五一起跟進 12 件", en: "Review 12 items together on Friday.", source: "12 items") != nil)
        #expect(LiveBilingualNotes.validated(kind: .action, zh: "跟進 18 件", en: "Review 12 items.", source: "12 items") == nil)
        #expect(LiveBilingualNotes.validated(kind: .decision, zh: "接受 18 件", en: "Accept 18 items.", source: "12 items") == nil)
        #expect(LiveBilingualNotes.validated(kind: .action, zh: "Update", en: "Update", source: "Update") == nil)
    }

    static func note(_ text: String) -> LiveNote {
        LiveNote(kind: .action, chinese: "週五更新清單", english: text)
    }

    @MainActor static func fixture() -> LiveMinutesDraft {
        LiveMinutesDraft(title: "Sample", render: { [note($0)] }, translate: { note($0) })
    }

    @MainActor @Test func stopIsSynchronousEvenDuringTailAndNextRecording() async throws {
        let first = Self.fixture()
        first.receive(.partial(0, "Review"))
        first.receive(.segment(0, 17, "Update inventory on Friday", false))
        first.receive(.segment(0, 17, "Stale", false))
        try await Self.waitUntil { first.pending == 0 }
        first.receive(.partial(17, "Check remaining"))
        let start = ContinuousClock.now
        first.stop(title: "Review")
        #expect(first.stopped && !first.drained)
        #expect(first.sections.count == 1)
        #expect(first.sections.first?.notes.first?.english == "Update inventory on Friday")
        #expect(first.partial == "Check remaining")
        print("evidence: precomputed actions visible on stop", ContinuousClock.now - start)
        first.associate(with: URL(fileURLWithPath: "/sample/1359.m4a"))
        let second = Self.fixture()
        second.associate(with: URL(fileURLWithPath: "/sample/1400.m4a"))
        first.receive(.segment(17, 19, "Check remaining stock", false))
        first.receive(.drained)
        first.receive(.partial(19, "stale"))
        try await Self.waitUntil { first.pending == 0 }
        #expect(first.sections.last?.notes.first?.english == "Check remaining stock")
        #expect(first.partial.isEmpty && first.drained)
        let firstURL = try #require(first.archive)
        #expect(!second.matches(firstURL))
        #expect(second.sections.isEmpty)
    }

    @MainActor @Test func longMeetingAndLastPartialWindow() async throws {
        let draft = Self.fixture()
        for i in 0..<207 {
            let start = Double(i * 20)
            draft.receive(.segment(start, start + 20, "Item \(i)", false))
            await Task.yield()
        }
        draft.stop(title: "Sample")
        draft.receive(.segment(4140, 4141.5, "Closing task", false))
        draft.receive(.drained)
        try await Self.waitUntil { draft.pending == 0 }
        #expect(draft.sections.count == 208)
        #expect(draft.sections.last?.time == "01:09:00")
        let bilingual = draft.sections.flatMap(\.notes).allSatisfy(\.isBilingual)
        #expect(bilingual)
        #expect(draft.sections.last?.notes.first?.english == "Closing task")
    }

    @MainActor @Test func interruptionNeverBecomesSuccess() async throws {
        let draft = Self.fixture()
        draft.receive(.segment(0, 2, "", true))
        draft.receive(.unavailable("No access"))
        draft.stop(title: "Offline")
        try await Self.waitUntil { draft.pending == 0 }
        #expect(draft.hasGaps && draft.issue == "No access")
        #expect(draft.sections.first?.notes.isEmpty == true)
    }

    @MainActor static func waitUntil(_ check: () -> Bool) async throws {
        for _ in 0..<300 {
            if check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Draft failed to drain")
    }

    // Opt in only on a Mac with local language assets. No microphone, files from real meetings, or provider calls.
    @Test(.enabled(if: ProcessInfo.processInfo.arguments.contains("--local-minutes-smoke") ||
        ProcessInfo.processInfo.environment["MMP_NATIVE_MINUTES_SMOKE"] == "1"))
    func nativeBilingualExample() async throws {
        for text in ["We agreed to continue with the trial. Alex will deliver the revised schedule on Friday.",
                     "我哋決定下星期開始試行，請陳小姐星期五之前將新時間表交畀團隊。"] {
            let start = ContinuousClock.now
            let notes = await LiveBilingualNotes.render(text)
            print("demo:", ContinuousClock.now - start, notes)
            #expect(!notes.isEmpty && notes.allSatisfy(\.isBilingual))
            let action = try #require(notes.first { $0.kind == .action })
            #expect(action.chinese.contains(text.hasPrefix("We") ? "Alex" : "陳小姐"))
            #expect(!action.english.lowercased().contains("next week"))
            #expect(!action.chinese.contains("下星期五"))
        }
    }
}

extension LiveMinutesTests {
    @MainActor @Test func stalledModelFallsBackOnceWithoutBlockingLaterWindows() async throws {
        let draft = LiveMinutesDraft(title: "Deadline", timeout: .milliseconds(20), render: { _ in
            try? await Task.sleep(for: .seconds(15))
            return []
        }, translate: { LiveNote(kind: .excerpt, chinese: "待核對", english: $0) })
        draft.receive(.segment(0, 20, "First", false))
        draft.receive(.segment(20, 21, "Last", false))
        draft.stop(title: "Deadline")
        draft.receive(.drained)
        try await Self.waitUntil { draft.pending == 0 }
        #expect(draft.literalCount == 2)
        #expect(draft.sections.last?.notes.first?.english == "Last")
    }

    @MainActor @Test func captionNeverUsesAnUnrelatedHypothesis() async throws {
        let draft = Self.fixture()
        draft.receive(.partial(0, "First version"))
        try await Self.waitUntil { draft.caption != nil }
        #expect(draft.caption == "週五更新清單")
        draft.receive(.partial(0, "New version"))
        #expect(draft.caption == nil)
        draft.receive(.segment(0, 16, "New version", false))
        draft.receive(.partial(16, "核對清單"))
        try await Self.waitUntil { draft.caption != nil }
        #expect(draft.caption == "核對清單")
        draft.cancel()
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil))
    func renderBilingualDraft() async throws {
        _ = NSApplication.shared
        let draft = LiveMinutesDraft(title: "Sample", render: { _ in
            [LiveNote(kind: .action, chinese: "Alex 將於星期五提交修訂後的時間表。", english: "Alex will submit the revised schedule on Friday."),
             LiveNote(kind: .decision, chinese: "團隊同意繼續試行。", english: "The team agreed to continue the trial."),
             LiveNote(kind: .highlight, chinese: "首輪測試已完成。", english: "The first round of testing is complete.")]
        }, translate: { Self.note($0) })
        draft.receive(.segment(0, 20, "Sample", false))
        draft.stop(title: "Sample")
        draft.receive(.drained)
        try await Self.waitUntil { draft.pending == 0 }
        let host = NSHostingView(rootView: LiveMinutesCard(draft: draft).padding(20)
            .frame(width: 560, height: 610, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 610)
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        #expect(data.count > 5000)
        if let directory = ProcessInfo.processInfo.environment["MMP_LIVE_PREVIEW_DIRECTORY"] {
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("live.png"), options: .atomic)
        }
    }
}

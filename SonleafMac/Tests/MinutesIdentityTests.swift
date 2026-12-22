import Foundation
import Testing
@testable import MacRecorderCore

@Suite("Minutes identity")
struct MinutesIdentityTests {
    @Test func adjacentRecordingsAreIndependent() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let audio = root.appendingPathComponent("audio")
        let notes = root.appendingPathComponent("notes")
        let output = root.appendingPathComponent("output")
        let early = output.appendingPathComponent("20260110_1000_review")
        for folder in [audio, notes, early] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for time in ["1000", "1001"] {
            try Data([1]).write(to: audio.appendingPathComponent("20260110_\(time)_Review_internal.m4a"))
        }
        try Data([1]).write(to: notes.appendingPathComponent("20260110_1000_Review 逐字稿.md"))
        for ext in ["minutes.md", "minutes.json", "minutes.en.json", "visual-brief.md"] {
            try Data([1]).write(to: early.appendingPathComponent("review.\(ext)"))
        }
        func scan() -> [ArchivedRecordingItem] {
            RecordingLibraryScanner.scanRecordings(driveRoot: audio, obsidianRoot: notes,
                localOutputRoot: output, processedLedgerURL: root.appendingPathComponent("unused"))
        }
        let first = scan()
        #expect(first.first { $0.timeString == "10:00" }?.localMinutesMarkdownURL != nil)
        let second = try #require(first.first { $0.timeString == "10:01" })
        #expect(second.obsidianTranscriptURL == nil)
        #expect(second.localMinutesMarkdownURL == nil)
        #expect(second.localMinutesJSONURL == nil)
        #expect(second.localEnglishMinutesJSONURL == nil)
        #expect(second.visualBriefMarkdownURL == nil)
        let late = output.appendingPathComponent("20260110_1001_review")
        try fm.createDirectory(at: late, withIntermediateDirectories: true)
        let target = late.appendingPathComponent("review.minutes.md")
        try Data([1]).write(to: target)
        let refreshed = try #require(scan().first { $0.timeString == "10:01" })
        #expect(refreshed.localMinutesMarkdownURL?.standardizedFileURL == target.standardizedFileURL)
        #expect(refreshed.localEnglishMinutesJSONURL == nil)
    }
}

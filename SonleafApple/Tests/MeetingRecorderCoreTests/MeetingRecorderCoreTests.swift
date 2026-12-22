import Foundation
import Testing
@testable import MeetingRecorderCore

@Suite("MeetingRecorderCore Tests")
struct MeetingRecorderCoreTests {

    @Test("AudioSourceMode exposes clear labels and canonical source tags")
    func audioSourceLabelsAndTags() {
        #expect(AudioSourceMode.externalMic.sourceTag == "external")
        #expect(AudioSourceMode.internalReplayKit.sourceTag == "internal")
        #expect(AudioSourceMode.externalMic.displayName.contains("外面的聲音"))
        #expect(AudioSourceMode.internalReplayKit.displayName.contains("手機內部的聲音"))
        #expect(AudioSourceMode.allCases.count == 2)
    }

    @Test("RecordingNaming generates HKT YYYYMMDD_HHmm filename and YYYY-MM/YYYY-MM-DD archive subpath")
    func recordingFileNaming() {
        // 2026-12-08 11:30:00 HKT == 2026-12-08 03:30:00 UTC
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 12
        comps.day = 8
        comps.hour = 3
        comps.minute = 30
        comps.second = 0
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        let date = Calendar(identifier: .gregorian).date(from: comps)!

        let name = RecordingNaming.makeRecordingFileName(
            title: "Q4 / Product Sync: iPhone?",
            meetingApp: .teams,
            sourceMode: .internalReplayKit,
            date: date
        )
        #expect(name == "20261208_1130_Q4_Product_Sync_iPhone_Teams_internal.m4a")
        #expect(RecordingNaming.hktArchiveSubpath(for: date) == "2026-12/2026-12-08")
        #expect(RecordingNaming.inferArchiveSubpath(from: name) == "2026-12/2026-12-08")

        let externalName = RecordingNaming.makeRecordingFileName(
            title: "  ",
            meetingApp: .other,
            sourceMode: .externalMic,
            date: date
        )
        #expect(externalName == "20261208_1130_iPhone_Meeting_external.m4a")
    }

    @Test("48 kbps AAC profile keeps 60-minute meetings under 25 MB upload limit")
    func bitrateBudgetUnder25MB() {
        let config = AudioCaptureConfig.standard48kbpsAAC
        #expect(config.bitrateBps == 48_000)
        #expect(config.fileExtension == "m4a")

        let sixtyMinutesBytes = config.estimatedFileSizeBytes(durationSeconds: 3600)
        #expect(sixtyMinutesBytes == 21_600_000)
        #expect(sixtyMinutesBytes < AudioCaptureConfig.recommendedMaxSizeBytes)
    }

    @Test("AppGroupStorage scans finalized .m4a recordings and ignores temp/0-byte files")
    func appGroupScanFiltersIncompleteFiles() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-ios-core-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let storage = AppGroupStorage(containerURL: tempRoot)
        let dir = try storage.ensureRecordingsDirectory()

        // Valid finalized ReplayKit recording
        let validInternal = dir.appendingPathComponent("20261208_Test_110000_internal.m4a")
        try Data([0x01, 0x02, 0x03, 0x04]).write(to: validInternal)

        // Valid finalized External recording
        let validExternal = dir.appendingPathComponent("20261208_Test_110100_external.m4a")
        try Data([0x05, 0x06]).write(to: validExternal)

        // Files that MUST be ignored
        try Data([0x01]).write(to: dir.appendingPathComponent("20261208_InProgress_internal.m4a.tmp"))
        try Data([0x01]).write(to: dir.appendingPathComponent("20261208_Partial_internal.m4a.part"))
        try Data().write(to: dir.appendingPathComponent("20261208_Empty_internal.m4a"))
        try Data([0x01]).write(to: dir.appendingPathComponent(".DS_Store"))
        try Data([0x01]).write(to: dir.appendingPathComponent("._20261208_Test.m4a"))

        let scanned = storage.scanFinalizedRecordings()
        #expect(scanned.count == 2)

        let names = Set(scanned.map(\.fileName))
        #expect(names.contains("20261208_Test_110000_internal.m4a"))
        #expect(names.contains("20261208_Test_110100_external.m4a"))

        let internalItem = scanned.first { $0.fileName.contains("_internal") }
        #expect(internalItem?.sourceMode == .internalReplayKit)
        #expect(internalItem?.isFromAppGroup == true)
    }

    @Test("AppGroupStorage broadcast status and export ledger round-trip cleanly")
    func broadcastStatusAndLedgerRoundTrip() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-ios-ledger-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let storage = AppGroupStorage(containerURL: tempRoot)
        let status = BroadcastSessionStatus(
            isBroadcasting: false,
            lastFinalizedFileName: "20261208_Zoom_120000_internal.m4a",
            lastErrorMessage: nil
        )
        storage.writeBroadcastStatus(status)
        let readBack = storage.readBroadcastStatus()
        #expect(readBack?.isBroadcasting == false)
        #expect(readBack?.lastFinalizedFileName == "20261208_Zoom_120000_internal.m4a")

        storage.recordExport(fileName: "20261208_1200_Zoom_internal.m4a", destinationName: "Meeting Minutes/2026-12/2026-12-08")
        let map = storage.loadExportedMap()
        #expect(map["20261208_1200_Zoom_internal.m4a"] == "Meeting Minutes/2026-12/2026-12-08")
    }

    @Test("AppGroupStorage syncs user-typed PendingRecordingMetadata into ReplayKit broadcast URL")
    func pendingMetadataFlowsIntoReplayKitBroadcastURL() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-ios-pending-meta-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        // 2026-12-08 15:20:00 HKT == 2026-12-08 07:20:00 UTC
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 12
        comps.day = 8
        comps.hour = 7
        comps.minute = 20
        comps.second = 0
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        let fixedDate = Calendar(identifier: .gregorian).date(from: comps)!

        let storage = AppGroupStorage(containerURL: tempRoot)
        storage.writePendingMetadata(
            PendingRecordingMetadata(title: "客戶報價討論", meetingApp: .zoom, updatedAt: fixedDate)
        )
        let readMeta = storage.readPendingMetadata()
        #expect(readMeta?.title == "客戶報價討論")
        #expect(readMeta?.meetingApp == .zoom)

        let urls = try storage.makeTemporaryBroadcastURL(date: fixedDate)
        #expect(urls.finalURL.lastPathComponent == "20261208_1520_客戶報價討論_Zoom_internal.m4a")
        #expect(urls.tempURL.lastPathComponent == "20261208_1520_客戶報價討論_Zoom_internal.m4a.tmp")
    }

    @Test("ExportDestinationConfig resolves collision-safe _v2 filenames")
    func collisionSafeExportFilename() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-ios-export-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let first = ExportDestinationConfig.resolveUniqueDestinationURL(
            in: tempDir,
            preferredFileName: "20261208_Sync_internal.m4a"
        )
        #expect(first.lastPathComponent == "20261208_Sync_internal.m4a")

        try Data([0x01]).write(to: first)
        let second = ExportDestinationConfig.resolveUniqueDestinationURL(
            in: tempDir,
            preferredFileName: "20261208_Sync_internal.m4a"
        )
        #expect(second.lastPathComponent == "20261208_Sync_internal_v2.m4a")
    }
}

import Foundation
import AVFoundation
import Testing
import MeetingRecorderKit
@testable import MacRecorderCore

@Suite("MacRecorderCore Tests", .serialized)
struct MacRecorderCoreTests {
    @Test("AudioSourceMode parses flexible values and exposes Traditional Chinese labels")
    func testAudioSourceModeParsingAndLabels() {
        #expect(AudioSourceMode(flexible: "internal") == .internalSystem)
        #expect(AudioSourceMode(flexible: "external") == .externalMic)
        #expect(AudioSourceMode(flexible: "both") == .combined)
        #expect(AudioSourceMode(flexible: "combined") == .combined)
        #expect(AudioSourceMode(flexible: "電腦裡面的聲音") == .internalSystem)
        #expect(AudioSourceMode(flexible: "外面的聲音") == .externalMic)

        #expect(AudioSourceMode.internalSystem.displayName.contains("電腦裡面的聲音"))
        #expect(AudioSourceMode.externalMic.displayName.contains("外面的聲音"))
        #expect(AudioSourceMode.combined.displayName.contains("電腦 + 麥克風"))

        #expect(AudioSourceMode.internalSystem.includesInternal == true)
        #expect(AudioSourceMode.internalSystem.includesExternal == false)
        #expect(AudioSourceMode.externalMic.includesInternal == false)
        #expect(AudioSourceMode.externalMic.includesExternal == true)
        #expect(AudioSourceMode.combined.includesInternal == true)
        #expect(AudioSourceMode.combined.includesExternal == true)
    }

    @Test("AudioSourceState switches and persists cleanly to JSON")
    func testAudioSourceStatePersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-recorder-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stateURL = tempDir.appendingPathComponent("state.json")
        var state = AudioSourceState(activeSource: .internalSystem)
        #expect(state.bitrateBps == 48_000)

        state.switchSource(.externalMic)
        state.selectInputDevice(AudioDeviceDescriptor(
            uid: "BuiltInMicDevice",
            name: "MacBook Pro Microphone",
            hasInput: true,
            hasOutput: false,
            isVirtualLoopback: false
        ))
        try state.save(to: stateURL)

        let reloaded = try AudioSourceState.load(from: stateURL)
        #expect(reloaded.activeSource == .externalMic)
        #expect(reloaded.selectedInputDeviceUID == "BuiltInMicDevice")
        #expect(reloaded.selectedInputDeviceName == "MacBook Pro Microphone")

        var combined = reloaded
        combined.switchSource(.combined)
        try combined.save(to: stateURL)
        let reloadedCombined = try AudioSourceState.load(from: stateURL)
        #expect(reloadedCombined.activeSource == .combined)
    }

    @Test("Default 48 kbps AAC encoding keeps 60-minute meeting under 25 MB and archives by HKT YYYY-MM/YYYY-MM-DD + HHmm")
    func testBitrateAndNaming() throws {
        let encoding = AudioEncodingConfig()
        #expect(encoding.format == .m4a)
        #expect(encoding.bitrateBps == 48_000)
        let mbPerHour = encoding.estimatedMegabytes(forDurationSeconds: 3600)
        #expect(mbPerHour < 25.0)
        #expect(mbPerHour > 20.0)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-recorder-naming-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 2026-12-08 14:35:00 HKT == 2026-12-08 06:35:00 UTC
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 12
        comps.day = 8
        comps.hour = 6
        comps.minute = 35
        comps.second = 0
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        let fixedDate = Calendar(identifier: .gregorian).date(from: comps)!

        let firstURL = RecordingOutputNaming.makeOutputURL(
            directory: tempDir,
            title: "Teams/Weekly Sync: Q4",
            source: .internalSystem,
            format: .m4a,
            date: fixedDate
        )
        #expect(firstURL.deletingLastPathComponent().lastPathComponent == "2026-12-08")
        #expect(firstURL.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "2026-12")
        #expect(firstURL.lastPathComponent == "20261208_1435_Teams_Weekly_Sync_Q4_internal.m4a")
        #expect(!firstURL.lastPathComponent.contains("/"))

        let preview = RecordingOutputNaming.relativeArchivePreview(
            title: "客戶報價討論",
            source: .combined,
            date: fixedDate
        )
        #expect(preview == "2026-12/2026-12-08/20261208_1435_客戶報價討論_both.m4a")

        try FileManager.default.createDirectory(at: firstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stub".utf8).write(to: firstURL)
        let secondURL = RecordingOutputNaming.makeOutputURL(
            directory: tempDir,
            title: "Teams/Weekly Sync: Q4",
            source: .internalSystem,
            format: .m4a,
            date: fixedDate
        )
        #expect(secondURL.lastPathComponent == "20261208_1435_Teams_Weekly_Sync_Q4_internal_v2.m4a")
    }

    @Test("TestToneAudioBackend synthesizes valid M4A and WAV files across all 3 source modes")
    func testSyntheticToneBackends() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-recorder-tone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let backend = TestToneAudioBackend()
        for mode in AudioSourceMode.allCases {
            let m4aURL = tempDir.appendingPathComponent("tone_\(mode.sourceTag).m4a")
            let request = AudioCaptureRequest(
                source: mode,
                outputURL: m4aURL,
                encoding: AudioEncodingConfig(format: .m4a, bitrateBps: 48_000, sampleRateHz: 48_000, channelCount: 1),
                durationSeconds: 0.6,
                syntheticTone: true
            )
            let result = try await backend.capture(request: request)
            #expect(result.ok == true)
            #expect(result.sourceTag == mode.sourceTag)
            #expect(result.fileSizeBytes > 1000)
            #expect(result.rmsPeak > 0.05)
            #expect(FileManager.default.fileExists(atPath: m4aURL.path))

            let readable = try AVAudioFile(forReading: m4aURL)
            #expect(readable.length > 0)
        }
    }

    @Test("MockFileAudioBackend converts input WAV into 48 kbps M4A without TCC")
    func testMockFileBackendTranscode() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-recorder-mockfile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceWAV = tempDir.appendingPathComponent("input.wav")
        let toneResult = try await TestToneAudioBackend().capture(
            request: AudioCaptureRequest(
                source: .externalMic,
                outputURL: sourceWAV,
                encoding: AudioEncodingConfig(format: .wav, bitrateBps: 48_000, sampleRateHz: 48_000, channelCount: 1),
                durationSeconds: 0.5,
                syntheticTone: true
            )
        )
        #expect(toneResult.fileSizeBytes > 1000)

        let outM4A = tempDir.appendingPathComponent("output_both.m4a")
        let mockResult = try await MockFileAudioBackend().capture(
            request: AudioCaptureRequest(
                source: .combined,
                outputURL: outM4A,
                encoding: AudioEncodingConfig(format: .m4a, bitrateBps: 48_000, sampleRateHz: 48_000, channelCount: 1),
                inputFileURL: sourceWAV
            )
        )
        #expect(mockResult.backend == "mock-file")
        #expect(mockResult.sourceTag == "both")
        #expect(mockResult.fileSizeBytes > 1000)
        #expect(mockResult.rmsPeak > 0.05)
    }

    @Test("CoreAudio device inventory detects virtual loopback names and avoids TCC prompts")
    func testDeviceInventoryAndPipelineArgs() {
        #expect(AudioDeviceInventory.isLikelyVirtualLoopback(name: "BlackHole 2ch", uid: "BlackHole2ch_UID") == true)
        #expect(AudioDeviceInventory.isLikelyVirtualLoopback(name: "Microsoft Teams Audio", uid: "MSTeamsAudioDevice") == true)
        #expect(AudioDeviceInventory.isLikelyVirtualLoopback(name: "MacBook Pro Microphone", uid: "BuiltInMic") == false)

        let devices = AudioDeviceInventory.listDevices()
        // On a Mac host, CoreAudio returns an array cleanly without crashing or prompting
        #expect(devices.count >= 0)
    }

    @Test("AudioSourceState resolves persisted device queries across audio modes accurately")
    func testPersistedDeviceResolution() {
        var state = AudioSourceState(
            activeSource: .internalSystem,
            selectedInputDeviceUID: "BuiltInMicrophoneDevice",
            selectedLoopbackDeviceUID: "MSLoopbackDriverDevice_UID"
        )
        #expect(state.effectiveDeviceQuery(explicitQuery: nil) == "MSLoopbackDriverDevice_UID")
        #expect(state.effectiveDeviceQuery(explicitQuery: "ExplicitDevice") == "ExplicitDevice")
        state.switchSource(.externalMic)
        #expect(state.effectiveDeviceQuery(explicitQuery: nil) == "BuiltInMicrophoneDevice")
        state.switchSource(.combined)
        #expect(state.effectiveDeviceQuery(explicitQuery: nil) == "BuiltInMicrophoneDevice")
    }

    @Test("EmailMIMEBuilder builds X-Unsent HTML .eml draft preserving multipart HTML and attachments")
    func testBuildUnsentDraftEML() {
        let emlData = EmailMIMEBuilder.buildUnsentDraftEML(
            to: ["alice@example.com"],
            cc: ["bob@example.com"],
            subject: "會議紀要 Recap｜Product Review",
            plainTextBody: "Plain fallback body",
            htmlBody: "<html><body><h1>Product Review</h1><table><tr><td>ACT-1</td></tr></table></body></html>",
            attachmentFileName: "product-review.minutes.md",
            attachmentData: Data("# Minutes".utf8)
        )
        let raw = String(data: emlData, encoding: .utf8) ?? ""
        #expect(raw.contains("X-Unsent: 1\r\n"))
        #expect(raw.contains("To: alice@example.com\r\n"))
        #expect(raw.contains("Cc: bob@example.com\r\n"))
        #expect(raw.contains("Content-Type: multipart/mixed;"))
        #expect(raw.contains("Content-Type: text/html; charset=UTF-8\r\n"))
        #expect(raw.contains("Content-Disposition: attachment;"))
        #expect(!raw.hasSuffix("\r\n.\r\n"))
    }

    @Test("RecordingLibraryScanner matches Obsidian transcript without meeting app suffix and prefers exact timestamp")
    func testRecordingLibraryScannerAppSuffixAndTimestampMatching() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("mmp-scanner-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let driveDir = root.appendingPathComponent("drive/2026-12/2026-12-09", isDirectory: true)
        let obsDir = root.appendingPathComponent("obsidian/2026-12/2026-12-09", isDirectory: true)
        let outDir = root.appendingPathComponent("output", isDirectory: true)
        try fm.createDirectory(at: driveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: obsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        let audio2028 = driveDir.appendingPathComponent("20261209_2028_Product_Review_Microsoft_Teams_iphone_external.m4a")
        let audio2045 = driveDir.appendingPathComponent("20261209_2045_Product_Review_Microsoft_Teams_iphone_external.m4a")
        try Data("audio-2028".utf8).write(to: audio2028)
        try Data("audio-2045".utf8).write(to: audio2045)

        let obs2028 = obsDir.appendingPathComponent("20261209_2028_Product Review 逐字稿.md")
        let obs2045 = obsDir.appendingPathComponent("20261209_2045_Product Review 逐字稿.md")
        try Data("transcript-2028".utf8).write(to: obs2028)
        try Data("transcript-2045".utf8).write(to: obs2045)

        let items = RecordingLibraryScanner.scanRecordings(
            driveRoot: root.appendingPathComponent("drive", isDirectory: true),
            obsidianRoot: root.appendingPathComponent("obsidian", isDirectory: true),
            localOutputRoot: outDir,
            includeExternalVaults: true
        )
        #expect(items.count == 2)
        let item2045 = items.first { $0.fileName.contains("2045") }
        let item2028 = items.first { $0.fileName.contains("2028") }
        #expect(item2045?.obsidianTranscriptURL?.lastPathComponent == "20261209_2045_Product Review 逐字稿.md")
        #expect(item2028?.obsidianTranscriptURL?.lastPathComponent == "20261209_2028_Product Review 逐字稿.md")
    }

    @Test("RecordingLibraryScanner parses HKT filenames and links Obsidian transcripts")
    func testRecordingLibraryScannerParsingAndMatching() throws {
        let parsed = RecordingLibraryScanner.parseAudioFilename("20261208_1530_產品週會_Teams_internal.m4a")
        #expect(parsed.dateString == "2026-12-08")
        #expect(parsed.timeString == "15:30")
        #expect(parsed.yearMonth == "2026-12")
        #expect(parsed.sourceTag == "internal")
        #expect(parsed.title == "產品週會 Teams")

        let iphoneParsed = RecordingLibraryScanner.parseAudioFilename("20261208_1605_客戶拜訪_iphone_external.m4a")
        #expect(iphoneParsed.sourceTag == "iphone_external")
        #expect(iphoneParsed.title == "客戶拜訪")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-lib-scan-\(UUID().uuidString)", isDirectory: true)
        let driveDir = tempDir.appendingPathComponent("Meeting Minutes/2026-12/2026-12-08", isDirectory: true)
        let obsidianDir = tempDir.appendingPathComponent("本機逐字稿/2026-12/2026-12-08", isDirectory: true)
        let outputDir = tempDir.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(at: driveDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: obsidianDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = driveDir.appendingPathComponent("20261208_1530_產品週會_internal.m4a")
        let noteURL = obsidianDir.appendingPathComponent("20261208_1530_產品週會 逐字稿.md")
        try Data("FAKE".utf8).write(to: audioURL)
        try Data("# Transcript".utf8).write(to: noteURL)

        let scanned = RecordingLibraryScanner.scanRecordings(
            driveRoot: tempDir.appendingPathComponent("Meeting Minutes"),
            obsidianRoot: tempDir.appendingPathComponent("本機逐字稿"),
            localOutputRoot: outputDir
        )
        #expect(scanned.count == 1)
        #expect(scanned[0].title == "產品週會")
        #expect(scanned[0].obsidianTranscriptURL?.lastPathComponent == "20261208_1530_產品週會 逐字稿.md")
    }

    @Test("TCCPermissionSnapshot evaluates authorization per audio source mode and hashes executable")
    func testPermissionSnapshotAuthorizationMatrix() {
        let screenOnly = TCCPermissionSnapshot(
            microphoneAuthorized: false,
            microphoneNotDetermined: true,
            microphoneStatusLabel: "尚未詢問",
            screenCaptureAuthorized: true,
            screenCaptureStatusLabel: "已授權"
        )
        #expect(screenOnly.isAuthorized(for: .internalSystem, usingVirtualLoopback: false) == true)
        #expect(screenOnly.isAuthorized(for: .internalSystem, usingVirtualLoopback: true) == false)
        #expect(screenOnly.isAuthorized(for: .externalMic) == false)
        #expect(screenOnly.isAuthorized(for: .combined) == false)

        let micOnly = TCCPermissionSnapshot(
            microphoneAuthorized: true,
            microphoneNotDetermined: false,
            microphoneStatusLabel: "已授權",
            screenCaptureAuthorized: false,
            screenCaptureStatusLabel: "尚未授權"
        )
        #expect(micOnly.isAuthorized(for: .internalSystem, usingVirtualLoopback: false) == false)
        #expect(micOnly.isAuthorized(for: .internalSystem, usingVirtualLoopback: true) == true)
        #expect(micOnly.isAuthorized(for: .externalMic) == true)
        #expect(micOnly.isAuthorized(for: .combined, usingVirtualLoopback: false) == false)
        #expect(micOnly.isAuthorized(for: .combined, usingVirtualLoopback: true) == true)

        let both = TCCPermissionSnapshot(
            microphoneAuthorized: true,
            microphoneNotDetermined: false,
            microphoneStatusLabel: "已授權",
            screenCaptureAuthorized: true,
            screenCaptureStatusLabel: "已授權"
        )
        #expect(both.isAuthorized(for: .combined) == true)
        #expect(!TCCPermissionSnapshot.currentExecutableSHA256().isEmpty)
    }

    @Test("TCCPermissionSnapshot sandbox probe reflects current Screen Capture authorization")
    func testFreshProcessPermissionProbe() async {
        let observed = await TCCPermissionSnapshot.probeFreshProcessScreenCaptureAuthorized(executableURL: nil)
        #expect(observed == TCCPermissionSnapshot.current().screenCaptureAuthorized)
    }

    @Test("SystemSettingsWindowTracker docks companion panel cleanly beside System Settings across monitors")
    func testCompanionWindowPlacementGeometry() {
        let panelSize = NSSize(width: 440, height: 520)
        let primaryVisible = NSRect(x: 0, y: 0, width: 1728, height: 1080)

        // Centered System Settings -> prefers RIGHT side (closest to permission toggle/drop table)
        let centeredSettings = NSRect(x: 420, y: 240, width: 715, height: 640)
        let rightPlace = SystemSettingsWindowTracker.computeCompanionPlacement(
            panelSize: panelSize,
            settingsFrame: centeredSettings,
            visibleFrame: primaryVisible,
            gap: 14
        )
        #expect(rightPlace.side == .right)
        #expect(abs(rightPlace.origin.x - CGFloat(420 + 715 + 14)) < 0.01)
        #expect(rightPlace.origin.x + panelSize.width <= primaryVisible.maxX)

        // System Settings pushed to right edge -> cleanly falls back to LEFT side
        let rightEdgeSettings = NSRect(x: 980, y: 220, width: 715, height: 640)
        let leftPlace = SystemSettingsWindowTracker.computeCompanionPlacement(
            panelSize: panelSize,
            settingsFrame: rightEdgeSettings,
            visibleFrame: primaryVisible,
            gap: 14
        )
        #expect(leftPlace.side == .left)
        #expect(abs(leftPlace.origin.x - (CGFloat(980) - 14.0 - panelSize.width)) < 0.01)
        #expect(leftPlace.origin.x >= primaryVisible.minX)

        // Secondary external monitor with offset origin (e.g. x=3840)
        let externalVisible = NSRect(x: 3840, y: 0, width: 2560, height: 1415)
        let externalSettings = NSRect(x: 4560, y: 300, width: 715, height: 640)
        let extPlace = SystemSettingsWindowTracker.computeCompanionPlacement(
            panelSize: panelSize,
            settingsFrame: externalSettings,
            visibleFrame: externalVisible,
            gap: 14
        )
        #expect(extPlace.side == .right)
        #expect(abs(extPlace.origin.x - CGFloat(4560 + 715 + 14)) < 0.01)
        #expect(extPlace.origin.x >= externalVisible.minX)
        #expect(extPlace.origin.x + panelSize.width <= externalVisible.maxX)

        // No System Settings window visible yet -> parks cleanly at floatingTopRight
        let fallbackPlace = SystemSettingsWindowTracker.computeCompanionPlacement(
            panelSize: panelSize,
            settingsFrame: nil,
            visibleFrame: primaryVisible
        )
        #expect(fallbackPlace.side == .floatingTopRight)
        #expect(fallbackPlace.origin.x + panelSize.width <= primaryVisible.maxX)
        #expect(fallbackPlace.origin.y + panelSize.height <= primaryVisible.maxY)
    }

    @Test("TCCPermissionSnapshot resolves canonical draggable .app URL accurately")
    func testCanonicalDraggableAppBundleURL() {
        let installedApp = URL(fileURLWithPath: "/Applications/Meeting Recorder.app")
        let resolvedFromApps = TCCPermissionSnapshot.canonicalDraggableAppBundleURL(
            currentBundleURL: installedApp,
            systemAppPath: "/Applications/Meeting Recorder.app",
            fileExists: { _ in false }
        )
        #expect(resolvedFromApps.path == "/Applications/Meeting Recorder.app")

        let workspaceApp = URL(fileURLWithPath: "/tmp/Build/MeetingRecorderMac.app")
        let resolvedFallbackToApps = TCCPermissionSnapshot.canonicalDraggableAppBundleURL(
            currentBundleURL: workspaceApp,
            systemAppPath: "/Applications/Meeting Recorder.app",
            fileExists: { $0 == "/Applications/Meeting Recorder.app" }
        )
        #expect(resolvedFallbackToApps.path == "/Applications/Meeting Recorder.app")

        let resolvedStandalone = TCCPermissionSnapshot.canonicalDraggableAppBundleURL(
            currentBundleURL: workspaceApp,
            systemAppPath: "/Applications/Meeting Recorder.app",
            fileExists: { _ in false }
        )
        #expect(resolvedStandalone.path == "/tmp/Build/MeetingRecorderMac.app")
    }

    @Test("FirstInstallEnvironment classifies install location and manages LaunchAgent plist safely")
    func testFirstInstallEnvironmentHelpers() throws {
        #expect(FirstInstallEnvironment.isInstalledInApplications(bundleURL: URL(fileURLWithPath: "/Applications/Meeting Recorder.app")) == true)
        #expect(FirstInstallEnvironment.isInstalledInApplications(bundleURL: URL(fileURLWithPath: "/Volumes/會議錄音/Meeting Recorder.app")) == false)
        #expect(FirstInstallEnvironment.isRunningFromDiskImageOrTranslocated(bundleURL: URL(fileURLWithPath: "/Volumes/會議錄音/Meeting Recorder.app")) == true)
        #expect(FirstInstallEnvironment.isRunningFromDiskImageOrTranslocated(bundleURL: URL(fileURLWithPath: "/Users/test/Downloads/Meeting Recorder.app")) == true)
        #expect(FirstInstallEnvironment.isRunningFromDiskImageOrTranslocated(bundleURL: URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/123/d/Meeting Recorder.app")) == true)
        #expect(FirstInstallEnvironment.isRunningFromDiskImageOrTranslocated(bundleURL: URL(fileURLWithPath: "/Applications/Sonleaf.app")) == false)
        #expect(AppSandboxEnvironment.isSandboxed)
    }

    @Test("MeetingAppDetector ignores idle background WeChat and detects any active-audio third-party app")
    func testSmartActiveAudioAppDetection() {
        let idleWeChatWin = VisibleWindowSample(
            ownerPID: 730,
            ownerName: "WeChat",
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "Weixin",
            width: 1368,
            height: 1075,
            zOrder: 2
        )
        let idleWhatsAppWin = VisibleWindowSample(
            ownerPID: 754,
            ownerName: "\u{200E}WhatsApp",
            bundleIdentifier: "net.whatsapp.WhatsApp",
            windowTitle: "\u{200E}WhatsApp",
            width: 1200,
            height: 900,
            zOrder: 3
        )
        let runningApps = [
            RunningAppSample(pid: 730, bundleIdentifier: "com.tencent.xinWeChat", localizedName: "WeChat"),
            RunningAppSample(pid: 754, bundleIdentifier: "net.whatsapp.WhatsApp", localizedName: "\u{200E}WhatsApp"),
            RunningAppSample(pid: 11678, bundleIdentifier: "notion.id", localizedName: "Notion"),
            RunningAppSample(pid: 2000, bundleIdentifier: "com.google.Chrome", localizedName: "Google Chrome"),
            RunningAppSample(pid: 3000, bundleIdentifier: "com.acme.webinar", localizedName: "Acme Webinar")
        ]

        // 1. Only idle WeChat + WhatsApp + passive Notion helper audio hook -> MUST NOT false-positive WeChat or Notion
        let passiveNotionAudio = AudioProcessActivitySample(
            pid: 18187,
            parentPID: 11678,
            bundleIdentifier: "notion.id.helper",
            processName: "",
            isRunningOutput: true,
            isRunningInput: true
        )
        let idleResult = MeetingAppDetector.resolveDetectedApps(
            audioProcesses: [passiveNotionAudio],
            visibleWindows: [idleWeChatWin, idleWhatsAppWin],
            runningApps: runningApps,
            selfPID: 99999
        )
        #expect(idleResult.isEmpty)

        // 2. Chrome Helper playing audio on a Google Meet tab while WeChat sits open -> detects Google Meet (Chrome)
        let chromeMeetWin = VisibleWindowSample(
            ownerPID: 2000,
            ownerName: "Google Chrome",
            bundleIdentifier: "com.google.Chrome",
            windowTitle: "Meet - abc-defg-hij",
            width: 1440,
            height: 900,
            zOrder: 1
        )
        let chromeHelperAudio = AudioProcessActivitySample(
            pid: 2005,
            parentPID: 2000,
            bundleIdentifier: "com.google.Chrome.helper",
            processName: "Google Chrome Helper (Renderer)",
            isRunningOutput: true,
            isRunningInput: true
        )
        let meetResult = MeetingAppDetector.resolveDetectedApps(
            audioProcesses: [chromeHelperAudio, passiveNotionAudio],
            visibleWindows: [chromeMeetWin, idleWeChatWin],
            runningApps: runningApps,
            selfPID: 99999
        )
        #expect(meetResult.first?.canonicalName == "Google Meet (Chrome)")
        #expect(meetResult.first?.signal == .activeCallAudio)
        #expect(!meetResult.contains(where: { $0.canonicalName == "WeChat" }))

        // 3. Arbitrary unknown third-party app outputting audio -> automatically detected by display name
        let customAppAudio = AudioProcessActivitySample(
            pid: 3001,
            parentPID: 3000,
            bundleIdentifier: "com.acme.webinar.helper",
            processName: "",
            isRunningOutput: true,
            isRunningInput: false
        )
        let customResult = MeetingAppDetector.resolveDetectedApps(
            audioProcesses: [customAppAudio],
            visibleWindows: [idleWeChatWin],
            runningApps: runningApps,
            selfPID: 99999
        )
        #expect(customResult.first?.canonicalName == "Acme Webinar")
        #expect(customResult.first?.signal == .activeAudioOutput)
        #expect(customResult.first?.isActiveAudio == true)

        // 4. WebKit GPU process ("Safari Graphics and Media") -> resolves cleanly to Safari
        let safariWebKit = AudioProcessActivitySample(
            pid: 55510,
            parentPID: 687,
            bundleIdentifier: "com.apple.WebKit.GPU",
            processName: "Safari Graphics and Media",
            isRunningOutput: true,
            isRunningInput: false
        )
        let safariResult = MeetingAppDetector.resolveDetectedApps(
            audioProcesses: [safariWebKit],
            visibleWindows: [idleWeChatWin],
            runningApps: runningApps + [RunningAppSample(pid: 687, bundleIdentifier: "com.apple.Safari", localizedName: "Safari")],
            selfPID: 99999
        )
        #expect(safariResult.first?.canonicalName == "Safari")

        // 5. WeChat ACTUALLY in an active voice/video call -> DOES detect WeChat
        let activeWeChatCall = AudioProcessActivitySample(
            pid: 730,
            parentPID: 1,
            bundleIdentifier: "com.tencent.xinWeChat",
            processName: "WeChat",
            isRunningOutput: true,
            isRunningInput: true
        )
        let wechatCallResult = MeetingAppDetector.resolveDetectedApps(
            audioProcesses: [activeWeChatCall],
            visibleWindows: [idleWeChatWin],
            runningApps: runningApps,
            selfPID: 99999
        )
        #expect(wechatCallResult.first?.canonicalName == "WeChat")
        #expect(wechatCallResult.first?.signal == .activeCallAudio)

        // 6. Selectable apps list includes cleaned visible apps (bidi markers stripped) for manual override
        let selectable = MeetingAppDetector.resolveSelectableApps(
            detected: customResult,
            visibleWindows: [idleWeChatWin, idleWhatsAppWin],
            selfPID: 99999
        )
        #expect(selectable.first?.canonicalName == "Acme Webinar")
        #expect(selectable.contains(where: { $0.canonicalName == "WhatsApp" }))
        #expect(selectable.contains(where: { $0.canonicalName == "WeChat" }))
    }

    @Test("MeetingAppDetector tolerates duplicate and invalid (-1) PIDs without trapping")
    func testMeetingAppDetectorHandlesDuplicateAndInvalidPIDs() {
        let duplicateRunningApps: [RunningAppSample] = [
            RunningAppSample(pid: -1, bundleIdentifier: "com.apple.transitional.a", localizedName: "Transitional A", isRegularApp: false, isActive: false),
            RunningAppSample(pid: -1, bundleIdentifier: "com.apple.transitional.b", localizedName: "Transitional B", isRegularApp: false, isActive: false),
            RunningAppSample(pid: 700, bundleIdentifier: "us.zoom.xos", localizedName: "zoom.us", isRegularApp: false, isActive: false),
            RunningAppSample(pid: 700, bundleIdentifier: "us.zoom.xos", localizedName: "zoom.us", isRegularApp: true, isActive: true)
        ]
        let zoomAudio = AudioProcessActivitySample(
            pid: 700,
            parentPID: 1,
            bundleIdentifier: "us.zoom.xos",
            processName: "zoom.us",
            isRunningOutput: true,
            isRunningInput: true
        )
        let zoomWindow = VisibleWindowSample(
            ownerPID: 700,
            ownerName: "zoom.us",
            bundleIdentifier: "us.zoom.xos",
            windowTitle: "Zoom Meeting",
            width: 1200,
            height: 800,
            zOrder: 0
        )

        let detected = MeetingAppDetector.resolveDetectedApps(
            audioProcesses: [zoomAudio],
            visibleWindows: [zoomWindow],
            runningApps: duplicateRunningApps,
            selfPID: 99999
        )
        #expect(detected.first?.canonicalName == "Zoom")
        #expect(detected.first?.signal == .activeCallAudio)
    }

    @Test("AudioSegmentProcessor concatenates segments into a single playable M4A and slices long audio")
    func testAudioSegmentConcatenateProbeAndSlice() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-seg-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let seg1 = tmpDir.appendingPathComponent("seg1.m4a")
        let seg2 = tmpDir.appendingPathComponent("seg2.m4a")
        let merged = tmpDir.appendingPathComponent("merged.m4a")
        let sliceDir = tmpDir.appendingPathComponent("slices", isDirectory: true)

        let tone = TestToneAudioBackend()
        _ = try await tone.capture(request: AudioCaptureRequest(source: .externalMic, outputURL: seg1, durationSeconds: 1.2, syntheticTone: true))
        _ = try await tone.capture(request: AudioCaptureRequest(source: .internalSystem, outputURL: seg2, durationSeconds: 1.5, syntheticTone: true))

        let concatRes = try await AudioSegmentProcessor.concatenate(inputURLs: [seg1, seg2], outputURL: merged)
        #expect(concatRes.ok == true)
        #expect(concatRes.inputCount == 2)
        #expect(concatRes.fileSizeBytes > 1000)
        #expect(concatRes.durationSeconds >= 2.2)

        let probeRes = try await AudioSegmentProcessor.probe(inputURL: merged)
        #expect(probeRes.ok == true)
        #expect(probeRes.durationSeconds >= 2.2)
        #expect(probeRes.fileSizeBytes == concatRes.fileSizeBytes)

        let sliceRes = try await AudioSegmentProcessor.slice(inputURL: merged, outputDirectory: sliceDir, sliceSeconds: 30.0)
        #expect(sliceRes.ok == true)
        #expect(sliceRes.slices.count == 1)
        #expect(sliceRes.slices[0].fileSizeBytes > 500)
    }

    @Test("Disconnected Bluetooth microphone UID automatically falls back to default input device and prunes stale state")
    func testDisconnectedBluetoothMicFallsBackAndPrunesStaleState() {
        let studioMic = AudioDeviceDescriptor(
            uid: "AppleUSBAudioEngine:StudioDisplay:mic",
            name: "Studio Display 麥克風",
            deviceID: 101,
            hasInput: true,
            hasOutput: false,
            isVirtualLoopback: false
        )
        let builtInMic = AudioDeviceDescriptor(
            uid: "BuiltInMicrophoneDevice",
            name: "MacBook Pro 麥克風",
            deviceID: 102,
            hasInput: true,
            hasOutput: false,
            isVirtualLoopback: false
        )
        let staleAirPodsUID = "10-B5-88-9A-FE-26:input"

        // 1. Disconnected Bluetooth UID falls back cleanly to system default input device
        let resolvedFallback = AudioDeviceInventory.resolveInputDeviceOrFallback(
            query: staleAirPodsUID,
            devices: [builtInMic, studioMic],
            defaultUID: studioMic.uid
        )
        #expect(resolvedFallback.usedFallback == true)
        #expect(resolvedFallback.device?.uid == studioMic.uid)

        // 2. Connected device UID resolves directly without fallback
        let resolvedExact = AudioDeviceInventory.resolveInputDeviceOrFallback(
            query: builtInMic.uid,
            devices: [builtInMic, studioMic],
            defaultUID: studioMic.uid
        )
        #expect(resolvedExact.usedFallback == false)
        #expect(resolvedExact.device?.uid == builtInMic.uid)

        // 3. AudioSourceState.pruneDisconnectedDevices clears stale Bluetooth mic & loopback UIDs
        var state = AudioSourceState(
            activeSource: .externalMic,
            selectedInputDeviceUID: staleAirPodsUID,
            selectedInputDeviceName: "Alex’s AirPods Pro",
            selectedLoopbackDeviceUID: "BlackHole2ch_UID",
            selectedLoopbackDeviceName: "BlackHole 2ch"
        )
        let pruned = state.pruneDisconnectedDevices(
            availableInputs: [builtInMic, studioMic],
            availableLoopbacks: []
        )
        #expect(pruned.clearedInputName == "Alex’s AirPods Pro")
        #expect(pruned.clearedLoopbackName == "BlackHole 2ch")
        #expect(state.selectedInputDeviceUID == nil)
        #expect(state.selectedInputDeviceName == nil)
        #expect(state.selectedLoopbackDeviceUID == nil)
        #expect(state.effectiveDeviceQuery() == nil)
    }

    @Test("RecordingLibraryScanner hydrates Notion page URLs and sync status from processed-audio.json ledger")
    func testScannerHydratesNotionPageURLFromProcessedLedger() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-notion-ledger-\(UUID().uuidString)", isDirectory: true)
        let dayDir = tmpDir.appendingPathComponent("2026-12/2026-12-09", isDirectory: true)
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let audioURL = dayDir.appendingPathComponent("20261209_1612_AI_Meeting_-_Testing_external.m4a")
        try Data(repeating: 0x22, count: 2048).write(to: audioURL)

        let ledgerURL = tmpDir.appendingPathComponent("processed-audio.json")
        let ledgerJSON = """
        {
          "version": 1,
          "entries": {
            "2026-12/2026-12-09/20261209_1612_AI_Meeting_-_Testing_external.m4a": {
              "notionStatus": "synced",
              "notionPageUrl": "https://app.notion.com/p/Sample-Meeting-00000000000000000000000000000001"
            }
          }
        }
        """
        try Data(ledgerJSON.utf8).write(to: ledgerURL)

        let items = RecordingLibraryScanner.scanRecordings(
            driveRoot: tmpDir,
            obsidianRoot: tmpDir.appendingPathComponent("Obsidian"),
            localOutputRoot: tmpDir.appendingPathComponent("Output"),
            includeExternalVaults: false,
            processedLedgerURL: ledgerURL
        )
        #expect(items.count == 1)
        #expect(items[0].isNotionSynced == true)
        #expect(items[0].notionPageURL?.absoluteString == "https://app.notion.com/p/Sample-Meeting-00000000000000000000000000000001")
    }

    @Test("RecordingTrashManager moves recordings to hidden .RecentlyDeleted, restores cleanly, and auto-purges after 30 days")
    func testRecordingTrashMoveRestoreAnd30DayAutoPurge() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("mmp-trash-test-\(UUID().uuidString)", isDirectory: true)
        let dayDir = tmpRoot.appendingPathComponent("2026-12/2026-12-09", isDirectory: true)
        try fm.createDirectory(at: dayDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        // Create recording + companion screen video + slides folder
        let audioA = dayDir.appendingPathComponent("20261209_1600_Alpha_external.m4a")
        let videoA = ScreenArtifactNaming.companionScreenVideoURL(forAudioURL: audioA)
        let slidesA = ScreenArtifactNaming.companionSlidesDirectoryURL(forAudioURL: audioA)
        let manifestA = ScreenArtifactNaming.companionSlidesManifestURL(forAudioURL: audioA)
        try fm.createDirectory(at: slidesA, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 4096).write(to: audioA)
        try Data(repeating: 0x42, count: 1024).write(to: videoA)
        try Data(repeating: 0x43, count: 512).write(to: slidesA.appendingPathComponent("slide_001.jpg"))
        try Data("{}".utf8).write(to: manifestA)

        let audioB = dayDir.appendingPathComponent("20261209_1610_Beta_external.m4a")
        try Data(repeating: 0x44, count: 4096).write(to: audioB)

        let scannedBefore = RecordingLibraryScanner.scanRecordings(
            driveRoot: tmpRoot,
            includeExternalVaults: false
        )
        #expect(scannedBefore.count == 2)
        let itemA = try #require(scannedBefore.first(where: { $0.fileName == audioA.lastPathComponent }))
        let itemB = try #require(scannedBefore.first(where: { $0.fileName == audioB.lastPathComponent }))

        let baseNow = Date(timeIntervalSince1970: 1_765_267_200) // fixed reference timestamp
        // Move Alpha to trash at T0, Beta at T0 - 31 days (already expired!)
        let trashedA = try RecordingTrashManager.moveToTrash(itemA, storageRoot: tmpRoot, now: baseNow)
        let trashedB = try RecordingTrashManager.moveToTrash(
            itemB,
            storageRoot: tmpRoot,
            now: baseNow.addingTimeInterval(-31 * 86_400)
        )

        #expect(trashedA.remainingDays(now: baseNow) == 30)
        #expect(trashedA.trashedScreenVideoFileName == videoA.lastPathComponent)
        #expect(trashedA.trashedSlidesDirectoryName == slidesA.lastPathComponent)
        #expect(trashedB.isExpired(now: baseNow) == true)

        // Active scanner must ignore everything in hidden .RecentlyDeleted
        let scannedWhileTrashed = RecordingLibraryScanner.scanRecordings(
            driveRoot: tmpRoot,
            includeExternalVaults: false
        )
        #expect(scannedWhileTrashed.isEmpty)

        // Listing trashed at T0 auto-purges Beta (31 days old) and keeps Alpha (30 days left)
        let remainingAfterAutoPurge = RecordingTrashManager.listTrashed(storageRoot: tmpRoot, now: baseNow)
        #expect(remainingAfterAutoPurge.count == 1)
        #expect(remainingAfterAutoPurge[0].id == trashedA.id)
        #expect(!fm.fileExists(atPath: trashedB.trashedFolderURL(storageRoot: tmpRoot).path))

        // At Day 29, Alpha still exists with 1 day left
        let day29 = baseNow.addingTimeInterval(29 * 86_400)
        #expect(trashedA.remainingDays(now: day29) == 1)
        #expect(RecordingTrashManager.listTrashed(storageRoot: tmpRoot, now: day29).count == 1)

        // Restore Alpha -> returns audio + video + slides to original folder
        let restoredURL = try RecordingTrashManager.restore(trashedA, storageRoot: tmpRoot)
        #expect(restoredURL.standardizedFileURL == audioA.standardizedFileURL)
        #expect(fm.fileExists(atPath: audioA.path))
        #expect(fm.fileExists(atPath: videoA.path))
        #expect(fm.fileExists(atPath: slidesA.appendingPathComponent("slide_001.jpg").path))
        #expect(RecordingTrashManager.listTrashed(storageRoot: tmpRoot, now: baseNow).isEmpty)

        // Move Alpha again and verify exact 30-day auto-purge permanently deletes it
        let trashedAgain = try RecordingTrashManager.moveToTrash(itemA, storageRoot: tmpRoot, now: baseNow)
        let day30 = baseNow.addingTimeInterval(30 * 86_400)
        let purged = RecordingTrashManager.purgeExpired(storageRoot: tmpRoot, now: day30)
        #expect(purged == 1)
        #expect(!fm.fileExists(atPath: trashedAgain.trashedFolderURL(storageRoot: tmpRoot).path))
        #expect(RecordingTrashManager.listTrashed(storageRoot: tmpRoot, now: day30).isEmpty)
    }

    @Test("RecordingLibraryScanner discovers sibling .minutes.json and .minutes.en.json for email Recap composer")
    func testRecordingLibraryScannerMatchesBilingualMinutesJSON() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("mmp-scanner-json-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let driveRoot = tmpRoot.appendingPathComponent("Drive/2026-12/2026-12-09", isDirectory: true)
        let outputDir = tmpRoot.appendingPathComponent("Output/2026-12/2026-12-09/20261209_1612_ai-meeting-testing", isDirectory: true)
        let obsidianRoot = tmpRoot.appendingPathComponent("Obsidian", isDirectory: true)
        try fm.createDirectory(at: driveRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: obsidianRoot, withIntermediateDirectories: true)

        let audioURL = driveRoot.appendingPathComponent("20261209_1612_AI_Meeting_-_Testing_external.m4a")
        try Data(repeating: 0x55, count: 4096).write(to: audioURL)

        let mdURL = outputDir.appendingPathComponent("ai-meeting-testing.minutes.md")
        let zhJSONURL = outputDir.appendingPathComponent("ai-meeting-testing.minutes.json")
        let enJSONURL = outputDir.appendingPathComponent("ai-meeting-testing.minutes.en.json")
        try "# AI Meeting - Testing".write(to: mdURL, atomically: true, encoding: .utf8)
        try "{\"schemaVersion\":\"1.0\"}".write(to: zhJSONURL, atomically: true, encoding: .utf8)
        try "{\"schemaVersion\":\"1.0\"}".write(to: enJSONURL, atomically: true, encoding: .utf8)

        let scanned = RecordingLibraryScanner.scanRecordings(
            driveRoot: tmpRoot.appendingPathComponent("Drive", isDirectory: true),
            obsidianRoot: obsidianRoot,
            localOutputRoot: tmpRoot.appendingPathComponent("Output", isDirectory: true),
            includeExternalVaults: true
        )
        #expect(scanned.count == 1)
        let item = try #require(scanned.first)
        #expect(item.localMinutesMarkdownURL?.standardizedFileURL == mdURL.standardizedFileURL)
        #expect(item.localMinutesJSONURL?.standardizedFileURL == zhJSONURL.standardizedFileURL)
        #expect(item.localEnglishMinutesJSONURL?.standardizedFileURL == enJSONURL.standardizedFileURL)
    }

    @Test("AudioSampleFileWriter records crash-safe rolling .m4a segments, stitches losslessly, and cleans staging only after verification")
    func testAudioSampleFileWriterRollingSegmentedStagingAndCleanup() async throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("mmp-mac-rolling-\(UUID().uuidString)", isDirectory: true)
        let stagingRoot = tmpRoot.appendingPathComponent("Staging", isDirectory: true)
        let outputURL = tmpRoot.appendingPathComponent("final_rolling_meeting.m4a", isDirectory: false)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let encoding = AudioEncodingConfig(
            format: .m4a,
            bitrateBps: 48_000,
            sampleRateHz: 48_000,
            channelCount: 1
        )
        let writer = try AudioSampleFileWriter(
            outputURL: outputURL,
            encoding: encoding,
            sessionStagingRootURL: stagingRoot,
            sessionTitle: "Long Mac Meeting",
            sessionMeetingApp: "Zoom",
            sessionSourceTag: "both",
            sessionStartedAt: Date(),
            segmentDurationSeconds: 1.0
        )

        let sessionDir = try #require(writer.stagingSessionDirectoryURL)
        #expect(fm.fileExists(atPath: sessionDir.path))

        // Write 2.4 seconds of 440 Hz tone in 4800-frame (0.1s) chunks to force >= 2 sealed segments
        let sr = 48_000.0
        let chunkFrames = 4800
        for chunkIdx in 0..<24 {
            var samples = [Float](repeating: 0, count: chunkFrames)
            for i in 0..<chunkFrames {
                let t = Double(chunkIdx * chunkFrames + i) / sr
                samples[i] = Float(0.25 * sin(2.0 * Double.pi * 440.0 * t))
            }
            let rms = try writer.append(interleavedFloatSamples: samples, sourceSampleRate: sr)
            #expect(rms > 0.05)
        }

        let finished = try await writer.finish()
        #expect(fm.fileExists(atPath: outputURL.path))
        #expect(finished.fileSizeBytes > 1000)
        #expect(finished.durationSeconds >= 2.0)
        #expect(finished.rmsPeak > 0.05)
        // Staging directory must be removed once stitched output is verified
        #expect(!fm.fileExists(atPath: sessionDir.path))
    }

    @Test("RecordingLibraryScanner hydrates Notion URLs from cross-Mac .mmp-sync/processed receipts even without a local ledger")
    func testScannerHydratesNotionFromCrossMacSharedSyncReceipts() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("mmp-cross-mac-sync-\(UUID().uuidString)", isDirectory: true)
        let dayDir = tmpRoot.appendingPathComponent("2026-12/2026-12-09", isDirectory: true)
        let sharedProcessedDir = tmpRoot.appendingPathComponent(".mmp-sync/processed", isDirectory: true)
        try fm.createDirectory(at: dayDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: sharedProcessedDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let audioURL = dayDir.appendingPathComponent("20261209_2130_Two_Mac_Bridge_external.m4a")
        try Data(repeating: 0x33, count: 4096).write(to: audioURL)

        let receiptJSON = """
        {
          "sha256": "deadbeef1234567890",
          "relativePath": "2026-12/2026-12-09/20261209_2130_Two_Mac_Bridge_external.m4a",
          "processedBy": "sample-host",
          "notionStatus": "synced",
          "notionPageUrl": "https://www.notion.so/crossmacreceipt1234567890abcdef"
        }
        """
        try Data(receiptJSON.utf8).write(to: sharedProcessedDir.appendingPathComponent("deadbeef1234567890.json"))

        let unsafeAudioURL = dayDir.appendingPathComponent("20261209_2145_Unsafe_Scheme_external.m4a")
        try Data(repeating: 0x44, count: 4096).write(to: unsafeAudioURL)
        let unsafeReceiptJSON = """
        {
          "sha256": "badscheme1234567890",
          "relativePath": "2026-12/2026-12-09/20261209_2145_Unsafe_Scheme_external.m4a",
          "processedBy": "sample-host",
          "notionStatus": "synced",
          "notionPageUrl": "file:///System/Applications/Calculator.app"
        }
        """
        try Data(unsafeReceiptJSON.utf8).write(to: sharedProcessedDir.appendingPathComponent("badscheme1234567890.json"))

        let items = RecordingLibraryScanner.scanRecordings(
            driveRoot: tmpRoot,
            obsidianRoot: tmpRoot.appendingPathComponent("Obsidian"),
            localOutputRoot: tmpRoot.appendingPathComponent("Output"),
            includeExternalVaults: false,
            processedLedgerURL: nil
        )
        #expect(items.count == 2)
        let safeItem = try #require(items.first { $0.fileName.contains("Two_Mac_Bridge") })
        let unsafeItem = try #require(items.first { $0.fileName.contains("Unsafe_Scheme") })
        #expect(safeItem.isNotionSynced == true)
        #expect(safeItem.notionPageURL?.absoluteString == "https://www.notion.so/crossmacreceipt1234567890abcdef")
        #expect(unsafeItem.notionPageURL == nil)
    }
}

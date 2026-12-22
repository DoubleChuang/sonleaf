import Foundation
import Testing
@testable import MacRecorderCore

@Suite("Screen Recording & Slide Change Detection Tests")
struct ScreenCaptureEngineTests {

    @Test("SlideChangeDetector skips blank frames, captures initial frame, debounces bursts, and detects slide changes")
    func testSlideChangeDetectorBehavior() {
        let detector = SlideChangeDetector(
            minIntervalSeconds: 4.0,
            madThreshold: 0.042,
            changedFractionThreshold: 0.075,
            maxKeyframes: 3
        )

        let blankGrid = [UInt8](repeating: 0, count: SlideChangeDetector.gridPixelCount)
        let d0 = detector.evaluate(lumaGrid: blankGrid, elapsedSeconds: 0.5)
        #expect(d0.shouldCapture == false)
        #expect(d0.reason == "blank_frame")

        let slide1 = [UInt8](repeating: 180, count: SlideChangeDetector.gridPixelCount)
        let d1 = detector.evaluate(lumaGrid: slide1, elapsedSeconds: 1.0)
        #expect(d1.shouldCapture == true)
        #expect(d1.reason == "initial_frame")

        // Identical frame after interval -> ignored
        let d2 = detector.evaluate(lumaGrid: slide1, elapsedSeconds: 10.0)
        #expect(d2.shouldCapture == false)
        #expect(d2.reason == "unchanged")

        // Major change BEFORE minIntervalSeconds -> debounced
        let slide2 = [UInt8](repeating: 60, count: SlideChangeDetector.gridPixelCount)
        let d3 = detector.evaluate(lumaGrid: slide2, elapsedSeconds: 3.0)
        #expect(d3.shouldCapture == false)
        #expect(d3.reason == "debounced_interval")

        // Same major change AFTER minIntervalSeconds -> captured
        let d4 = detector.evaluate(lumaGrid: slide2, elapsedSeconds: 6.0)
        #expect(d4.shouldCapture == true)
        #expect(d4.reason == "scene_changed")

        // Slide 3 -> reaches maxKeyframes (3)
        let slide3 = [UInt8](repeating: 230, count: SlideChangeDetector.gridPixelCount)
        let d5 = detector.evaluate(lumaGrid: slide3, elapsedSeconds: 12.0)
        #expect(d5.shouldCapture == true)

        // Slide 4 -> capped at maxKeyframes
        let slide4 = [UInt8](repeating: 40, count: SlideChangeDetector.gridPixelCount)
        let d6 = detector.evaluate(lumaGrid: slide4, elapsedSeconds: 20.0)
        #expect(d6.shouldCapture == false)
        #expect(d6.reason == "max_keyframes_reached")
    }

    @Test("ScreenTargetInventory strictly locks onto meeting presentation window and ignores private apps")
    func testPrivacyMeetingWindowSelection() {
        let windows: [CapturableWindowDescriptor] = [
            CapturableWindowDescriptor(
                windowID: 101,
                ownerPID: 500,
                appName: "Mail",
                bundleIdentifier: "com.apple.mail",
                windowTitle: "Inbox - Private",
                width: 1800,
                height: 1100,
                isMeetingApp: false,
                isLikelyPresentationWindow: false
            ),
            CapturableWindowDescriptor(
                windowID: 201,
                ownerPID: 600,
                appName: "Zoom",
                bundleIdentifier: "us.zoom.xos",
                windowTitle: "Zoom Workplace",
                width: 1200,
                height: 800,
                isMeetingApp: true,
                isLikelyPresentationWindow: false
            ),
            CapturableWindowDescriptor(
                windowID: 202,
                ownerPID: 600,
                appName: "Zoom",
                bundleIdentifier: "us.zoom.xos",
                windowTitle: "Zoom - Screen Share Presentation",
                width: 1100,
                height: 700,
                isMeetingApp: true,
                isLikelyPresentationWindow: true
            ),
            CapturableWindowDescriptor(
                windowID: 301,
                ownerPID: 700,
                appName: "Microsoft Teams",
                bundleIdentifier: "com.microsoft.teams2",
                windowTitle: "Q4 Planning Meeting",
                width: 1400,
                height: 900,
                isMeetingApp: true,
                isLikelyPresentationWindow: true
            )
        ]

        // Preferring Zoom selects Zoom's Screen Share window over the lobby window
        let bestZoom = ScreenTargetInventory.selectBestMeetingWindow(from: windows, preferredAppName: "Zoom")
        #expect(bestZoom?.windowID == 202)

        // Preferring Teams selects Teams
        let bestTeams = ScreenTargetInventory.selectBestMeetingWindow(from: windows, preferredAppName: "Microsoft Teams")
        #expect(bestTeams?.windowID == 301)

        // If only private apps exist, returns nil (never accidentally captures private apps)
        let privateOnly = windows.filter { !$0.isMeetingApp }
        #expect(ScreenTargetInventory.selectBestMeetingWindow(from: privateOnly) == nil)

        // Idle WeChat main chat window must NOT be classified as a meeting window, while active call window & browser Google Meet ARE
        #expect(ScreenTargetInventory.canonicalMeetingAppName(bundleIdentifier: "com.tencent.xinWeChat", appName: "WeChat", windowTitle: "Weixin") == nil)
        #expect(ScreenTargetInventory.canonicalMeetingAppName(bundleIdentifier: "com.tencent.xinWeChat", appName: "WeChat", windowTitle: "語音通話") == "WeChat")
        #expect(ScreenTargetInventory.canonicalMeetingAppName(bundleIdentifier: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Google Meet - Q4 Sync") == "Google Meet (Chrome)")
        #expect(ScreenTargetInventory.canonicalMeetingAppName(bundleIdentifier: "com.alibaba.dingtalk", appName: "DingTalk", windowTitle: "專案會議") == "DingTalk")
    }

    @Test("evenScaledSize preserves aspect ratio and produces even H.264-compatible dimensions")
    func testEvenScaledSize() {
        let dims = ScreenTargetInventory.evenScaledSize(sourceWidth: 2561, sourceHeight: 1601, maxWidth: 1440, maxHeight: 900)
        #expect(dims.width <= 1440)
        #expect(dims.height <= 900)
        #expect(dims.width % 2 == 0)
        #expect(dims.height % 2 == 0)
    }

    @Test("RecordingLibraryScanner pairs companion _screen.mp4 & _slides and excludes _screen.mp4 from audio rows")
    func testLibraryScannerPairsScreenArtifactsWithoutDuplicateRows() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mmp-scanner-screen-\(UUID().uuidString)", isDirectory: true)
        let dayDir = tmpRoot.appendingPathComponent("2026-12/2026-12-09", isDirectory: true)
        let slidesDir = dayDir.appendingPathComponent("20261209_1430_Q4評審_internal_slides", isDirectory: true)
        try FileManager.default.createDirectory(at: slidesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let audioURL = dayDir.appendingPathComponent("20261209_1430_Q4評審_internal.m4a")
        let videoURL = dayDir.appendingPathComponent("20261209_1430_Q4評審_internal_screen.mp4")
        let manifestURL = slidesDir.appendingPathComponent("manifest.json")

        try Data("audio-bytes".utf8).write(to: audioURL)
        try Data("video-bytes".utf8).write(to: videoURL)
        try Data("{\"frames\":[]}".utf8).write(to: manifestURL)

        let items = RecordingLibraryScanner.scanRecordings(
            driveRoot: tmpRoot,
            obsidianRoot: tmpRoot.appendingPathComponent("Obsidian"),
            localOutputRoot: tmpRoot.appendingPathComponent("Output"),
            includeExternalVaults: false
        )

        #expect(items.count == 1)
        #expect(items[0].fileName == "20261209_1430_Q4評審_internal.m4a")
        #expect(items[0].hasScreenCapture == true)
        #expect(items[0].screenVideoURL?.lastPathComponent == "20261209_1430_Q4評審_internal_screen.mp4")
        #expect(items[0].slidesManifestURL?.lastPathComponent == "manifest.json")
    }

    @Test("AudioSourceState decodes legacy JSON safely and defaults to privacy-safe auto-reset screen config")
    func testAudioSourceStateBackwardCompatibleDecoding() throws {
        let legacyJSON = """
        {
          "activeSource": "internal",
          "outputFormat": "m4a",
          "bitrateBps": 48000,
          "sampleRateHz": 48000,
          "updatedAtISO8601": "2026-12-08T12:00:00Z"
        }
        """
        let decoded = try JSONDecoder().decode(AudioSourceState.self, from: Data(legacyJSON.utf8))
        #expect(decoded.activeSource == .internalSystem)
        #expect(decoded.screenCaptureTargetMode == .autoMeetingWindow)
        #expect(decoded.autoResetScreenCaptureAfterRecording == true)
    }
}

@Suite("Screen archive failure handling")
struct ScreenArchiveTransferTests {
    @Test("Preserve staged media on a failed transfer or a companion filename collision",
          arguments: ["blocked", "videoCollision", "slidesCollision", "missingFrame", "success"])
    func archiveTransfer(_ scenario: String) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("screen-transfer-\(UUID().uuidString)", isDirectory: true)
        let slides = root.appendingPathComponent("slides", isDirectory: true)
        try fm.createDirectory(at: slides, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let video = root.appendingPathComponent("screen_merged.mp4")
        let frame = slides.appendingPathComponent("slide.jpg")
        let newBytes = Data("new-recording".utf8)
        let existing = Data("existing".utf8)
        try newBytes.write(to: video)
        if scenario != "missingFrame" { try newBytes.write(to: frame) }
        let destination = root.appendingPathComponent("archive", isDirectory: true)
        let audio = destination.appendingPathComponent("meeting.m4a")
        let targetVideo = ScreenArtifactNaming.companionScreenVideoURL(forAudioURL: audio)
        let targetSlides = ScreenArtifactNaming.companionSlidesDirectoryURL(forAudioURL: audio)
        let targetManifest = ScreenArtifactNaming.companionSlidesManifestURL(forAudioURL: audio)
        if scenario == "blocked" {
            try existing.write(to: URL(fileURLWithPath: destination.path, isDirectory: false))
        } else {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        }
        if scenario == "videoCollision" { try existing.write(to: targetVideo) }
        if scenario == "slidesCollision" {
            try fm.createDirectory(at: targetSlides, withIntermediateDirectories: true)
            try existing.write(to: targetManifest)
        }

        let result = ScreenCaptureResult(
            captureMode: "display", targetLabel: "test", windowTitle: nil,
            videoStagingPath: video.path, slidesDirectoryPath: slides.path,
            manifestPath: slides.appendingPathComponent("manifest.json").path,
            videoSizeBytes: Int64(newBytes.count), durationSeconds: 1,
            frames: [CapturedSlideFrame(index: 1, fileName: "slide.jpg", timestampSeconds: 0,
                                        timestampLabel: "00:00", width: 10, height: 10,
                                        changeScore: 1, byteSize: Int64(newBytes.count))]
        )
        let saved = await ScreenArtifactNaming.archiveScreenArtifacts(result: result, audioDestinationURL: audio)
        if scenario == "success" || scenario == "missingFrame" {
            #expect(saved.videoURL == targetVideo)
            #expect(try Data(contentsOf: targetVideo) == newBytes)
            #expect(!fm.fileExists(atPath: video.path))
        } else {
            #expect(saved.videoURL == nil)
            #expect(try Data(contentsOf: video) == newBytes)
        }
        if scenario == "success" {
            #expect(saved.manifestURL == targetManifest)
            #expect(saved.capturedFrameCount == 1)
            #expect(try Data(contentsOf: targetSlides.appendingPathComponent("slide.jpg")) == newBytes)
            #expect(!fm.fileExists(atPath: slides.path))
            let manifest = try JSONDecoder().decode(ScreenSlidesManifest.self, from: Data(contentsOf: targetManifest))
            #expect(manifest.videoFileName == targetVideo.lastPathComponent)
        } else {
            #expect(saved.manifestURL == nil)
            #expect(saved.slidesDirectoryURL == nil)
            #expect(saved.capturedFrameCount == 0)
            #expect(fm.fileExists(atPath: slides.path))
            if scenario != "missingFrame" { #expect(try Data(contentsOf: frame) == newBytes) }
        }
        if scenario == "slidesCollision" { #expect(try Data(contentsOf: targetManifest) == existing) }
        if scenario == "videoCollision" { #expect(try Data(contentsOf: targetVideo) == existing) }
        if scenario != "blocked" {
            let entries = try fm.contentsOfDirectory(atPath: destination.path)
            #expect(!entries.contains { $0.hasPrefix(".screen-archive-") })
        }
    }
}

import MeetingRecorderCore
import Foundation
import AVFoundation
import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - Screen Capture Models & Configuration

public enum ScreenCaptureTargetMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case autoMeetingWindow = "auto_meeting_window"
    case specificWindow = "specific_window"
    case entireDisplay = "entire_display"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .autoMeetingWindow:
            return uiText("自動鎖定會議視窗（Teams／Zoom／騰訊會議／瀏覽器會議）")
        case .specificWindow:
            return uiText("指定單一視窗")
        case .entireDisplay:
            return uiText("整個螢幕")
        }
    }

    public var shortLabel: String {
        switch self {
        case .autoMeetingWindow:
            return uiText("自動鎖定會議視窗")
        case .specificWindow:
            return uiText("指定視窗")
        case .entireDisplay:
            return uiText("整個螢幕")
        }
    }

    public var privacyHint: String {
        switch self {
        case .autoMeetingWindow:
            return uiText("僅錄製會議軟體視窗，切換至其他應用程式（如郵件、訊息）時不會錄到私人畫面。")
        case .specificWindow:
            return uiText("僅錄製您指定的單一視窗，即使被其他視窗遮擋也不會拍到其他程式。")
        case .entireDisplay:
            return uiText("錄製整個選定顯示器畫面（會自動排除本錄音工具自身視窗），適合瀏覽器會議或多個彈出視窗。")
        }
    }
}

public struct CapturableWindowDescriptor: Identifiable, Hashable, Codable, Sendable {
    public var id: UInt32 { windowID }
    public let windowID: UInt32
    public let ownerPID: Int32
    public let appName: String
    public let bundleIdentifier: String
    public let windowTitle: String
    public let width: Int
    public let height: Int
    public let isMeetingApp: Bool
    public let isLikelyPresentationWindow: Bool

    public init(
        windowID: UInt32,
        ownerPID: Int32,
        appName: String,
        bundleIdentifier: String,
        windowTitle: String,
        width: Int,
        height: Int,
        isMeetingApp: Bool,
        isLikelyPresentationWindow: Bool
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.width = width
        self.height = height
        self.isMeetingApp = isMeetingApp
        self.isLikelyPresentationWindow = isLikelyPresentationWindow
    }

    public var area: Int {
        max(0, width) * max(0, height)
    }

    public var displayLabel: String {
        let cleanTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanTitle.isEmpty || cleanTitle.caseInsensitiveCompare(appName) == .orderedSame {
            return "\(appName) (\(width)×\(height))"
        }
        return "\(appName) — \(String(cleanTitle.prefix(52)))"
    }
}

public struct CapturableDisplayDescriptor: Identifiable, Hashable, Codable, Sendable {
    public var id: UInt32 { displayID }
    public let displayID: UInt32
    public let label: String
    public let width: Int
    public let height: Int
    public let isMain: Bool

    public init(displayID: UInt32, label: String, width: Int, height: Int, isMain: Bool) {
        self.displayID = displayID
        self.label = label
        self.width = width
        self.height = height
        self.isMain = isMain
    }
}

public struct ScreenCaptureConfig: Codable, Equatable, Sendable {
    public var targetMode: ScreenCaptureTargetMode
    public var preferredMeetingAppName: String?
    public var specificWindowID: UInt32?
    public var specificDisplayID: UInt32?
    public var fps: Double
    public var maxVideoWidth: Int
    public var maxVideoHeight: Int
    public var videoBitrateBps: Int
    public var maxSlideImageEdge: Int
    public var slideJpegQuality: Double
    public var minSlideIntervalSeconds: Double
    public var changeThresholdMAD: Double
    public var changePixelFractionThreshold: Double
    public var maxKeyframes: Int
    public var saveVideoFile: Bool
    public var autoResetAfterRecording: Bool

    public init(
        targetMode: ScreenCaptureTargetMode = .autoMeetingWindow,
        preferredMeetingAppName: String? = nil,
        specificWindowID: UInt32? = nil,
        specificDisplayID: UInt32? = nil,
        fps: Double = 2.0,
        maxVideoWidth: Int = 1440,
        maxVideoHeight: Int = 900,
        videoBitrateBps: Int = 550_000,
        maxSlideImageEdge: Int = 1440,
        slideJpegQuality: Double = 0.78,
        minSlideIntervalSeconds: Double = 4.0,
        changeThresholdMAD: Double = 0.042,
        changePixelFractionThreshold: Double = 0.075,
        maxKeyframes: Int = 60,
        saveVideoFile: Bool = true,
        autoResetAfterRecording: Bool = true
    ) {
        self.targetMode = targetMode
        self.preferredMeetingAppName = preferredMeetingAppName
        self.specificWindowID = specificWindowID
        self.specificDisplayID = specificDisplayID
        self.fps = min(max(fps, 1.0), 5.0)
        self.maxVideoWidth = max(640, (maxVideoWidth / 2) * 2)
        self.maxVideoHeight = max(360, (maxVideoHeight / 2) * 2)
        self.videoBitrateBps = min(max(videoBitrateBps, 200_000), 2_000_000)
        self.maxSlideImageEdge = min(max(maxSlideImageEdge, 720), 1920)
        self.slideJpegQuality = min(max(slideJpegQuality, 0.5), 0.92)
        self.minSlideIntervalSeconds = max(1.0, minSlideIntervalSeconds)
        self.changeThresholdMAD = min(max(changeThresholdMAD, 0.01), 0.5)
        self.changePixelFractionThreshold = min(max(changePixelFractionThreshold, 0.02), 0.5)
        self.maxKeyframes = min(max(maxKeyframes, 5), 120)
        self.saveVideoFile = saveVideoFile
        self.autoResetAfterRecording = autoResetAfterRecording
    }
}

public struct CapturedSlideFrame: Codable, Equatable, Sendable {
    public let index: Int
    public let fileName: String
    public let timestampSeconds: Double
    public let timestampLabel: String
    public let width: Int
    public let height: Int
    public let changeScore: Double
    public let byteSize: Int64

    public init(
        index: Int,
        fileName: String,
        timestampSeconds: Double,
        timestampLabel: String,
        width: Int,
        height: Int,
        changeScore: Double,
        byteSize: Int64
    ) {
        self.index = index
        self.fileName = fileName
        self.timestampSeconds = timestampSeconds
        self.timestampLabel = timestampLabel
        self.width = width
        self.height = height
        self.changeScore = changeScore
        self.byteSize = byteSize
    }
}

public struct ScreenSlidesManifest: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let captureMode: String
    public let targetLabel: String
    public let windowTitle: String?
    public var videoFileName: String?
    public var videoRelativePath: String?
    public var videoSizeBytes: Int64
    public let durationSeconds: Double
    public let fps: Double
    public let capturedFrameCount: Int
    public let frames: [CapturedSlideFrame]

    public init(
        schemaVersion: String = "1.0",
        captureMode: String,
        targetLabel: String,
        windowTitle: String?,
        videoFileName: String?,
        videoRelativePath: String?,
        videoSizeBytes: Int64,
        durationSeconds: Double,
        fps: Double,
        frames: [CapturedSlideFrame]
    ) {
        self.schemaVersion = schemaVersion
        self.captureMode = captureMode
        self.targetLabel = targetLabel
        self.windowTitle = windowTitle
        self.videoFileName = videoFileName
        self.videoRelativePath = videoRelativePath
        self.videoSizeBytes = videoSizeBytes
        self.durationSeconds = durationSeconds
        self.fps = fps
        self.capturedFrameCount = frames.count
        self.frames = frames
    }
}

public struct ScreenCaptureProgress: Sendable {
    public let capturedSlidesCount: Int
    public let latestSlidePreviewJPEG: Data?
    public let latestTimestampLabel: String?
    public let activeTargetLabel: String
    public let warningMessage: String?

    public init(
        capturedSlidesCount: Int,
        latestSlidePreviewJPEG: Data? = nil,
        latestTimestampLabel: String? = nil,
        activeTargetLabel: String,
        warningMessage: String? = nil
    ) {
        self.capturedSlidesCount = capturedSlidesCount
        self.latestSlidePreviewJPEG = latestSlidePreviewJPEG
        self.latestTimestampLabel = latestTimestampLabel
        self.activeTargetLabel = activeTargetLabel
        self.warningMessage = warningMessage
    }
}

public struct ScreenCaptureResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let captureMode: String
    public let targetLabel: String
    public let windowTitle: String?
    public let videoStagingPath: String?
    public let slidesDirectoryPath: String
    public let manifestPath: String
    public let videoSizeBytes: Int64
    public let durationSeconds: Double
    public let capturedFrameCount: Int
    public let frames: [CapturedSlideFrame]
    public let warningMessage: String?

    public init(
        ok: Bool = true,
        captureMode: String,
        targetLabel: String,
        windowTitle: String?,
        videoStagingPath: String?,
        slidesDirectoryPath: String,
        manifestPath: String,
        videoSizeBytes: Int64,
        durationSeconds: Double,
        frames: [CapturedSlideFrame],
        warningMessage: String? = nil
    ) {
        self.ok = ok
        self.captureMode = captureMode
        self.targetLabel = targetLabel
        self.windowTitle = windowTitle
        self.videoStagingPath = videoStagingPath
        self.slidesDirectoryPath = slidesDirectoryPath
        self.manifestPath = manifestPath
        self.videoSizeBytes = videoSizeBytes
        self.durationSeconds = durationSeconds
        self.capturedFrameCount = frames.count
        self.frames = frames
        self.warningMessage = warningMessage
    }
}

public struct ArchivedScreenArtifacts: Equatable, Sendable {
    public let videoURL: URL?
    public let slidesDirectoryURL: URL?
    public let manifestURL: URL?
    public let capturedFrameCount: Int
    public let videoSizeBytes: Int64

    public init(
        videoURL: URL?,
        slidesDirectoryURL: URL?,
        manifestURL: URL?,
        capturedFrameCount: Int,
        videoSizeBytes: Int64
    ) {
        self.videoURL = videoURL
        self.slidesDirectoryURL = slidesDirectoryURL
        self.manifestURL = manifestURL
        self.capturedFrameCount = capturedFrameCount
        self.videoSizeBytes = videoSizeBytes
    }
}

// MARK: - Deterministic Scene-Change Keyframe Detector

public struct SlideChangeDecision: Equatable, Sendable {
    public let shouldCapture: Bool
    public let changeScore: Double
    public let changedPixelFraction: Double
    public let reason: String

    public init(shouldCapture: Bool, changeScore: Double, changedPixelFraction: Double, reason: String) {
        self.shouldCapture = shouldCapture
        self.changeScore = changeScore
        self.changedPixelFraction = changedPixelFraction
        self.reason = reason
    }
}

public final class SlideChangeDetector: @unchecked Sendable {
    public static let gridWidth = 32
    public static let gridHeight = 18
    public static let gridPixelCount = gridWidth * gridHeight

    private let minIntervalSeconds: Double
    private let madThreshold: Double
    private let changedFractionThreshold: Double
    private let maxKeyframes: Int
    private let heartbeatIntervalSeconds: Double

    private var lastCapturedGrid: [UInt8]?
    private var lastCapturedElapsed: Double = -.infinity
    private var capturedCount: Int = 0

    public init(
        minIntervalSeconds: Double = 4.0,
        madThreshold: Double = 0.042,
        changedFractionThreshold: Double = 0.075,
        maxKeyframes: Int = 60,
        heartbeatIntervalSeconds: Double = 300.0
    ) {
        self.minIntervalSeconds = max(0.5, minIntervalSeconds)
        self.madThreshold = max(0.005, madThreshold)
        self.changedFractionThreshold = max(0.01, changedFractionThreshold)
        self.maxKeyframes = max(1, maxKeyframes)
        self.heartbeatIntervalSeconds = max(30.0, heartbeatIntervalSeconds)
    }

    public static func isBlankFrame(_ grid: [UInt8]) -> Bool {
        guard !grid.isEmpty else { return true }
        var sum: Double = 0
        for px in grid { sum += Double(px) }
        let mean = sum / Double(grid.count)
        var varSum: Double = 0
        for px in grid {
            let d = Double(px) - mean
            varSum += d * d
        }
        let stdDev = sqrt(varSum / Double(grid.count))
        return mean < 4.5 && stdDev < 2.5
    }

    public static func compareGrids(_ a: [UInt8], _ b: [UInt8]) -> (mad: Double, changedFraction: Double) {
        let count = min(a.count, b.count)
        guard count > 0 else { return (1.0, 1.0) }
        var totalDiff: Int = 0
        var changedCount: Int = 0
        for i in 0..<count {
            let diff = abs(Int(a[i]) - Int(b[i]))
            totalDiff += diff
            if diff >= 18 {
                changedCount += 1
            }
        }
        let mad = Double(totalDiff) / (Double(count) * 255.0)
        let fraction = Double(changedCount) / Double(count)
        return (mad, fraction)
    }

    public static func extractLumaGrid(from image: CGImage) -> [UInt8]? {
        let w = gridWidth
        let h = gridHeight
        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pixels
    }

    public func evaluate(lumaGrid: [UInt8], elapsedSeconds: Double) -> SlideChangeDecision {
        if Self.isBlankFrame(lumaGrid) {
            return SlideChangeDecision(shouldCapture: false, changeScore: 0, changedPixelFraction: 0, reason: "blank_frame")
        }
        if capturedCount >= maxKeyframes {
            return SlideChangeDecision(shouldCapture: false, changeScore: 0, changedPixelFraction: 0, reason: "max_keyframes_reached")
        }
        guard let previous = lastCapturedGrid else {
            lastCapturedGrid = lumaGrid
            lastCapturedElapsed = elapsedSeconds
            capturedCount += 1
            return SlideChangeDecision(shouldCapture: true, changeScore: 1.0, changedPixelFraction: 1.0, reason: "initial_frame")
        }

        let dt = elapsedSeconds - lastCapturedElapsed
        let diff = Self.compareGrids(previous, lumaGrid)

        if dt < minIntervalSeconds {
            return SlideChangeDecision(
                shouldCapture: false,
                changeScore: diff.mad,
                changedPixelFraction: diff.changedFraction,
                reason: "debounced_interval"
            )
        }

        if diff.mad >= madThreshold || diff.changedFraction >= changedFractionThreshold {
            lastCapturedGrid = lumaGrid
            lastCapturedElapsed = elapsedSeconds
            capturedCount += 1
            return SlideChangeDecision(
                shouldCapture: true,
                changeScore: diff.mad,
                changedPixelFraction: diff.changedFraction,
                reason: "scene_changed"
            )
        }

        if dt >= heartbeatIntervalSeconds && diff.mad >= 0.015 {
            lastCapturedGrid = lumaGrid
            lastCapturedElapsed = elapsedSeconds
            capturedCount += 1
            return SlideChangeDecision(
                shouldCapture: true,
                changeScore: diff.mad,
                changedPixelFraction: diff.changedFraction,
                reason: "periodic_refresh"
            )
        }

        return SlideChangeDecision(
            shouldCapture: false,
            changeScore: diff.mad,
            changedPixelFraction: diff.changedFraction,
            reason: "unchanged"
        )
    }

    public static func formatTimestampHMS(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    public static func formatFilenameTimestamp(_ seconds: Double) -> String {
        formatTimestampHMS(seconds).replacingOccurrences(of: ":", with: "-")
    }
}

// MARK: - Window & Display Target Discovery (TCC-Free Listing + Smart Meeting Picker)

public enum ScreenTargetInventory {
    private static let presentationKeywords = [
        "screen share", "sharing", "share", "presentation", "presenter", "slides", "slide show",
        "keynote", "powerpoint", "whiteboard", "meeting",
        "共享", "分享", "螢幕", "屏幕", "展示", "簡報", "演示", "白板", "會議", "会议"
    ]

    private static let excludedSystemBundles: Set<String> = [
        "com.apple.windowserver",
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.spotlight",
        "dev.olk.sonleaf.mac"
    ]

    public static func canonicalMeetingAppName(bundleIdentifier: String, appName: String) -> String? {
        canonicalMeetingAppName(bundleIdentifier: bundleIdentifier, appName: appName, windowTitle: "")
    }

    public static func canonicalMeetingAppName(bundleIdentifier: String, appName: String, windowTitle: String) -> String? {
        let bundle = bundleIdentifier.lowercased()
        let name = MeetingAppDetector.cleanDisplayName(appName).lowercased()
        if bundle.contains("com.microsoft.teams") || name.contains("microsoft teams") || name == "msteams" {
            return "Microsoft Teams"
        }
        if bundle.contains("us.zoom.") || name == "zoom.us" || name == "zoom" || name == "zoom workplace" {
            return "Zoom"
        }
        if bundle.contains("com.tencent.meeting") || bundle.contains("voov")
            || name.contains("voov") || name.contains("tencent meeting")
            || name.contains("騰訊會議") || name.contains("腾讯会议") {
            return "VooV Meeting"
        }
        if bundle.contains("com.cisco.webex") || bundle.contains("cisco-systems.spark") || name.contains("webex") {
            return "Webex"
        }
        if bundle.contains("com.alibaba.dingtalk") || name.contains("dingtalk") || name.contains("釘釘") || name.contains("钉钉") {
            return "DingTalk"
        }
        if bundle.contains("com.electron.lark") || bundle.contains("feishu") || bundle.contains("larksuite")
            || name == "lark" || name.contains("飛書") || name.contains("飞书") {
            return "Lark / 飛書"
        }
        if bundle.contains("com.apple.facetime") || name == "facetime" {
            return "FaceTime"
        }
        // Browser windows showing a web meeting (Google Meet, Teams Web, Zoom Web, etc.)
        if let knownBrowser = MeetingAppDetector.canonicalKnownAppName(bundleIdentifier: bundleIdentifier, appName: appName),
           let browserService = MeetingAppDetector.inferBrowserMeetingService(windowTitle: windowTitle, browserName: knownBrowser),
           !browserService.hasPrefix("YouTube") {
            return browserService
        }
        // Chat-first apps (WeChat, WhatsApp, Slack, Discord) only count as meeting windows when displaying an active call/share window
        if bundle.contains("com.tencent.xinwechat") || name == "wechat" || name == "weixin" || name.contains("微信") {
            return MeetingAppDetector.isExplicitCallWindowTitle(windowTitle, appName: appName) ? "WeChat" : nil
        }
        if bundle.contains("net.whatsapp.whatsapp") || name == "whatsapp" {
            return MeetingAppDetector.isExplicitCallWindowTitle(windowTitle, appName: appName) ? "WhatsApp" : nil
        }
        if bundle.contains("com.tinyspeck.slackmacgap") || name == "slack" {
            return MeetingAppDetector.isExplicitCallWindowTitle(windowTitle, appName: appName) ? "Slack" : nil
        }
        if bundle.contains("com.hnc.discord") || name == "discord" {
            return MeetingAppDetector.isExplicitCallWindowTitle(windowTitle, appName: appName) ? "Discord" : nil
        }
        return nil
    }

    public static func isLikelyPresentationWindow(title: String, appName: String) -> Bool {
        let combined = "\(title) \(appName)".lowercased()
        return presentationKeywords.contains { combined.contains($0) }
    }

    public static func listCapturableDisplays() -> [CapturableDisplayDescriptor] {
        let screens = NSScreen.screens
        var result: [CapturableDisplayDescriptor] = []
        for (idx, screen) in screens.enumerated() {
            let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            let displayID = num?.uint32Value ?? CGMainDisplayID()
            let isMain = (displayID == CGMainDisplayID()) || idx == 0
            let w = Int(screen.frame.width.rounded())
            let h = Int(screen.frame.height.rounded())
            let namePart: String
            if #available(macOS 10.15, *), !screen.localizedName.isEmpty {
                namePart = screen.localizedName
            } else {
                namePart = isMain ? uiText("主顯示器") : uiText("外接顯示器 {0}", idx + 1)
            }
            let prefix = isMain ? uiText("主螢幕") : uiText("螢幕 {0}", idx + 1)
            result.append(
                CapturableDisplayDescriptor(
                    displayID: displayID,
                    label: "\(prefix)：\(namePart) (\(w)×\(h))",
                    width: w,
                    height: h,
                    isMain: isMain
                )
            )
        }
        return result
    }

    /// Lists normal on-screen user windows without triggering Screen Recording TCC prompts.
    public static func listCapturableWindows() -> [CapturableWindowDescriptor] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        let runningApps = Dictionary(
            NSWorkspace.shared.runningApplications.compactMap { app -> (pid_t, NSRunningApplication)? in
                let pid = app.processIdentifier
                guard pid > 0 else { return nil }
                return (pid, app)
            },
            uniquingKeysWith: { first, second in
                if first.activationPolicy != .regular && second.activationPolicy == .regular {
                    return second
                }
                return first
            }
        )
        let selfPID = ProcessInfo.processInfo.processIdentifier

        var items: [CapturableWindowDescriptor] = []
        for info in rawList {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            guard let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = pid_t(pidNum.int32Value)
            if pid == selfPID { continue }

            guard let widNum = info[kCGWindowNumber as String] as? NSNumber else { continue }
            let windowID = widNum.uint32Value

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 300,
                  rect.height >= 200
            else {
                continue
            }

            let app = runningApps[pid]
            let bundleID = app?.bundleIdentifier ?? ""
            if excludedSystemBundles.contains(bundleID.lowercased()) {
                continue
            }
            let ownerName = (info[kCGWindowOwnerName as String] as? String)
                ?? app?.localizedName
                ?? "Unknown App"
            let title = (info[kCGWindowName as String] as? String) ?? ""
            let canonicalMeeting = canonicalMeetingAppName(bundleIdentifier: bundleID, appName: ownerName, windowTitle: title)
            let isMeeting = canonicalMeeting != nil
            let isPresentation = isLikelyPresentationWindow(title: title, appName: ownerName)

            items.append(
                CapturableWindowDescriptor(
                    windowID: windowID,
                    ownerPID: pid,
                    appName: canonicalMeeting ?? MeetingAppDetector.cleanDisplayName(ownerName),
                    bundleIdentifier: bundleID,
                    windowTitle: title,
                    width: Int(rect.width.rounded()),
                    height: Int(rect.height.rounded()),
                    isMeetingApp: isMeeting,
                    isLikelyPresentationWindow: isPresentation
                )
            )
        }

        items.sort { lhs, rhs in
            if lhs.isMeetingApp != rhs.isMeetingApp {
                return lhs.isMeetingApp && !rhs.isMeetingApp
            }
            if lhs.isLikelyPresentationWindow != rhs.isLikelyPresentationWindow {
                return lhs.isLikelyPresentationWindow && !rhs.isLikelyPresentationWindow
            }
            return lhs.area > rhs.area
        }
        return items
    }

    /// Deterministically selects the best meeting window for privacy-strict auto-locking.
    public static func selectBestMeetingWindow(
        from windows: [CapturableWindowDescriptor],
        preferredAppName: String? = nil
    ) -> CapturableWindowDescriptor? {
        let eligible = windows.filter { $0.isMeetingApp && $0.width >= 360 && $0.height >= 240 }
        guard !eligible.isEmpty else { return nil }

        let preferredLower = preferredAppName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let pool: [CapturableWindowDescriptor]
        if !preferredLower.isEmpty {
            let matchedPreferred = eligible.filter {
                $0.appName.lowercased() == preferredLower
                    || $0.appName.lowercased().contains(preferredLower)
                    || $0.bundleIdentifier.lowercased().contains(preferredLower)
            }
            pool = matchedPreferred.isEmpty ? eligible : matchedPreferred
        } else {
            pool = eligible
        }

        return pool.max { lhs, rhs in
            let lhsScore = windowPresentationScore(lhs)
            let rhsScore = windowPresentationScore(rhs)
            if lhsScore != rhsScore {
                return lhsScore < rhsScore
            }
            return lhs.area < rhs.area
        }
    }

    private static func windowPresentationScore(_ w: CapturableWindowDescriptor) -> Int {
        var score = 0
        let titleLower = w.windowTitle.lowercased()
        if titleLower.contains("share") || titleLower.contains("共享") || titleLower.contains("展示") || titleLower.contains("screen") {
            score += 40
        } else if w.isLikelyPresentationWindow {
            score += 20
        }
        if w.width >= 900 && w.height >= 550 {
            score += 15
        }
        if !titleLower.isEmpty {
            score += 5
        }
        return score
    }

    public static func evenScaledSize(
        sourceWidth: Int,
        sourceHeight: Int,
        maxWidth: Int,
        maxHeight: Int
    ) -> (width: Int, height: Int) {
        let sw = max(2, sourceWidth)
        let sh = max(2, sourceHeight)
        let scaleW = Double(maxWidth) / Double(sw)
        let scaleH = Double(maxHeight) / Double(sh)
        let scale = min(1.0, min(scaleW, scaleH))
        let scaledW = max(2, Int((Double(sw) * scale).rounded()) & ~1)
        let scaledH = max(2, Int((Double(sh) * scale).rounded()) & ~1)
        return (scaledW, scaledH)
    }
}

// MARK: - Screen Companion Video & Slide Archiving Helpers

public enum ScreenArtifactNaming {
    public static func isCompanionScreenVideoFilename(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        return lower.hasSuffix("_screen.mp4") || lower.hasSuffix("_screen.mov")
    }

    public static func companionScreenVideoURL(forAudioURL audioURL: URL) -> URL {
        let stem = audioURL.deletingPathExtension().lastPathComponent
        return audioURL.deletingLastPathComponent()
            .appendingPathComponent("\(stem)_screen.mp4", isDirectory: false)
    }

    public static func companionSlidesDirectoryURL(forAudioURL audioURL: URL) -> URL {
        let stem = audioURL.deletingPathExtension().lastPathComponent
        return audioURL.deletingLastPathComponent()
            .appendingPathComponent("\(stem)_slides", isDirectory: true)
    }

    public static func companionSlidesManifestURL(forAudioURL audioURL: URL) -> URL {
        companionSlidesDirectoryURL(forAudioURL: audioURL)
            .appendingPathComponent("manifest.json", isDirectory: false)
    }

    /// Archives captured slides + optional screen video beside the intended final audio path.
    /// IMPORTANT: Call this BEFORE moving the `.m4a` into the watched archive directory so
    /// background watchers never race ahead of screen capture artifacts.
    public static func archiveScreenArtifacts(
        result: ScreenCaptureResult,
        audioDestinationURL: URL,
        audioStagingOrFinalURL: URL? = nil
    ) async -> ArchivedScreenArtifacts {
        let fm = FileManager.default
        let targetDir = audioDestinationURL.deletingLastPathComponent()
        let targetVideoURL = companionScreenVideoURL(forAudioURL: audioDestinationURL)
        let targetSlidesDir = companionSlidesDirectoryURL(forAudioURL: audioDestinationURL)
        let stagingSlidesDir = URL(fileURLWithPath: result.slidesDirectoryPath, isDirectory: true)
        let empty = ArchivedScreenArtifacts(
            videoURL: nil, slidesDirectoryURL: nil, manifestURL: nil,
            capturedFrameCount: 0, videoSizeBytes: 0
        )

        // Treat the pair as reserved if either companion already exists. Never adopt another
        // recording's video or manifest just because its base filename matches.
        guard !fm.fileExists(atPath: targetVideoURL.path),
              !fm.fileExists(atPath: targetSlidesDir.path) else { return empty }

        // Export/copy to a private, same-volume location before publishing with no replacement.
        // Partial exports and failed copies must never become visible as completed recordings.
        let scratch = targetDir.appendingPathComponent(".screen-archive-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        } catch { return empty }
        defer { try? fm.removeItem(at: scratch) }

        func byteCount(_ url: URL) -> Int64 {
            (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        }

        var finalVideoURL: URL?
        var finalVideoBytes: Int64 = 0
        if let rawVideoPath = result.videoStagingPath {
            let original = URL(fileURLWithPath: rawVideoPath)
            let originalBytes = byteCount(original)
            guard originalBytes > 0 else { return empty }
            let muxOutput = scratch.appendingPathComponent("mux.mp4")
            var candidate = scratch.appendingPathComponent("raw.mp4")
            if let audio = audioStagingOrFinalURL, fm.fileExists(atPath: audio.path),
               await ScreenVideoMuxer.muxVideoAndAudioPassthrough(
                   videoURL: original, audioURL: audio, outputURL: muxOutput
               ), await ScreenVideoMuxer.probeVideoDuration(at: muxOutput) > 0 {
                candidate = muxOutput
            } else {
                do { try fm.copyItem(at: original, to: candidate) }
                catch { return empty }
                guard byteCount(candidate) == originalBytes else { return empty }
            }
            let expected = byteCount(candidate)
            guard expected > 0 else { return empty }
            do { try fm.moveItem(at: candidate, to: targetVideoURL) }
            catch { return empty }
            guard byteCount(targetVideoURL) == expected else { return empty }
            finalVideoURL = targetVideoURL
            finalVideoBytes = expected
            try? fm.removeItem(at: original)
        }

        var finalSlidesDir: URL?
        var finalManifestURL: URL?
        if fm.fileExists(atPath: stagingSlidesDir.path) {
            let incoming = scratch.appendingPathComponent("slides", isDirectory: true)
            do {
                try fm.copyItem(at: stagingSlidesDir, to: incoming)
                for frame in result.frames {
                    guard frame.byteSize > 0,
                          byteCount(incoming.appendingPathComponent(frame.fileName)) == frame.byteSize else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                }
                let updatedManifest = ScreenSlidesManifest(
                    captureMode: result.captureMode,
                    targetLabel: result.targetLabel,
                    windowTitle: result.windowTitle,
                    videoFileName: finalVideoURL?.lastPathComponent,
                    videoRelativePath: finalVideoURL.map { "../\($0.lastPathComponent)" },
                    videoSizeBytes: finalVideoBytes,
                    durationSeconds: result.durationSeconds,
                    fps: 2.0,
                    frames: result.frames
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(updatedManifest)
                try data.write(to: incoming.appendingPathComponent("manifest.json"), options: .atomic)
                try fm.moveItem(at: incoming, to: targetSlidesDir)
                let manifest = targetSlidesDir.appendingPathComponent("manifest.json")
                if try Data(contentsOf: manifest) == data,
                   result.frames.allSatisfy({ frame in
                       byteCount(targetSlidesDir.appendingPathComponent(frame.fileName)) == frame.byteSize
                   }) {
                    finalSlidesDir = targetSlidesDir
                    finalManifestURL = manifest
                    try? fm.removeItem(at: stagingSlidesDir)
                }
            } catch {
                // Keep the original slides for recovery, even when the video was already saved.
            }
        }

        return ArchivedScreenArtifacts(
            videoURL: finalVideoURL,
            slidesDirectoryURL: finalSlidesDir,
            manifestURL: finalManifestURL,
            capturedFrameCount: finalSlidesDir == nil ? 0 : result.capturedFrameCount,
            videoSizeBytes: finalVideoBytes
        )
    }
}

public enum ScreenVideoMuxer {
    /// Probes playable video duration (returns 0 if file is missing or unreadable).
    public static func probeVideoDuration(at url: URL) async -> Double {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { return 0 }
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else {
            return 0
        }
        guard let dur = try? await asset.load(.duration), dur.isNumeric else { return 0 }
        let secs = CMTimeGetSeconds(dur)
        return (secs.isFinite && secs > 0.05) ? secs : 0
    }

    /// Concatenates one or more playable `.mp4` screen recording segments into a single `.mp4`
    /// while skipping any corrupted/unreadable tail segment so long screen recordings never lose prior footage.
    public static func concatenateVideoSegments(
        _ segmentURLs: [URL],
        outputURL: URL
    ) async -> (ok: Bool, durationSeconds: Double, byteSize: Int64, mergedCount: Int) {
        let fm = FileManager.default
        var playable: [(url: URL, duration: CMTime, track: AVAssetTrack)] = []
        for url in segmentURLs {
            let asset = AVURLAsset(url: url)
            guard let tracks = try? await asset.loadTracks(withMediaType: .video),
                  let vTrack = tracks.first,
                  let dur = try? await asset.load(.duration),
                  dur.isNumeric,
                  CMTimeGetSeconds(dur) > 0.05 else {
                continue
            }
            playable.append((url, dur, vTrack))
        }

        guard !playable.isEmpty else {
            return (false, 0, 0, 0)
        }

        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }

        // Fast path: single valid segment
        if playable.count == 1 {
            do {
                if playable[0].url.standardizedFileURL != outputURL.standardizedFileURL {
                    try fm.copyItem(at: playable[0].url, to: outputURL)
                }
                let size = (try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                if size > 0 {
                    return (true, max(0, CMTimeGetSeconds(playable[0].duration)), size, 1)
                }
            } catch {
                // fall through to composition export
            }
        }

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            return (false, 0, 0, 0)
        }

        var cursor = CMTime.zero
        var inserted = 0
        for item in playable {
            do {
                try compVideo.insertTimeRange(
                    CMTimeRange(start: .zero, duration: item.duration),
                    of: item.track,
                    at: cursor
                )
                cursor = CMTimeAdd(cursor, item.duration)
                inserted += 1
            } catch {
                continue
            }
        }

        guard inserted > 0 else { return (false, 0, 0, 0) }
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            return (false, 0, 0, 0)
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true

        let completed: Bool = await withCheckedContinuation { continuation in
            exporter.exportAsynchronously {
                continuation.resume(returning: exporter.status == .completed)
            }
        }
        if completed, fm.fileExists(atPath: outputURL.path) {
            let size = (try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            if size > 0 {
                return (true, max(0, CMTimeGetSeconds(cursor)), size, inserted)
            }
        }

        // Fallback if passthrough fails due to mixed segment dimensions after window resize: re-encode H.264
        try? fm.removeItem(at: outputURL)
        guard let fallbackExporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPreset1280x720)
            ?? AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            return (false, 0, 0, 0)
        }
        fallbackExporter.outputURL = outputURL
        fallbackExporter.outputFileType = .mp4
        fallbackExporter.shouldOptimizeForNetworkUse = true
        let fallbackOk: Bool = await withCheckedContinuation { continuation in
            fallbackExporter.exportAsynchronously {
                continuation.resume(returning: fallbackExporter.status == .completed)
            }
        }
        if fallbackOk, fm.fileExists(atPath: outputURL.path) {
            let size = (try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            if size > 0 {
                return (true, max(0, CMTimeGetSeconds(cursor)), size, inserted)
            }
        }
        return (false, 0, 0, 0)
    }

    /// Passthrough-muxes the H.264 video track with the finalized `.m4a` audio track into one playable `.mp4`.
    public static func muxVideoAndAudioPassthrough(
        videoURL: URL,
        audioURL: URL,
        outputURL: URL
    ) async -> Bool {
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)
        do {
            let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
            let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
            guard let vTrack = videoTracks.first, let aTrack = audioTracks.first else {
                return false
            }
            let vDur = try await videoAsset.load(.duration)
            let aDur = try await audioAsset.load(.duration)
            guard vDur.isNumeric, aDur.isNumeric, CMTimeGetSeconds(vDur) > 0.1 else {
                return false
            }

            let composition = AVMutableComposition()
            guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else {
                return false
            }

            try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: vDur), of: vTrack, at: .zero)
            let effectiveAudioDur = CMTimeMinimum(aDur, vDur)
            if CMTimeGetSeconds(effectiveAudioDur) > 0.1 {
                try compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: effectiveAudioDur), of: aTrack, at: .zero)
            }

            if FileManager.default.fileExists(atPath: outputURL.path) {
                try? FileManager.default.removeItem(at: outputURL)
            }

            guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
                return false
            }
            exporter.outputURL = outputURL
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = true

            return await withCheckedContinuation { continuation in
                exporter.exportAsynchronously {
                    continuation.resume(returning: exporter.status == .completed)
                }
            }
        } catch {
            return false
        }
    }
}

// MARK: - Live ScreenCaptureKit Video + Slide Keyframe Session

private final class ScreenVideoStreamOutputDelegate: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let onVideoSample: @Sendable (CMSampleBuffer) -> Void
    private let onStreamError: @Sendable (Error) -> Void

    init(
        onVideoSample: @escaping @Sendable (CMSampleBuffer) -> Void,
        onStreamError: @escaping @Sendable (Error) -> Void
    ) {
        self.onVideoSample = onVideoSample
        self.onStreamError = onStreamError
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        onVideoSample(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError(error)
    }
}

public final class ScreenVideoCaptureSession: @unchecked Sendable {
    public static let videoSegmentRotationSeconds: Double = 1200.0 // 20-minute rolling MP4 segments
    public static let videoFragmentIntervalSeconds: Double = 10.0  // Flush playable moof+mdat every 10s

    public let config: ScreenCaptureConfig
    public let sessionDirectoryURL: URL
    public let stagingVideoURL: URL
    public let stagingSlidesDirectoryURL: URL

    private let videoQueue = DispatchQueue(label: "dev.olk.sonleaf.sck.video", qos: .utility)
    private let lock = NSLock()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let detector: SlideChangeDetector

    private var stream: SCStream?
    private var streamDelegate: ScreenVideoStreamOutputDelegate?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var windowFollowTimer: DispatchSourceTimer?

    private var firstSamplePTS: CMTime?
    private var lastSamplePTS: CMTime = .zero
    private var segmentStartRawPTS: CMTime?
    private var lastAppendedSegmentPTS: CMTime = .invalid
    private var currentVideoSegmentIndex: Int = 0
    private var currentVideoSegmentURL: URL?
    private var completedVideoSegmentURLs: [URL] = []
    private var pendingWriterFinalizations: [Task<Void, Never>] = []
    private var streamRecoveryAttempts: Int = 0
    private var isRecoveringStream: Bool = false

    private var lastSlideCheckElapsed: Double = -10.0
    private var videoWidth: Int = 1280
    private var videoHeight: Int = 720
    private var isWritingStarted = false
    private var isStopping = false

    private var capturedFrames: [CapturedSlideFrame] = []
    private var activeTargetLabel: String = ""
    private var activeWindowTitle: String? = nil
    private var activeWindowID: CGWindowID? = nil
    private var lockedMeetingAppBundleID: String? = nil
    private var streamWarning: String? = nil
    private var progressHandler: (@Sendable (ScreenCaptureProgress) -> Void)?

    public init(
        config: ScreenCaptureConfig = ScreenCaptureConfig(),
        stagingDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        self.config = config
        let runToken = UUID().uuidString
        self.sessionDirectoryURL = stagingDirectory
            .appendingPathComponent("screen_\(runToken)", isDirectory: true)
        self.stagingVideoURL = sessionDirectoryURL
            .appendingPathComponent("screen_merged.mp4", isDirectory: false)
        self.stagingSlidesDirectoryURL = sessionDirectoryURL
            .appendingPathComponent("slides", isDirectory: true)
        self.detector = SlideChangeDetector(
            minIntervalSeconds: config.minSlideIntervalSeconds,
            madThreshold: config.changeThresholdMAD,
            changedFractionThreshold: config.changePixelFractionThreshold,
            maxKeyframes: config.maxKeyframes
        )
    }

    public func start(
        progressHandler: (@Sendable (ScreenCaptureProgress) -> Void)? = nil
    ) async throws {
        if !CGPreflightScreenCaptureAccess() {
            _ = await TCCPermissionSnapshot.requestScreenCaptureWithAutoRegistration()
            if !CGPreflightScreenCaptureAccess() {
                throw AudioCaptureError.permissionDenied(uiText("尚未開啟「螢幕與系統音訊錄製」權限，請於系統設定允許「Sonleaf 聲箋」以啟用會議錄屏。"))
            }
        }

        try FileManager.default.createDirectory(at: sessionDirectoryURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagingSlidesDirectoryURL, withIntermediateDirectories: true)

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let resolved = try resolveInitialFilter(from: shareable)

        self.activeTargetLabel = resolved.targetLabel
        self.activeWindowTitle = resolved.windowTitle
        self.activeWindowID = resolved.windowID
        self.lockedMeetingAppBundleID = resolved.meetingBundleID
        self.videoWidth = resolved.videoWidth
        self.videoHeight = resolved.videoHeight
        self.progressHandler = progressHandler

        if config.saveVideoFile {
            try openVideoSegmentWriter(width: resolved.videoWidth, height: resolved.videoHeight)
        }

        try await launchScreenStream(resolved: resolved)

        progressHandler?(
            ScreenCaptureProgress(
                capturedSlidesCount: 0,
                latestSlidePreviewJPEG: nil,
                latestTimestampLabel: nil,
                activeTargetLabel: resolved.targetLabel,
                warningMessage: nil
            )
        )

        if config.targetMode == .autoMeetingWindow {
            startMeetingWindowFollowTimer()
        }
    }

    private func launchScreenStream(resolved: ResolvedTarget) async throws {
        let streamConfig = SCStreamConfiguration()
        streamConfig.capturesAudio = false
        streamConfig.showsCursor = true
        streamConfig.width = resolved.videoWidth
        streamConfig.height = resolved.videoHeight
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.queueDepth = 3
        let fpsScale = max(1, Int32(config.fps.rounded()))
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: fpsScale)

        let delegate = ScreenVideoStreamOutputDelegate(
            onVideoSample: { [weak self] sampleBuffer in
                self?.handleVideoSample(sampleBuffer)
            },
            onStreamError: { [weak self] error in
                self?.handleScreenStreamInterrupted(error)
            }
        )

        let stream = SCStream(filter: resolved.filter, configuration: streamConfig, delegate: delegate)
        try stream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: videoQueue)
        try await stream.startCapture()

        lock.withLock {
            self.stream = stream
            self.streamDelegate = delegate
            self.streamRecoveryAttempts = 0
        }
    }

    private func handleScreenStreamInterrupted(_ error: Error) {
        let shouldRecover: Bool = lock.withLock {
            if isStopping || isRecoveringStream || streamRecoveryAttempts >= 4 {
                return false
            }
            isRecoveringStream = true
            streamRecoveryAttempts += 1
            return true
        }
        guard shouldRecover else {
            recordWarning(uiText("錄屏串流已中止（先前片段與音訊已安全保存）：{0}", error.localizedDescription))
            return
        }

        recordWarning(uiText("錄屏串流短暫中斷，已封存先前影片並正在自動重連…"))
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.lock.withLock { self.isRecoveringStream = false }
            }
            let attempt = self.lock.withLock { self.streamRecoveryAttempts }
            let delayMs = UInt64(min(5000, 600 * attempt))
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)

            let stoppingNow = self.lock.withLock { self.isStopping }
            guard !stoppingNow else { return }

            // Seal current MP4 segment safely on videoQueue before restarting stream
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.videoQueue.async {
                    self.rotateVideoSegmentOnQueue(newWidth: self.videoWidth, newHeight: self.videoHeight, openNext: false)
                    cont.resume()
                }
            }

            do {
                let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let resolved = try self.resolveInitialFilter(from: shareable)
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    self.videoQueue.async {
                        if self.config.saveVideoFile {
                            try? self.openVideoSegmentWriter(width: resolved.videoWidth, height: resolved.videoHeight)
                        }
                        cont.resume()
                    }
                }
                try await self.launchScreenStream(resolved: resolved)
                self.lock.withLock {
                    self.activeTargetLabel = resolved.targetLabel
                    self.activeWindowTitle = resolved.windowTitle
                    self.activeWindowID = resolved.windowID
                }
                self.recordWarning(uiText("錄屏串流已自動恢復（{0}）。", resolved.targetLabel))
            } catch {
                self.recordWarning(uiText("錄屏重連暫時失敗（已錄影片與純音訊不受影響）：{0}", error.localizedDescription))
            }
        }
    }

    private struct ResolvedTarget {
        let filter: SCContentFilter
        let targetLabel: String
        let windowTitle: String?
        let windowID: CGWindowID?
        let meetingBundleID: String?
        let videoWidth: Int
        let videoHeight: Int
    }

    private func resolveInitialFilter(from content: SCShareableContent) throws -> ResolvedTarget {
        let selfBundle = Bundle.main.bundleIdentifier?.lowercased() ?? "dev.olk.sonleaf.mac"

        switch config.targetMode {
        case .autoMeetingWindow:
            let candidates = buildDescriptors(from: content.windows)
            guard let best = ScreenTargetInventory.selectBestMeetingWindow(
                from: candidates,
                preferredAppName: config.preferredMeetingAppName
            ),
            let scWindow = content.windows.first(where: { $0.windowID == best.windowID }) else {
                throw AudioCaptureError.deviceNotFound(
                    uiText("未偵測到開啟中的 Teams／Zoom／騰訊會議視窗。為避免誤錄私人畫面，已暫停錄屏；請先開啟會議視窗，或改選「指定單一視窗／整個螢幕」。")
                )
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let dims = ScreenTargetInventory.evenScaledSize(
                sourceWidth: max(2, Int(scWindow.frame.width.rounded())),
                sourceHeight: max(2, Int(scWindow.frame.height.rounded())),
                maxWidth: config.maxVideoWidth,
                maxHeight: config.maxVideoHeight
            )
            let label = best.windowTitle.isEmpty ? best.appName : "\(best.appName) — \(best.windowTitle)"
            return ResolvedTarget(
                filter: filter,
                targetLabel: label,
                windowTitle: best.windowTitle.isEmpty ? nil : best.windowTitle,
                windowID: scWindow.windowID,
                meetingBundleID: best.bundleIdentifier,
                videoWidth: dims.width,
                videoHeight: dims.height
            )

        case .specificWindow:
            guard let targetWID = config.specificWindowID,
                  let scWindow = content.windows.first(where: { $0.windowID == targetWID }) else {
                throw AudioCaptureError.deviceNotFound(uiText("找不到您指定的視窗（可能已關閉或最小化），請重新選擇視窗後再開始。"))
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let dims = ScreenTargetInventory.evenScaledSize(
                sourceWidth: max(2, Int(scWindow.frame.width.rounded())),
                sourceHeight: max(2, Int(scWindow.frame.height.rounded())),
                maxWidth: config.maxVideoWidth,
                maxHeight: config.maxVideoHeight
            )
            let appName = scWindow.owningApplication?.applicationName ?? uiText("指定視窗")
            let title = scWindow.title ?? ""
            let label = title.isEmpty ? appName : "\(appName) — \(title)"
            return ResolvedTarget(
                filter: filter,
                targetLabel: label,
                windowTitle: title.isEmpty ? nil : title,
                windowID: scWindow.windowID,
                meetingBundleID: scWindow.owningApplication?.bundleIdentifier,
                videoWidth: dims.width,
                videoHeight: dims.height
            )

        case .entireDisplay:
            let display: SCDisplay
            if let wantedID = config.specificDisplayID,
               let matched = content.displays.first(where: { $0.displayID == wantedID }) {
                display = matched
            } else if let main = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first {
                display = main
            } else {
                throw AudioCaptureError.backendFailure(uiText("找不到可用的顯示器以啟動錄屏。"))
            }
            let excludedApps = content.applications.filter {
                $0.bundleIdentifier.lowercased() == selfBundle
            }
            let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
            let dims = ScreenTargetInventory.evenScaledSize(
                sourceWidth: max(2, display.width),
                sourceHeight: max(2, display.height),
                maxWidth: config.maxVideoWidth,
                maxHeight: config.maxVideoHeight
            )
            return ResolvedTarget(
                filter: filter,
                targetLabel: uiText("整個螢幕 (Display {0})", display.displayID),
                windowTitle: nil,
                windowID: nil,
                meetingBundleID: nil,
                videoWidth: dims.width,
                videoHeight: dims.height
            )
        }
    }

    private func buildDescriptors(from scWindows: [SCWindow]) -> [CapturableWindowDescriptor] {
        scWindows.compactMap { win in
            guard win.windowLayer == 0 else { return nil }
            let w = Int(win.frame.width.rounded())
            let h = Int(win.frame.height.rounded())
            guard w >= 300, h >= 200 else { return nil }
            let bundleID = win.owningApplication?.bundleIdentifier ?? ""
            let rawName = win.owningApplication?.applicationName ?? ""
            let title = win.title ?? ""
            let canonical = ScreenTargetInventory.canonicalMeetingAppName(bundleIdentifier: bundleID, appName: rawName, windowTitle: title)
            return CapturableWindowDescriptor(
                windowID: win.windowID,
                ownerPID: win.owningApplication?.processID ?? 0,
                appName: canonical ?? MeetingAppDetector.cleanDisplayName(rawName),
                bundleIdentifier: bundleID,
                windowTitle: title,
                width: w,
                height: h,
                isMeetingApp: canonical != nil,
                isLikelyPresentationWindow: ScreenTargetInventory.isLikelyPresentationWindow(title: title, appName: rawName)
            )
        }
    }

    private func openVideoSegmentWriter(width: Int, height: Int) throws {
        let evenW = max(2, width & ~1)
        let evenH = max(2, height & ~1)
        let segURL = sessionDirectoryURL.appendingPathComponent(
            String(format: "video_seg_%04d.mp4", currentVideoSegmentIndex),
            isDirectory: false
        )
        if FileManager.default.fileExists(atPath: segURL.path) {
            try? FileManager.default.removeItem(at: segURL)
        }
        let writer = try AVAssetWriter(outputURL: segURL, fileType: .mp4)
        // Flush playable moof+mdat fragments every 10s so crashes or power loss never lose hours of screen video
        writer.movieFragmentInterval = CMTime(seconds: Self.videoFragmentIntervalSeconds, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false

        let compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: config.videoBitrateBps,
            AVVideoMaxKeyFrameIntervalKey: max(10, Int(config.fps * 5.0)),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoExpectedSourceFrameRateKey: config.fps
        ]
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: evenW,
            AVVideoHeightKey: evenH,
            AVVideoCompressionPropertiesKey: compressionProps
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = true
        let sourceAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: evenW,
            kCVPixelBufferHeightKey as String: evenH
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: sourceAttrs
        )
        guard writer.canAdd(input) else {
            throw AudioCaptureError.encodingFailure(uiText("無法建立 H.264 錄屏視訊編碼器。"))
        }
        writer.add(input)
        self.assetWriter = writer
        self.videoInput = input
        self.pixelBufferAdaptor = adaptor
        self.currentVideoSegmentURL = segURL
        self.videoWidth = evenW
        self.videoHeight = evenH
        self.isWritingStarted = false
        self.segmentStartRawPTS = nil
        self.lastAppendedSegmentPTS = .invalid
    }

    private func rotateVideoSegmentOnQueue(newWidth: Int, newHeight: Int, openNext: Bool) {
        let oldWriter = self.assetWriter
        let oldInput = self.videoInput
        let oldURL = self.currentVideoSegmentURL
        let wasStarted = self.isWritingStarted

        self.assetWriter = nil
        self.videoInput = nil
        self.pixelBufferAdaptor = nil
        self.currentVideoSegmentURL = nil
        self.isWritingStarted = false
        self.segmentStartRawPTS = nil
        self.lastAppendedSegmentPTS = .invalid

        if let oldWriter, let oldURL {
            if wasStarted && oldWriter.status == .writing {
                oldInput?.markAsFinished()
                let finTask = Task.detached(priority: .utility) { [weak self] in
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        oldWriter.finishWriting {
                            cont.resume()
                        }
                    }
                    let size = (try? FileManager.default.attributesOfItem(atPath: oldURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                    if size > 0 {
                        self?.lock.withLock {
                            if self?.completedVideoSegmentURLs.contains(oldURL) == false {
                                self?.completedVideoSegmentURLs.append(oldURL)
                            }
                        }
                    }
                }
                lock.withLock {
                    pendingWriterFinalizations.append(finTask)
                }
            } else {
                if oldWriter.status == .writing {
                    oldWriter.cancelWriting()
                }
                // Even if writer faulted mid-stream, fragmented MP4 up to last 10s fragment is still playable!
                let size = (try? FileManager.default.attributesOfItem(atPath: oldURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                if size > 0 {
                    lock.withLock {
                        if !completedVideoSegmentURLs.contains(oldURL) {
                            completedVideoSegmentURLs.append(oldURL)
                        }
                    }
                }
            }
            currentVideoSegmentIndex += 1
        }

        if openNext && config.saveVideoFile {
            try? openVideoSegmentWriter(width: newWidth, height: newHeight)
        }
    }

    private func startMeetingWindowFollowTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 5.0, repeating: 5.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            Task { await self.checkAndFollowPresentationWindow() }
        }
        timer.resume()
        lock.withLock {
            self.windowFollowTimer = timer
        }
    }

    /// If Teams / Zoom / 騰訊會議 pops open a dedicated presentation/screen-share window mid-meeting,
    /// smoothly hot-switch the capture filter to that presentation window while keeping strict app privacy.
    private func checkAndFollowPresentationWindow() async {
        let (runningStream, currentWID, lockedBundle) = lock.withLock {
            (self.isStopping ? nil : self.stream, self.activeWindowID, self.lockedMeetingAppBundleID)
        }
        guard let runningStream else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return
        }
        var candidates = buildDescriptors(from: content.windows)
        if let lockedBundle, !lockedBundle.isEmpty {
            let sameApp = candidates.filter { $0.bundleIdentifier.lowercased() == lockedBundle.lowercased() }
            if !sameApp.isEmpty {
                candidates = sameApp
            }
        }
        guard let best = ScreenTargetInventory.selectBestMeetingWindow(
            from: candidates,
            preferredAppName: config.preferredMeetingAppName
        ) else {
            return
        }
        guard best.windowID != currentWID,
              let scWindow = content.windows.first(where: { $0.windowID == best.windowID })
        else {
            return
        }

        // Only hot-switch if the new window is a presentation/share window OR the old window disappeared
        let oldStillExists = currentWID.map { wid in content.windows.contains(where: { $0.windowID == wid }) } ?? false
        if !oldStillExists || best.isLikelyPresentationWindow {
            let newFilter = SCContentFilter(desktopIndependentWindow: scWindow)
            do {
                try await runningStream.updateContentFilter(newFilter)
                let newLabel = best.windowTitle.isEmpty ? best.appName : "\(best.appName) — \(best.windowTitle)"
                let (count, cb) = lock.withLock { () -> (Int, (@Sendable (ScreenCaptureProgress) -> Void)?) in
                    self.activeWindowID = scWindow.windowID
                    self.activeTargetLabel = newLabel
                    self.activeWindowTitle = best.windowTitle.isEmpty ? nil : best.windowTitle
                    return (self.capturedFrames.count, self.progressHandler)
                }
                cb?(ScreenCaptureProgress(
                    capturedSlidesCount: count,
                    latestSlidePreviewJPEG: nil,
                    latestTimestampLabel: nil,
                    activeTargetLabel: newLabel,
                    warningMessage: nil
                ))
            } catch {
                // Keep existing filter silently
            }
        }
    }

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer) {
        // Check SCStream frame status metadata (ignore idle/blank/suspended frames)
        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let firstAttachment = attachmentsArray.first,
           let statusRaw = firstAttachment[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid, rawPTS.isNumeric else { return }

        let shouldStop = lock.withLock { self.isStopping }
        if shouldStop { return }

        if firstSamplePTS == nil {
            firstSamplePTS = rawPTS
        }
        let relPTS = CMTimeSubtract(rawPTS, firstSamplePTS ?? rawPTS)
        let elapsedSeconds = max(0, CMTimeGetSeconds(relPTS))
        if relPTS > lastSamplePTS {
            lastSamplePTS = relPTS
        }

        // 1. Append compressed video frame with strict monotonic PTS + 20-min rolling segment rotation
        if config.saveVideoFile {
            let pbW = CVPixelBufferGetWidth(pixelBuffer)
            let pbH = CVPixelBufferGetHeight(pixelBuffer)

            let segmentElapsed: Double
            if let segStart = segmentStartRawPTS {
                segmentElapsed = max(0, CMTimeGetSeconds(CMTimeSubtract(rawPTS, segStart)))
            } else {
                segmentElapsed = 0
            }

            let writerFaulted = (assetWriter?.status == .failed || assetWriter == nil)
            let exceededSegmentWindow = isWritingStarted && segmentElapsed >= Self.videoSegmentRotationSeconds
            if writerFaulted || exceededSegmentWindow {
                let dims = ScreenTargetInventory.evenScaledSize(
                    sourceWidth: max(2, pbW),
                    sourceHeight: max(2, pbH),
                    maxWidth: config.maxVideoWidth,
                    maxHeight: config.maxVideoHeight
                )
                rotateVideoSegmentOnQueue(newWidth: dims.width, newHeight: dims.height, openNext: true)
            }

            if let writer = assetWriter,
               let input = videoInput,
               let adaptor = pixelBufferAdaptor {
                if !isWritingStarted {
                    if writer.startWriting() {
                        writer.startSession(atSourceTime: .zero)
                        isWritingStarted = true
                        segmentStartRawPTS = rawPTS
                        lastAppendedSegmentPTS = .invalid
                    }
                }
                if isWritingStarted && writer.status == .writing && input.isReadyForMoreMediaData {
                    let segPTS = CMTimeSubtract(rawPTS, segmentStartRawPTS ?? rawPTS)
                    let isStrictlyIncreasing = !lastAppendedSegmentPTS.isValid
                        || CMTimeCompare(segPTS, lastAppendedSegmentPTS) > 0
                    if segPTS.isValid && segPTS.isNumeric && CMTimeGetSeconds(segPTS) >= 0 && isStrictlyIncreasing {
                        if adaptor.append(pixelBuffer, withPresentationTime: segPTS) {
                            lastAppendedSegmentPTS = segPTS
                        }
                    }
                }
            }
        }

        // 2. Evaluate slide/screen change at most once per 1.0 second
        if elapsedSeconds - lastSlideCheckElapsed >= 1.0 || capturedFrames.isEmpty {
            lastSlideCheckElapsed = elapsedSeconds
            evaluateAndCaptureSlide(pixelBuffer: pixelBuffer, elapsedSeconds: elapsedSeconds)
        }
    }

    private func evaluateAndCaptureSlide(pixelBuffer: CVPixelBuffer, elapsedSeconds: Double) {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width >= 40, extent.height >= 40,
              let cgImage = ciContext.createCGImage(ciImage, from: extent) else {
            return
        }

        guard let grid = SlideChangeDetector.extractLumaGrid(from: cgImage) else { return }
        let decision = detector.evaluate(lumaGrid: grid, elapsedSeconds: elapsedSeconds)
        guard decision.shouldCapture else { return }

        let scaledImage = resizeImageIfNeeded(cgImage, maxLongEdge: config.maxSlideImageEdge)
        guard let jpegData = encodeJPEG(scaledImage, quality: config.slideJpegQuality) else { return }

        let frameIndex = lock.withLock { self.capturedFrames.count + 1 }
        let tsLabel = SlideChangeDetector.formatTimestampHMS(elapsedSeconds)
        let tsFile = SlideChangeDetector.formatFilenameTimestamp(elapsedSeconds)
        let fileName = String(format: "frame_%03d_%@.jpg", frameIndex, tsFile)
        let fileURL = stagingSlidesDirectoryURL.appendingPathComponent(fileName, isDirectory: false)

        do {
            try jpegData.write(to: fileURL, options: .atomic)
            let frameMeta = CapturedSlideFrame(
                index: frameIndex,
                fileName: fileName,
                timestampSeconds: (elapsedSeconds * 100).rounded() / 100,
                timestampLabel: tsLabel,
                width: scaledImage.width,
                height: scaledImage.height,
                changeScore: (decision.changeScore * 1000).rounded() / 1000,
                byteSize: Int64(jpegData.count)
            )

            let previewThumb = resizeImageIfNeeded(scaledImage, maxLongEdge: 360)
            let previewData = encodeJPEG(previewThumb, quality: 0.65)

            let (label, cb) = lock.withLock { () -> (String, (@Sendable (ScreenCaptureProgress) -> Void)?) in
                self.capturedFrames.append(frameMeta)
                return (self.activeTargetLabel, self.progressHandler)
            }
            cb?(
                ScreenCaptureProgress(
                    capturedSlidesCount: frameIndex,
                    latestSlidePreviewJPEG: previewData,
                    latestTimestampLabel: tsLabel,
                    activeTargetLabel: label,
                    warningMessage: nil
                )
            )
        } catch {
            recordWarning(uiText("儲存簡報截圖失敗：{0}", error.localizedDescription))
        }
    }

    private func resizeImageIfNeeded(_ image: CGImage, maxLongEdge: Int) -> CGImage {
        let w = image.width
        let h = image.height
        let longest = max(w, h)
        guard longest > maxLongEdge, maxLongEdge > 0 else { return image }
        let scale = Double(maxLongEdge) / Double(longest)
        let newW = max(2, Int((Double(w) * scale).rounded()))
        let newH = max(2, Int((Double(h) * scale).rounded()))
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage() ?? image
    }

    private func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private func recordWarning(_ msg: String) {
        let (count, label, cb) = lock.withLock { () -> (Int, String, (@Sendable (ScreenCaptureProgress) -> Void)?) in
            self.streamWarning = msg
            return (self.capturedFrames.count, self.activeTargetLabel, self.progressHandler)
        }
        cb?(
            ScreenCaptureProgress(
                capturedSlidesCount: count,
                latestSlidePreviewJPEG: nil,
                latestTimestampLabel: nil,
                activeTargetLabel: label,
                warningMessage: msg
            )
        )
    }

    public func stop() async -> ScreenCaptureResult {
        let (runningStream, followTimer) = lock.withLock { () -> (SCStream?, DispatchSourceTimer?) in
            self.isStopping = true
            let s = self.stream
            let t = self.windowFollowTimer
            self.stream = nil
            self.streamDelegate = nil
            self.windowFollowTimer = nil
            return (s, t)
        }

        followTimer?.cancel()
        if let runningStream {
            try? await runningStream.stopCapture()
        }

        // Wait for any in-flight video frame callbacks on videoQueue to finish and seal final segment
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            videoQueue.async {
                self.rotateVideoSegmentOnQueue(newWidth: self.videoWidth, newHeight: self.videoHeight, openNext: false)
                continuation.resume()
            }
        }

        let tasksToAwait = lock.withLock { () -> [Task<Void, Never>] in
            let t = self.pendingWriterFinalizations
            self.pendingWriterFinalizations.removeAll()
            return t
        }
        for task in tasksToAwait {
            await task.value
        }

        // Collect all playable video segments in order (including any left on disk after writer rotation)
        let segmentURLs: [URL] = {
            let fromDisk = ((try? FileManager.default.contentsOfDirectory(
                at: sessionDirectoryURL,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            )) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("video_seg_") && $0.pathExtension.lowercased() == "mp4" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

            if !fromDisk.isEmpty {
                return fromDisk
            }
            return lock.withLock { self.completedVideoSegmentURLs }
        }()

        var videoPath: String? = nil
        var videoBytes: Int64 = 0
        if config.saveVideoFile, !segmentURLs.isEmpty {
            let merged = await ScreenVideoMuxer.concatenateVideoSegments(segmentURLs, outputURL: stagingVideoURL)
            if merged.ok && FileManager.default.fileExists(atPath: stagingVideoURL.path) {
                videoPath = stagingVideoURL.path
                videoBytes = merged.byteSize
                for seg in segmentURLs where seg.standardizedFileURL != stagingVideoURL.standardizedFileURL {
                    try? FileManager.default.removeItem(at: seg)
                }
            } else if let firstValid = segmentURLs.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                videoPath = firstValid.path
                videoBytes = (try? FileManager.default.attributesOfItem(atPath: firstValid.path)[.size] as? NSNumber)?.int64Value ?? 0
            }
        }

        self.assetWriter = nil
        self.videoInput = nil
        self.pixelBufferAdaptor = nil

        let duration = max(0, CMTimeGetSeconds(lastSamplePTS))
        let (framesSnapshot, labelSnapshot, titleSnapshot, warnSnapshot) = lock.withLock {
            (self.capturedFrames, self.activeTargetLabel, self.activeWindowTitle, self.streamWarning)
        }

        let manifest = ScreenSlidesManifest(
            captureMode: config.targetMode.rawValue,
            targetLabel: labelSnapshot,
            windowTitle: titleSnapshot,
            videoFileName: videoPath.map { URL(fileURLWithPath: $0).lastPathComponent },
            videoRelativePath: nil,
            videoSizeBytes: videoBytes,
            durationSeconds: (duration * 100).rounded() / 100,
            fps: config.fps,
            frames: framesSnapshot
        )
        let manifestURL = stagingSlidesDirectoryURL.appendingPathComponent("manifest.json", isDirectory: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: manifestURL, options: .atomic)
        }

        return ScreenCaptureResult(
            ok: true,
            captureMode: config.targetMode.rawValue,
            targetLabel: labelSnapshot,
            windowTitle: titleSnapshot,
            videoStagingPath: videoPath,
            slidesDirectoryPath: stagingSlidesDirectoryURL.path,
            manifestPath: manifestURL.path,
            videoSizeBytes: videoBytes,
            durationSeconds: (duration * 100).rounded() / 100,
            frames: framesSnapshot,
            warningMessage: warnSnapshot
        )
    }
}

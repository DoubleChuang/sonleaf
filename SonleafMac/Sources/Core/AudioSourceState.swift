import MeetingRecorderCore
import Foundation
import CoreAudio
import CoreGraphics
import Darwin
import AppKit

public enum AudioSourceMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case internalSystem = "internal"
    case externalMic = "external"
    case combined = "both"

    public var id: String { rawValue }

    public var sourceTag: String { rawValue }

    public var displayName: String {
        switch self {
        case .internalSystem:
            return uiText("電腦裡面的聲音 (Internal System Audio)")
        case .externalMic:
            return uiText("外面的聲音 (External Microphone)")
        case .combined:
            return uiText("電腦 + 麥克風 (Both Internal & External)")
        }
    }

    public var shortLabel: String {
        switch self {
        case .internalSystem:
            return uiText("電腦裡面的聲音")
        case .externalMic:
            return uiText("外面的聲音")
        case .combined:
            return uiText("電腦 + 麥克風")
        }
    }

    public var descriptionText: String {
        switch self {
        case .internalSystem:
            return uiText("擷取 Teams、Zoom、瀏覽器會議、騰訊會議等任何電腦內部播放的聲音")
        case .externalMic:
            return uiText("擷取麥克風接收的現場與本機發言人聲音")
        case .combined:
            return uiText("同步混音錄製電腦內部聲音與麥克風外部聲音")
        }
    }

    public var includesInternal: Bool {
        self == .internalSystem || self == .combined
    }

    public var includesExternal: Bool {
        self == .externalMic || self == .combined
    }

    public init?(flexible value: String) {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "internal", "internalsystem", "internal_system", "system", "computer", "電腦", "電腦裡面的聲音", "电脑", "电脑里面的声音", "mac audio":
            self = .internalSystem
        case "external", "externalmic", "external_mic", "mic", "microphone", "麥克風", "外面的聲音", "麦克风", "外面的声音":
            self = .externalMic
        case "both", "combined", "mix", "mixed", "雙向", "電腦 + 麥克風", "双向", "电脑 + 麦克风", "mac audio + microphone":
            self = .combined
        default:
            return nil
        }
    }
}

public enum AudioOutputFormat: String, Codable, CaseIterable, Sendable {
    case m4a
    case wav

    public var fileExtension: String { rawValue }

    public init?(pathExtension: String) {
        switch pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "m4a", "aac":
            self = .m4a
        case "wav", "wave":
            self = .wav
        default:
            return nil
        }
    }
}

public struct AudioEncodingConfig: Codable, Equatable, Sendable {
    public var format: AudioOutputFormat
    public var bitrateBps: Int
    public var sampleRateHz: Double
    public var channelCount: Int

    public static let defaultBitrateBps = 48_000
    public static let defaultSampleRateHz = 48_000.0

    public init(
        format: AudioOutputFormat = .m4a,
        bitrateBps: Int = AudioEncodingConfig.defaultBitrateBps,
        sampleRateHz: Double = AudioEncodingConfig.defaultSampleRateHz,
        channelCount: Int = 1
    ) {
        self.format = format
        self.bitrateBps = min(max(bitrateBps, 24_000), 192_000)
        self.sampleRateHz = min(max(sampleRateHz, 16_000), 48_000)
        self.channelCount = min(max(channelCount, 1), 2)
    }

    public func estimatedMegabytes(forDurationSeconds seconds: Double) -> Double {
        guard seconds > 0 else { return 0 }
        switch format {
        case .m4a:
            return (Double(bitrateBps) / 8.0 * seconds) / 1_000_000.0
        case .wav:
            return (sampleRateHz * Double(channelCount) * 2.0 * seconds) / 1_000_000.0
        }
    }
}

public struct AudioDeviceDescriptor: Codable, Identifiable, Hashable, Sendable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    public let deviceID: UInt32
    public let hasInput: Bool
    public let hasOutput: Bool
    public let isVirtualLoopback: Bool
    public let sampleRateHz: Double

    public init(
        uid: String,
        name: String,
        deviceID: UInt32 = 0,
        hasInput: Bool,
        hasOutput: Bool,
        isVirtualLoopback: Bool,
        sampleRateHz: Double = 48_000
    ) {
        self.uid = uid
        self.name = name
        self.deviceID = deviceID
        self.hasInput = hasInput
        self.hasOutput = hasOutput
        self.isVirtualLoopback = isVirtualLoopback
        self.sampleRateHz = sampleRateHz
    }
}

public enum AudioDeviceInventory {
    private static let virtualLoopbackMarkers = [
        "blackhole",
        "soundflower",
        "loopback",
        "msteamsaudio",
        "microsoft teams audio",
        "parrotaudio",
        "vb-cable",
        "virtual",
        "existential audio"
    ]

    public static func isLikelyVirtualLoopback(name: String, uid: String) -> Bool {
        let combined = "\(name) \(uid)".lowercased()
        return virtualLoopbackMarkers.contains { combined.contains($0) }
    }

    /// Enumerates CoreAudio devices without triggering Microphone or ScreenCapture TCC prompts.
    public static func listDevices() -> [AudioDeviceDescriptor] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        let fetchStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )
        guard fetchStatus == noErr else { return [] }

        return deviceIDs.compactMap { devID in
            guard let name = stringProperty(deviceID: devID, selector: kAudioObjectPropertyName),
                  let uid = stringProperty(deviceID: devID, selector: kAudioDevicePropertyDeviceUID)
            else {
                return nil
            }
            let inputChannels = channelCount(deviceID: devID, scope: kAudioDevicePropertyScopeInput)
            let outputChannels = channelCount(deviceID: devID, scope: kAudioDevicePropertyScopeOutput)
            let sampleRate = nominalSampleRate(deviceID: devID) ?? 48_000
            let isLoopback = isLikelyVirtualLoopback(name: name, uid: uid)

            return AudioDeviceDescriptor(
                uid: uid,
                name: name,
                deviceID: devID,
                hasInput: inputChannels > 0,
                hasOutput: outputChannels > 0,
                isVirtualLoopback: isLoopback,
                sampleRateHz: sampleRate
            )
        }
    }

    public static func inputDevices() -> [AudioDeviceDescriptor] {
        listDevices().filter { $0.hasInput }
    }

    public static func virtualLoopbackDevices() -> [AudioDeviceDescriptor] {
        listDevices().filter { $0.hasInput && $0.isVirtualLoopback }
    }

    public static func resolveDevice(query: String, devices: [AudioDeviceDescriptor]? = nil) -> AudioDeviceDescriptor? {
        let pool = devices ?? listDevices()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        if let exactUID = pool.first(where: { $0.uid == trimmed }) {
            return exactUID
        }
        if let exactName = pool.first(where: { $0.name.lowercased() == lower }) {
            return exactName
        }
        return pool.first(where: { $0.name.lowercased().contains(lower) || $0.uid.lowercased().contains(lower) })
    }

    public struct ResolvedInputDevice: Equatable, Sendable {
        public let device: AudioDeviceDescriptor?
        public let usedFallback: Bool
        public let requestedQuery: String?

        public init(device: AudioDeviceDescriptor?, usedFallback: Bool, requestedQuery: String?) {
            self.device = device
            self.usedFallback = usedFallback
            self.requestedQuery = requestedQuery
        }
    }

    /// Resolves a requested input device query, automatically falling back to the system default
    /// (or first available input device) when a previously saved Bluetooth/USB mic is disconnected.
    public static func resolveInputDeviceOrFallback(
        query: String?,
        devices: [AudioDeviceDescriptor]? = nil,
        defaultUID: String? = nil
    ) -> ResolvedInputDevice {
        let pool = devices ?? inputDevices()
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty, let matched = resolveDevice(query: trimmed, devices: pool) {
            return ResolvedInputDevice(device: matched, usedFallback: false, requestedQuery: trimmed)
        }
        let resolvedDefaultUID = defaultUID ?? defaultInputDeviceUID()
        let fallbackDev = resolvedDefaultUID.flatMap { uid in pool.first(where: { $0.uid == uid }) } ?? pool.first
        return ResolvedInputDevice(
            device: fallbackDev,
            usedFallback: !trimmed.isEmpty,
            requestedQuery: trimmed.isEmpty ? nil : trimmed
        )
    }

    public static func defaultInputDeviceUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID = AudioDeviceID(0)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &devID
        )
        guard status == noErr, devID != 0 else { return nil }
        return stringProperty(deviceID: devID, selector: kAudioDevicePropertyDeviceUID)
    }

    private static func stringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &cfStr)
        guard status == noErr, let value = cfStr?.takeRetainedValue() else {
            return nil
        }
        return value as String
    }

    private static func channelCount(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr, dataSize > 0 else { return 0 }

        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(dataSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        let bufferList = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        let fetchStatus = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, bufferList)
        guard fetchStatus == noErr else { return 0 }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func nominalSampleRate(deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var dataSize = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &rate)
        guard status == noErr, rate > 0 else { return nil }
        return rate
    }
}

public enum AppDetectionSignal: String, Codable, Equatable, Sendable {
    case activeCallAudio = "active_call_audio"
    case activeAudioOutput = "active_audio_output"
    case activeAudioInput = "active_audio_input"
    case activeMeetingWindow = "active_meeting_window"
    case visibleWindow = "visible_window"
    case manualSelection = "manual_selection"

    public var badgePrefix: String {
        switch self {
        case .activeCallAudio:
            return uiText("通話中")
        case .activeAudioOutput:
            return uiText("正在發聲")
        case .activeAudioInput:
            return uiText("收音中")
        case .activeMeetingWindow:
            return uiText("會議視窗")
        case .visibleWindow:
            return uiText("開啟中")
        case .manualSelection:
            return uiText("已指定")
        }
    }

    public var symbolName: String {
        switch self {
        case .activeCallAudio:
            return "phone.connection.fill"
        case .activeAudioOutput:
            return "speaker.wave.2.fill"
        case .activeAudioInput:
            return "mic.fill"
        case .activeMeetingWindow:
            return "video.fill"
        case .visibleWindow:
            return "macwindow"
        case .manualSelection:
            return "checkmark.circle.fill"
        }
    }
}

public struct DetectedMeetingApp: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(canonicalName)|\(bundleIdentifier)" }
    public let canonicalName: String
    public let bundleIdentifier: String
    public let localizedName: String
    public let isActiveAudio: Bool
    public let isActiveAudioOutput: Bool
    public let isActiveAudioInput: Bool
    public let signal: AppDetectionSignal
    public let windowTitle: String?

    private enum CodingKeys: String, CodingKey {
        case canonicalName
        case bundleIdentifier
        case localizedName
        case isActiveAudio
        case isActiveAudioOutput
        case isActiveAudioInput
        case signal
        case windowTitle
    }

    public init(
        canonicalName: String,
        bundleIdentifier: String,
        localizedName: String,
        isActiveAudio: Bool = false,
        isActiveAudioOutput: Bool = false,
        isActiveAudioInput: Bool = false,
        signal: AppDetectionSignal = .activeMeetingWindow,
        windowTitle: String? = nil
    ) {
        self.canonicalName = canonicalName
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.isActiveAudio = isActiveAudio
        self.isActiveAudioOutput = isActiveAudioOutput
        self.isActiveAudioInput = isActiveAudioInput
        self.signal = signal
        self.windowTitle = windowTitle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.canonicalName = try c.decode(String.self, forKey: .canonicalName)
        self.bundleIdentifier = try c.decode(String.self, forKey: .bundleIdentifier)
        self.localizedName = try c.decode(String.self, forKey: .localizedName)
        self.isActiveAudio = try c.decodeIfPresent(Bool.self, forKey: .isActiveAudio) ?? false
        self.isActiveAudioOutput = try c.decodeIfPresent(Bool.self, forKey: .isActiveAudioOutput) ?? false
        self.isActiveAudioInput = try c.decodeIfPresent(Bool.self, forKey: .isActiveAudioInput) ?? false
        self.signal = try c.decodeIfPresent(AppDetectionSignal.self, forKey: .signal) ?? .activeMeetingWindow
        self.windowTitle = try c.decodeIfPresent(String.self, forKey: .windowTitle)
    }
}

public struct AudioProcessActivitySample: Equatable, Sendable {
    public let pid: Int32
    public let parentPID: Int32
    public let bundleIdentifier: String
    public let processName: String
    public let isRunningOutput: Bool
    public let isRunningInput: Bool

    public init(
        pid: Int32,
        parentPID: Int32 = 0,
        bundleIdentifier: String,
        processName: String,
        isRunningOutput: Bool,
        isRunningInput: Bool
    ) {
        self.pid = pid
        self.parentPID = parentPID
        self.bundleIdentifier = bundleIdentifier
        self.processName = processName
        self.isRunningOutput = isRunningOutput
        self.isRunningInput = isRunningInput
    }

    public var isActive: Bool {
        isRunningOutput || isRunningInput
    }
}

public struct VisibleWindowSample: Equatable, Sendable {
    public let ownerPID: Int32
    public let ownerName: String
    public let bundleIdentifier: String
    public let windowTitle: String
    public let width: Int
    public let height: Int
    public let zOrder: Int

    public init(
        ownerPID: Int32,
        ownerName: String,
        bundleIdentifier: String,
        windowTitle: String,
        width: Int,
        height: Int,
        zOrder: Int = 0
    ) {
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.width = width
        self.height = height
        self.zOrder = zOrder
    }
}

public struct RunningAppSample: Equatable, Sendable {
    public let pid: Int32
    public let bundleIdentifier: String
    public let localizedName: String
    public let isRegularApp: Bool
    public let isActive: Bool

    public init(
        pid: Int32,
        bundleIdentifier: String,
        localizedName: String,
        isRegularApp: Bool = true,
        isActive: Bool = false
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.isRegularApp = isRegularApp
        self.isActive = isActive
    }
}

public enum MeetingAppDetector {
    public static let supportedApps = [
        "Microsoft Teams",
        "Zoom",
        "VooV Meeting",
        "Webex",
        "FaceTime",
        "Google Meet",
        "DingTalk",
        "Lark / 飛書",
        "Slack",
        "Discord",
        "WeChat",
        "WhatsApp",
        "LINE",
        "Telegram"
    ]

    private static let selfBundleIdentifiers = ["dev.olk.sonleaf.mac"]

    private static let excludedSystemBundlePrefixes = [
        "com.apple.audio",
        "com.apple.audiomxd",
        "com.apple.mediaremoted",
        "com.apple.assistant",
        "com.apple.corespeech",
        "com.apple.controlcenter",
        "com.apple.powerchime",
        "com.apple.universalaccess",
        "com.apple.accessibility",
        "com.apple.cmio",
        "com.apple.mediaanalysis",
        "com.apple.replayd",
        "com.apple.shazamkit",
        "com.apple.cloudpaird",
        "com.apple.quicklook",
        "com.apple.windowserver",
        "com.apple.dock",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.spotlight",
        "com.apple.siri",
        "com.apple.loginwindow",
        "com.apple.finder"
    ]

    private static let excludedSystemExactNames: Set<String> = [
        "coreaudiod",
        "systemsoundserverd",
        "audiomxd",
        "mediaremoted",
        "control centre",
        "control center",
        "universalaccessd",
        "powerchime",
        "windowserver",
        "dock",
        "spotlight"
    ]

    /// Background ambient/wallpaper or passive note-taking audio monitors that hold CoreAudio
    /// hooks open even while idle, so they should never hijack auto-detection.
    private static let excludedAmbientAutoDetectBundles: Set<String> = [
        "whbalzac.dongtaizhuomian",
        "notion.id",
        "notion.id.helper",
        "md.obsidian",
        "com.granola.app",
        "ai.krisp.krispMac"
    ]

    /// Chat-first apps that typically stay open 24/7 in the background.
    /// They are ONLY auto-detected when actively streaming audio (CoreAudio) or displaying an explicit call window.
    private static let chatFirstCanonicalNames: Set<String> = [
        "WeChat",
        "WhatsApp",
        "LINE",
        "Telegram",
        "Slack",
        "Discord",
        "Messages"
    ]

    /// Dedicated conferencing apps that may be detected from a visible on-screen window even before audio starts.
    private static let dedicatedMeetingCanonicalNames: Set<String> = [
        "Microsoft Teams",
        "Zoom",
        "VooV Meeting",
        "Webex",
        "FaceTime",
        "DingTalk",
        "Lark / 飛書",
        "Skype"
    ]

    private static let browserCanonicalNames: Set<String> = [
        "Google Chrome",
        "Safari",
        "Microsoft Edge",
        "Arc",
        "Brave",
        "Firefox",
        "Opera"
    ]

    private static let explicitCallWindowKeywords = [
        "voice call", "video call", "huddle", "in call", "calling", "meeting", "screen share", "sharing",
        "語音通話", "視訊通話", "通話中", "會議", "螢幕共享", "共享畫面",
        "语音通话", "视频通话", "会议", "屏幕共享", "共享屏幕"
    ]

    public static func cleanDisplayName(_ raw: String) -> String {
        let strippedBidi = raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v == 0x200E || v == 0x200F || v == 0xFEFF { return false }
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return false }
            return true
        }
        var cleaned = String(String.UnicodeScalarView(strippedBidi))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let helperSuffixes = [
            " Graphics and Media",
            " Web Content",
            " Networking",
            " Helper (Renderer)",
            " Helper (GPU)",
            " Helper (Plugin)",
            " Helper (Aperitif)",
            " Helper",
            " WebView",
            " ModuleHost",
            " (Notification Center)"
        ]
        for suffix in helperSuffixes {
            if cleaned.hasSuffix(suffix) {
                cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return cleaned
    }

    public static func isSystemAudioDaemon(bundleIdentifier: String, processName: String) -> Bool {
        let bundle = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = cleanDisplayName(processName).lowercased()
        if selfBundleIdentifiers.contains(bundle) {
            return true
        }
        if excludedSystemExactNames.contains(name) || excludedSystemExactNames.contains(bundle) {
            return true
        }
        if excludedSystemBundlePrefixes.contains(where: { bundle.hasPrefix($0) }) {
            return true
        }
        if bundle.isEmpty && name.isEmpty {
            return true
        }
        return false
    }

    public static func canonicalKnownAppName(bundleIdentifier: String, appName: String) -> String? {
        let bundle = bundleIdentifier.lowercased()
        let name = cleanDisplayName(appName).lowercased()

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
        if bundle.contains("com.tencent.xinwechat") || name == "wechat" || name == "weixin" || name.contains("微信") {
            return "WeChat"
        }
        if bundle.contains("net.whatsapp.whatsapp") || name == "whatsapp" {
            return "WhatsApp"
        }
        if bundle.contains("com.cisco.webex") || bundle.contains("cisco-systems.spark") || name.contains("webex") {
            return "Webex"
        }
        if bundle.contains("com.apple.facetime") || name == "facetime" {
            return "FaceTime"
        }
        if bundle.contains("com.alibaba.dingtalk") || bundle.contains("dingtalk") || name.contains("dingtalk") || name.contains("釘釘") || name.contains("钉钉") {
            return "DingTalk"
        }
        if bundle.contains("com.electron.lark") || bundle.contains("feishu") || bundle.contains("larksuite")
            || name == "lark" || name.contains("飛書") || name.contains("飞书") {
            return "Lark / 飛書"
        }
        if bundle.contains("com.tinyspeck.slackmacgap") || name == "slack" {
            return "Slack"
        }
        if bundle.contains("com.hnc.discord") || name == "discord" {
            return "Discord"
        }
        if bundle.contains("jp.naver.line") || name == "line" {
            return "LINE"
        }
        if bundle.contains("telegram") || name == "telegram" {
            return "Telegram"
        }
        if bundle.contains("com.skype.") || name == "skype" {
            return "Skype"
        }
        if bundle.contains("com.apple.mobilesms") || name == "messages" || name == "訊息" {
            return "Messages"
        }
        if bundle.hasPrefix("com.google.chrome") || name.hasPrefix("google chrome") {
            return "Google Chrome"
        }
        if bundle == "com.apple.safari" || name == "safari" {
            return "Safari"
        }
        if bundle.hasPrefix("com.microsoft.edgemac") || name.hasPrefix("microsoft edge") {
            return "Microsoft Edge"
        }
        if bundle.hasPrefix("company.thebrowser.browser") || name == "arc" {
            return "Arc"
        }
        if bundle.hasPrefix("com.brave.browser") || name.hasPrefix("brave") {
            return "Brave"
        }
        if bundle.hasPrefix("org.mozilla.firefox") || name == "firefox" {
            return "Firefox"
        }
        if bundle.hasPrefix("com.spotify.client") || name == "spotify" {
            return "Spotify"
        }
        if bundle == "com.apple.music" || name == "music" || name == "音樂" {
            return "Music"
        }
        if bundle == "com.apple.quicktimeplayerx" || name.contains("quicktime") {
            return "QuickTime Player"
        }
        if bundle.hasPrefix("org.videolan.vlc") || name == "vlc" {
            return "VLC"
        }
        if bundle.hasPrefix("com.colliderli.iina") || name == "iina" {
            return "IINA"
        }
        return nil
    }

    public static func isExplicitCallWindowTitle(_ title: String, appName: String) -> Bool {
        let lowerTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowerTitle.isEmpty else { return false }
        let cleanApp = cleanDisplayName(appName).lowercased()
        if lowerTitle == cleanApp || lowerTitle == "weixin" || lowerTitle == "wechat" || lowerTitle == "微信" || lowerTitle == "whatsapp" {
            return false
        }
        return explicitCallWindowKeywords.contains { lowerTitle.contains($0) }
    }

    public static func inferBrowserMeetingService(windowTitle: String, browserName: String) -> String? {
        let lower = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        let shortBrowser: String
        switch browserName {
        case "Google Chrome": shortBrowser = "Chrome"
        case "Microsoft Edge": shortBrowser = "Edge"
        default: shortBrowser = browserName
        }

        if lower.contains("google meet") || lower.hasPrefix("meet - ") || lower.contains("meet.google.com") {
            return "Google Meet (\(shortBrowser))"
        }
        if lower.contains("microsoft teams") || lower.contains("teams.microsoft.com") {
            return "Microsoft Teams (\(shortBrowser))"
        }
        if lower.contains("zoom meeting") || lower.contains("zoom.us") || lower.contains("zoom webinar") {
            return "Zoom (\(shortBrowser))"
        }
        if lower.contains("voov") || lower.contains("騰訊會議") || lower.contains("腾讯会议") || lower.contains("tencent meeting") {
            return "VooV Meeting (\(shortBrowser))"
        }
        if lower.contains("webex") {
            return "Webex (\(shortBrowser))"
        }
        if lower.contains("飛書") || lower.contains("飞书") || lower.contains("lark meeting") {
            return "Lark / 飛書 (\(shortBrowser))"
        }
        if lower.contains("釘釘") || lower.contains("钉钉") || lower.contains("dingtalk") {
            return "DingTalk (\(shortBrowser))"
        }
        if lower.contains("youtube") {
            return "YouTube (\(shortBrowser))"
        }
        return nil
    }

    private static func isExcludedAmbientApp(bundleIdentifier: String, canonicalName: String) -> Bool {
        let bundle = bundleIdentifier.lowercased()
        if excludedAmbientAutoDetectBundles.contains(where: { bundle == $0 || bundle.hasPrefix($0 + ".") }) {
            return true
        }
        let lowerName = canonicalName.lowercased()
        return lowerName == "dynamic wallpaper" || lowerName == "notion" || lowerName == "obsidian"
    }

    private static func resolveHostIdentity(
        for sample: AudioProcessActivitySample,
        runningAppsByPID: [Int32: RunningAppSample],
        regularApps: [RunningAppSample]
    ) -> (canonicalName: String, bundleIdentifier: String, localizedName: String)? {
        let bundleLower = sample.bundleIdentifier.lowercased()

        // Telephony / FaceTime daemon maps to FaceTime only when FaceTime is running.
        if bundleLower == "com.apple.avconferenced" || bundleLower == "com.apple.telephonyutilities" {
            if let ft = regularApps.first(where: { $0.bundleIdentifier.lowercased() == "com.apple.facetime" }) {
                return ("FaceTime", ft.bundleIdentifier, "FaceTime")
            }
            return nil
        }

        if isSystemAudioDaemon(bundleIdentifier: sample.bundleIdentifier, processName: sample.processName) {
            return nil
        }

        // WebKit GPU/Media helper carries host name in localizedName (e.g., "Safari Graphics and Media")
        if bundleLower.hasPrefix("com.apple.webkit.") {
            let cleanedHost = cleanDisplayName(sample.processName)
            if !cleanedHost.isEmpty,
               !cleanedHost.lowercased().contains("webthumbnail"),
               !cleanedHost.lowercased().contains("webkit") {
                if let matchedRegular = regularApps.first(where: {
                    cleanDisplayName($0.localizedName).caseInsensitiveCompare(cleanedHost) == .orderedSame
                }) {
                    let known = canonicalKnownAppName(
                        bundleIdentifier: matchedRegular.bundleIdentifier,
                        appName: matchedRegular.localizedName
                    ) ?? cleanDisplayName(matchedRegular.localizedName)
                    return (known, matchedRegular.bundleIdentifier, cleanDisplayName(matchedRegular.localizedName))
                }
                let known = canonicalKnownAppName(bundleIdentifier: "", appName: cleanedHost) ?? cleanedHost
                return (known, sample.bundleIdentifier, cleanedHost)
            }
            return nil
        }

        // Direct known app match
        if let known = canonicalKnownAppName(bundleIdentifier: sample.bundleIdentifier, appName: sample.processName) {
            let hostBundle = regularApps.first(where: {
                canonicalKnownAppName(bundleIdentifier: $0.bundleIdentifier, appName: $0.localizedName) == known
            })?.bundleIdentifier ?? sample.bundleIdentifier
            return (known, hostBundle, known)
        }

        // Exact PID match against regular running app
        if let direct = runningAppsByPID[sample.pid], direct.isRegularApp {
            let clean = cleanDisplayName(direct.localizedName)
            let known = canonicalKnownAppName(bundleIdentifier: direct.bundleIdentifier, appName: clean) ?? clean
            if !known.isEmpty {
                return (known, direct.bundleIdentifier, clean)
            }
        }

        // Parent PID match against regular running app
        if sample.parentPID > 1, let parent = runningAppsByPID[sample.parentPID], parent.isRegularApp {
            let clean = cleanDisplayName(parent.localizedName)
            let known = canonicalKnownAppName(bundleIdentifier: parent.bundleIdentifier, appName: clean) ?? clean
            if !known.isEmpty {
                return (known, parent.bundleIdentifier, clean)
            }
        }

        // Longest bundle-ID prefix match against regular running apps (handles Electron/Chromium helpers generically)
        if !bundleLower.isEmpty {
            let matched = regularApps
                .filter { app in
                    let b = app.bundleIdentifier.lowercased()
                    return !b.isEmpty && (bundleLower == b || bundleLower.hasPrefix(b + "."))
                }
                .max(by: { $0.bundleIdentifier.count < $1.bundleIdentifier.count })
            if let matched {
                let clean = cleanDisplayName(matched.localizedName)
                let known = canonicalKnownAppName(bundleIdentifier: matched.bundleIdentifier, appName: clean) ?? clean
                if !known.isEmpty {
                    return (known, matched.bundleIdentifier, clean)
                }
            }
        }

        // Fallback to cleaned process name if meaningful
        let fallbackName = cleanDisplayName(sample.processName)
        if !fallbackName.isEmpty, !isSystemAudioDaemon(bundleIdentifier: sample.bundleIdentifier, processName: fallbackName) {
            return (fallbackName, sample.bundleIdentifier, fallbackName)
        }
        return nil
    }

    /// Pure deterministic ranking combining CoreAudio live audio activity with visible on-screen windows.
    /// - Never false-positives idle background chat apps (e.g., idle WeChat / WhatsApp).
    /// - Automatically detects ANY third-party app when it is actively outputting audio or using the microphone.
    public static func resolveDetectedApps(
        audioProcesses: [AudioProcessActivitySample],
        visibleWindows: [VisibleWindowSample],
        runningApps: [RunningAppSample],
        selfPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> [DetectedMeetingApp] {
        let runningByPID = Dictionary(
            runningApps.compactMap { sample -> (Int32, RunningAppSample)? in
                guard sample.pid > 0 else { return nil }
                return (sample.pid, sample)
            },
            uniquingKeysWith: { first, second in
                if first.isActive != second.isActive {
                    return first.isActive ? first : second
                }
                if first.isRegularApp != second.isRegularApp {
                    return first.isRegularApp ? first : second
                }
                return first
            }
        )
        let regularApps = runningApps.filter { $0.isRegularApp && $0.pid != selfPID && !selfBundleIdentifiers.contains($0.bundleIdentifier.lowercased()) }

        struct Candidate {
            var canonicalName: String
            var bundleIdentifier: String
            var localizedName: String
            var isActiveAudioOutput: Bool = false
            var isActiveAudioInput: Bool = false
            var hasVisibleWindow: Bool = false
            var isExplicitCallWindow: Bool = false
            var isDedicatedMeetingApp: Bool = false
            var windowTitle: String? = nil
            var bestWindowZOrder: Int = Int.max
            var isFrontmostApp: Bool = false
        }

        var candidatesByKey: [String: Candidate] = [:]

        // Helper to inspect best visible window for a canonical app / bundle
        func bestWindowFor(canonical: String, bundle: String) -> VisibleWindowSample? {
            let bundleLower = bundle.lowercased()
            let matching = visibleWindows.filter { win in
                let winBundle = win.bundleIdentifier.lowercased()
                let winCanonical = canonicalKnownAppName(bundleIdentifier: win.bundleIdentifier, appName: win.ownerName)
                    ?? cleanDisplayName(win.ownerName)
                return winCanonical.caseInsensitiveCompare(canonical) == .orderedSame
                    || (!bundleLower.isEmpty && !winBundle.isEmpty && (winBundle == bundleLower || bundleLower.hasPrefix(winBundle + ".")))
            }
            return matching.min(by: { lhs, rhs in
                let lhsCall = isExplicitCallWindowTitle(lhs.windowTitle, appName: lhs.ownerName)
                let rhsCall = isExplicitCallWindowTitle(rhs.windowTitle, appName: rhs.ownerName)
                if lhsCall != rhsCall { return lhsCall && !rhsCall }
                return lhs.zOrder < rhs.zOrder
            })
        }

        // 1. Live CoreAudio active audio processes (highest-fidelity signal: works for ANY app on macOS!)
        for proc in audioProcesses where proc.isActive && proc.pid != selfPID {
            guard let host = resolveHostIdentity(
                for: proc,
                runningAppsByPID: runningByPID,
                regularApps: regularApps
            ) else {
                continue
            }
            if isExcludedAmbientApp(bundleIdentifier: host.bundleIdentifier, canonicalName: host.canonicalName) {
                continue
            }

            var displayCanonical = host.canonicalName
            var matchedTitle: String? = nil
            let visibleWin = bestWindowFor(canonical: host.canonicalName, bundle: host.bundleIdentifier)
            if let visibleWin {
                matchedTitle = visibleWin.windowTitle.isEmpty ? nil : visibleWin.windowTitle
                if browserCanonicalNames.contains(host.canonicalName),
                   let serviceName = inferBrowserMeetingService(windowTitle: visibleWin.windowTitle, browserName: host.canonicalName) {
                    displayCanonical = serviceName
                }
            }

            let key = displayCanonical.lowercased()
            var entry = candidatesByKey[key] ?? Candidate(
                canonicalName: displayCanonical,
                bundleIdentifier: host.bundleIdentifier,
                localizedName: host.localizedName
            )
            entry.isActiveAudioOutput = entry.isActiveAudioOutput || proc.isRunningOutput
            entry.isActiveAudioInput = entry.isActiveAudioInput || proc.isRunningInput
            entry.isDedicatedMeetingApp = entry.isDedicatedMeetingApp
                || dedicatedMeetingCanonicalNames.contains(host.canonicalName)
                || displayCanonical.contains("Google Meet")
            if let visibleWin {
                entry.hasVisibleWindow = true
                entry.bestWindowZOrder = min(entry.bestWindowZOrder, visibleWin.zOrder)
                if entry.windowTitle == nil { entry.windowTitle = matchedTitle }
                if isExplicitCallWindowTitle(visibleWin.windowTitle, appName: visibleWin.ownerName) {
                    entry.isExplicitCallWindow = true
                }
            }
            if regularApps.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(host.bundleIdentifier) == .orderedSame })?.isActive == true {
                entry.isFrontmostApp = true
            }
            candidatesByKey[key] = entry
        }

        // 2. Visible on-screen dedicated meeting windows & active browser meeting tabs (NEVER idle chat apps!)
        for win in visibleWindows where win.ownerPID != selfPID && win.width >= 300 && win.height >= 200 {
            if isSystemAudioDaemon(bundleIdentifier: win.bundleIdentifier, processName: win.ownerName) {
                continue
            }
            let baseCanonical = canonicalKnownAppName(bundleIdentifier: win.bundleIdentifier, appName: win.ownerName)
                ?? cleanDisplayName(win.ownerName)
            guard !baseCanonical.isEmpty else { continue }
            if isExcludedAmbientApp(bundleIdentifier: win.bundleIdentifier, canonicalName: baseCanonical) {
                continue
            }

            let isBrowser = browserCanonicalNames.contains(baseCanonical)
            let browserService = isBrowser
                ? inferBrowserMeetingService(windowTitle: win.windowTitle, browserName: baseCanonical)
                : nil
            let isExplicitCall = isExplicitCallWindowTitle(win.windowTitle, appName: win.ownerName)
            let isDedicatedMeeting = dedicatedMeetingCanonicalNames.contains(baseCanonical)
            let isChatFirst = chatFirstCanonicalNames.contains(baseCanonical)

            // Only include passive visible windows for:
            // (a) Dedicated meeting apps (Teams, Zoom, VooV, Webex, FaceTime, DingTalk, Lark)
            // (b) Browser tabs showing a web meeting (Google Meet, Teams Web, Zoom Web, etc. - excluding plain YouTube unless playing audio)
            // (c) Chat-first apps (WeChat, WhatsApp, Slack, Discord) ONLY when showing an explicit voice/video call window
            let eligiblePassiveWindow: Bool
            if isDedicatedMeeting {
                eligiblePassiveWindow = true
            } else if let browserService, !browserService.hasPrefix("YouTube") {
                eligiblePassiveWindow = true
            } else if isChatFirst && isExplicitCall {
                eligiblePassiveWindow = true
            } else {
                eligiblePassiveWindow = false
            }

            guard eligiblePassiveWindow else { continue }

            let finalCanonical = browserService ?? baseCanonical
            let key = finalCanonical.lowercased()
            var entry = candidatesByKey[key] ?? Candidate(
                canonicalName: finalCanonical,
                bundleIdentifier: win.bundleIdentifier,
                localizedName: cleanDisplayName(win.ownerName)
            )
            entry.hasVisibleWindow = true
            entry.isDedicatedMeetingApp = entry.isDedicatedMeetingApp || isDedicatedMeeting || (browserService != nil)
            entry.isExplicitCallWindow = entry.isExplicitCallWindow || isExplicitCall
            entry.bestWindowZOrder = min(entry.bestWindowZOrder, win.zOrder)
            if entry.windowTitle == nil && !win.windowTitle.isEmpty {
                entry.windowTitle = win.windowTitle
            }
            if runningByPID[win.ownerPID]?.isActive == true {
                entry.isFrontmostApp = true
            }
            candidatesByKey[key] = entry
        }

        func score(_ c: Candidate) -> Int {
            var s = 0
            if c.isActiveAudioOutput && c.isActiveAudioInput {
                s += 120
            } else if c.isActiveAudioOutput {
                s += 85
            } else if c.isActiveAudioInput {
                s += 65
            } else if c.isExplicitCallWindow {
                s += 45
            } else if c.isDedicatedMeetingApp && c.hasVisibleWindow {
                s += 30
            }

            if c.isDedicatedMeetingApp {
                s += 20
            } else if browserCanonicalNames.contains(c.canonicalName) || c.canonicalName.contains("(") {
                s += 12
            }
            if c.isExplicitCallWindow {
                s += 15
            }
            if c.hasVisibleWindow {
                s += 8
            }
            if c.isFrontmostApp {
                s += 6
            }
            if c.bestWindowZOrder < 20 {
                s += max(0, 5 - c.bestWindowZOrder / 4)
            }
            return s
        }

        let sorted = candidatesByKey.values.sorted { lhs, rhs in
            let ls = score(lhs)
            let rs = score(rhs)
            if ls != rs { return ls > rs }
            return lhs.canonicalName < rhs.canonicalName
        }

        return sorted.map { c in
            let signal: AppDetectionSignal
            if c.isActiveAudioOutput && c.isActiveAudioInput {
                signal = .activeCallAudio
            } else if c.isActiveAudioOutput {
                signal = .activeAudioOutput
            } else if c.isActiveAudioInput {
                signal = .activeAudioInput
            } else {
                signal = .activeMeetingWindow
            }
            return DetectedMeetingApp(
                canonicalName: c.canonicalName,
                bundleIdentifier: c.bundleIdentifier,
                localizedName: c.localizedName,
                isActiveAudio: c.isActiveAudioOutput || c.isActiveAudioInput,
                isActiveAudioOutput: c.isActiveAudioOutput,
                isActiveAudioInput: c.isActiveAudioInput,
                signal: signal,
                windowTitle: c.windowTitle
            )
        }
    }

    /// Returns auto-detected apps first, followed by all other visible normal user apps so the user
    /// can manually select ANY app in one click when desired.
    public static func resolveSelectableApps(
        detected: [DetectedMeetingApp],
        visibleWindows: [VisibleWindowSample],
        selfPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> [DetectedMeetingApp] {
        var result = detected
        var seenNames = Set(detected.map { $0.canonicalName.lowercased() })

        for win in visibleWindows where win.ownerPID != selfPID && win.width >= 240 && win.height >= 160 {
            if isSystemAudioDaemon(bundleIdentifier: win.bundleIdentifier, processName: win.ownerName) {
                continue
            }
            let name = canonicalKnownAppName(bundleIdentifier: win.bundleIdentifier, appName: win.ownerName)
                ?? cleanDisplayName(win.ownerName)
            guard !name.isEmpty else { continue }
            let key = name.lowercased()
            if seenNames.insert(key).inserted {
                result.append(
                    DetectedMeetingApp(
                        canonicalName: name,
                        bundleIdentifier: win.bundleIdentifier,
                        localizedName: cleanDisplayName(win.ownerName),
                        isActiveAudio: false,
                        isActiveAudioOutput: false,
                        isActiveAudioInput: false,
                        signal: .visibleWindow,
                        windowTitle: win.windowTitle.isEmpty ? nil : win.windowTitle
                    )
                )
            }
        }
        return result
    }

    /// Queries macOS CoreAudio Process Object list (macOS 14.2+) without triggering any TCC prompt.
    public static func sampleCoreAudioProcesses() -> [AudioProcessActivitySample] {
        guard #available(macOS 14.2, *) else {
            return []
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var objectIDs = [AudioObjectID](repeating: 0, count: count)
        let fetchStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &dataSize,
            &objectIDs
        )
        guard fetchStatus == noErr else { return [] }

        let runningByPID = indexRunningAppsByPID(NSWorkspace.shared.runningApplications)

        var samples: [AudioProcessActivitySample] = []
        samples.reserveCapacity(objectIDs.count)

        for objID in objectIDs {
            var isOut: UInt32 = 0
            var u32Size = UInt32(MemoryLayout<UInt32>.size)
            var outAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectGetPropertyData(objID, &outAddr, 0, nil, &u32Size, &isOut)

            var isIn: UInt32 = 0
            u32Size = UInt32(MemoryLayout<UInt32>.size)
            var inAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectGetPropertyData(objID, &inAddr, 0, nil, &u32Size, &isIn)

            if isOut == 0 && isIn == 0 {
                continue
            }

            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &pid)

            var bundleCF: Unmanaged<CFString>?
            var bSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let bStatus = AudioObjectGetPropertyData(objID, &bAddr, 0, nil, &bSize, &bundleCF)
            let bundleID = (bStatus == noErr ? (bundleCF?.takeRetainedValue() as String?) : nil) ?? ""

            let runningApp = runningByPID[pid]
            let procName = runningApp?.localizedName ?? ""
            let ppid = parentPID(for: pid)

            samples.append(
                AudioProcessActivitySample(
                    pid: pid,
                    parentPID: ppid,
                    bundleIdentifier: bundleID.isEmpty ? (runningApp?.bundleIdentifier ?? "") : bundleID,
                    processName: procName,
                    isRunningOutput: isOut != 0,
                    isRunningInput: isIn != 0
                )
            )
        }
        return samples
    }

    private static func parentPID(for pid: pid_t) -> Int32 {
        guard pid > 0 else { return 0 }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let res = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard res == size else { return 0 }
        return Int32(info.pbi_ppid)
    }

    private static func sampleVisibleWindows(
        runningAppsByPID: [Int32: NSRunningApplication]
    ) -> [VisibleWindowSample] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var result: [VisibleWindowSample] = []
        for (idx, info) in rawList.enumerated() {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            guard let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = pidNum.int32Value
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 200,
                  rect.height >= 150
            else {
                continue
            }
            let app = runningAppsByPID[pid]
            let ownerName = (info[kCGWindowOwnerName as String] as? String)
                ?? app?.localizedName
                ?? ""
            let title = (info[kCGWindowName as String] as? String) ?? ""
            result.append(
                VisibleWindowSample(
                    ownerPID: pid,
                    ownerName: ownerName,
                    bundleIdentifier: app?.bundleIdentifier ?? "",
                    windowTitle: title,
                    width: Int(rect.width.rounded()),
                    height: Int(rect.height.rounded()),
                    zOrder: idx
                )
            )
        }
        return result
    }

    /// Safely indexes `NSRunningApplication` instances by PID.
    /// `NSWorkspace.shared.runningApplications` can legitimately contain multiple entries
    /// with `processIdentifier == -1` (transitional/terminating/XPC apps) or transient
    /// duplicate PIDs; using `Dictionary(uniqueKeysWithValues:)` traps with `SIGTRAP`.
    static func indexRunningAppsByPID(_ apps: [NSRunningApplication]) -> [Int32: NSRunningApplication] {
        var result: [Int32: NSRunningApplication] = [:]
        result.reserveCapacity(apps.count)
        for app in apps {
            let pid = app.processIdentifier
            guard pid > 0 else { continue }
            if let existing = result[pid] {
                if !existing.isActive && app.isActive {
                    result[pid] = app
                } else if existing.activationPolicy != .regular && app.activationPolicy == .regular {
                    result[pid] = app
                }
            } else {
                result[pid] = app
            }
        }
        return result
    }

    public static func detectRunningApps() -> [DetectedMeetingApp] {
        let wsApps = NSWorkspace.shared.runningApplications
        let runningByPID = indexRunningAppsByPID(wsApps)
        let runningSamples = wsApps.compactMap { app -> RunningAppSample? in
            let pid = app.processIdentifier
            guard pid > 0 else { return nil }
            return RunningAppSample(
                pid: pid,
                bundleIdentifier: app.bundleIdentifier ?? "",
                localizedName: app.localizedName ?? "",
                isRegularApp: app.activationPolicy == .regular,
                isActive: app.isActive
            )
        }
        let audioProcs = sampleCoreAudioProcesses()
        let visibleWins = sampleVisibleWindows(runningAppsByPID: runningByPID)
        return resolveDetectedApps(
            audioProcesses: audioProcs,
            visibleWindows: visibleWins,
            runningApps: runningSamples
        )
    }

    public static func detectSelectableApps() -> [DetectedMeetingApp] {
        let wsApps = NSWorkspace.shared.runningApplications
        let runningByPID = indexRunningAppsByPID(wsApps)
        let runningSamples = wsApps.compactMap { app -> RunningAppSample? in
            let pid = app.processIdentifier
            guard pid > 0 else { return nil }
            return RunningAppSample(
                pid: pid,
                bundleIdentifier: app.bundleIdentifier ?? "",
                localizedName: app.localizedName ?? "",
                isRegularApp: app.activationPolicy == .regular,
                isActive: app.isActive
            )
        }
        let audioProcs = sampleCoreAudioProcesses()
        let visibleWins = sampleVisibleWindows(runningAppsByPID: runningByPID)
        let detected = resolveDetectedApps(
            audioProcesses: audioProcs,
            visibleWindows: visibleWins,
            runningApps: runningSamples
        )
        return resolveSelectableApps(detected: detected, visibleWindows: visibleWins)
    }

    public static func primaryRunningApp() -> DetectedMeetingApp? {
        detectRunningApps().first
    }
}

public struct AudioSourceState: Codable, Equatable, Sendable {
    public var activeSource: AudioSourceMode
    public var selectedInputDeviceUID: String?
    public var selectedInputDeviceName: String?
    public var selectedLoopbackDeviceUID: String?
    public var selectedLoopbackDeviceName: String?
    public var outputFormat: AudioOutputFormat
    public var bitrateBps: Int
    public var sampleRateHz: Double
    public var detectedMeetingApp: String?
    public var screenCaptureTargetMode: ScreenCaptureTargetMode
    public var autoResetScreenCaptureAfterRecording: Bool
    public var updatedAtISO8601: String

    private enum CodingKeys: String, CodingKey {
        case activeSource
        case selectedInputDeviceUID
        case selectedInputDeviceName
        case selectedLoopbackDeviceUID
        case selectedLoopbackDeviceName
        case outputFormat
        case bitrateBps
        case sampleRateHz
        case detectedMeetingApp
        case screenCaptureTargetMode
        case autoResetScreenCaptureAfterRecording
        case updatedAtISO8601
    }

    public init(
        activeSource: AudioSourceMode = .internalSystem,
        selectedInputDeviceUID: String? = nil,
        selectedInputDeviceName: String? = nil,
        selectedLoopbackDeviceUID: String? = nil,
        selectedLoopbackDeviceName: String? = nil,
        outputFormat: AudioOutputFormat = .m4a,
        bitrateBps: Int = AudioEncodingConfig.defaultBitrateBps,
        sampleRateHz: Double = AudioEncodingConfig.defaultSampleRateHz,
        detectedMeetingApp: String? = nil,
        screenCaptureTargetMode: ScreenCaptureTargetMode = .autoMeetingWindow,
        autoResetScreenCaptureAfterRecording: Bool = true,
        updatedAtISO8601: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.activeSource = activeSource
        self.selectedInputDeviceUID = selectedInputDeviceUID
        self.selectedInputDeviceName = selectedInputDeviceName
        self.selectedLoopbackDeviceUID = selectedLoopbackDeviceUID
        self.selectedLoopbackDeviceName = selectedLoopbackDeviceName
        self.outputFormat = outputFormat
        self.bitrateBps = min(max(bitrateBps, 24_000), 192_000)
        self.sampleRateHz = min(max(sampleRateHz, 16_000), 48_000)
        self.detectedMeetingApp = detectedMeetingApp
        self.screenCaptureTargetMode = screenCaptureTargetMode
        self.autoResetScreenCaptureAfterRecording = autoResetScreenCaptureAfterRecording
        self.updatedAtISO8601 = updatedAtISO8601
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.activeSource = try c.decodeIfPresent(AudioSourceMode.self, forKey: .activeSource) ?? .internalSystem
        self.selectedInputDeviceUID = try c.decodeIfPresent(String.self, forKey: .selectedInputDeviceUID)
        self.selectedInputDeviceName = try c.decodeIfPresent(String.self, forKey: .selectedInputDeviceName)
        self.selectedLoopbackDeviceUID = try c.decodeIfPresent(String.self, forKey: .selectedLoopbackDeviceUID)
        self.selectedLoopbackDeviceName = try c.decodeIfPresent(String.self, forKey: .selectedLoopbackDeviceName)
        self.outputFormat = try c.decodeIfPresent(AudioOutputFormat.self, forKey: .outputFormat) ?? .m4a
        let rawBitrate = try c.decodeIfPresent(Int.self, forKey: .bitrateBps) ?? AudioEncodingConfig.defaultBitrateBps
        self.bitrateBps = min(max(rawBitrate, 24_000), 192_000)
        let rawRate = try c.decodeIfPresent(Double.self, forKey: .sampleRateHz) ?? AudioEncodingConfig.defaultSampleRateHz
        self.sampleRateHz = min(max(rawRate, 16_000), 48_000)
        self.detectedMeetingApp = try c.decodeIfPresent(String.self, forKey: .detectedMeetingApp)
        self.screenCaptureTargetMode = try c.decodeIfPresent(ScreenCaptureTargetMode.self, forKey: .screenCaptureTargetMode) ?? .autoMeetingWindow
        self.autoResetScreenCaptureAfterRecording = try c.decodeIfPresent(Bool.self, forKey: .autoResetScreenCaptureAfterRecording) ?? true
        self.updatedAtISO8601 = try c.decodeIfPresent(String.self, forKey: .updatedAtISO8601) ?? ISO8601DateFormatter().string(from: Date())
    }

    public mutating func switchSource(_ mode: AudioSourceMode, now: Date = Date()) {
        self.activeSource = mode
        self.updatedAtISO8601 = ISO8601DateFormatter().string(from: now)
    }

    public mutating func selectInputDevice(_ device: AudioDeviceDescriptor?, now: Date = Date()) {
        self.selectedInputDeviceUID = device?.uid
        self.selectedInputDeviceName = device?.name
        self.updatedAtISO8601 = ISO8601DateFormatter().string(from: now)
    }

    public mutating func selectLoopbackDevice(_ device: AudioDeviceDescriptor?, now: Date = Date()) {
        self.selectedLoopbackDeviceUID = device?.uid
        self.selectedLoopbackDeviceName = device?.name
        self.updatedAtISO8601 = ISO8601DateFormatter().string(from: now)
    }

    /// Clears saved device selections that are no longer connected (e.g. disconnected Bluetooth headset)
    /// so recording automatically falls back to the active macOS default mic / ScreenCaptureKit.
    @discardableResult
    public mutating func pruneDisconnectedDevices(
        availableInputs: [AudioDeviceDescriptor],
        availableLoopbacks: [AudioDeviceDescriptor],
        now: Date = Date()
    ) -> (clearedInputName: String?, clearedLoopbackName: String?) {
        var clearedInput: String?
        var clearedLoopback: String?

        if let uid = selectedInputDeviceUID,
           !uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !availableInputs.contains(where: { $0.uid == uid }) {
            clearedInput = selectedInputDeviceName ?? uid
            selectedInputDeviceUID = nil
            selectedInputDeviceName = nil
            updatedAtISO8601 = ISO8601DateFormatter().string(from: now)
        }

        if let uid = selectedLoopbackDeviceUID,
           !uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !availableLoopbacks.contains(where: { $0.uid == uid }) {
            clearedLoopback = selectedLoopbackDeviceName ?? uid
            selectedLoopbackDeviceUID = nil
            selectedLoopbackDeviceName = nil
            updatedAtISO8601 = ISO8601DateFormatter().string(from: now)
        }

        return (clearedInput, clearedLoopback)
    }

    public func effectiveDeviceQuery(explicitQuery: String? = nil) -> String? {
        if let explicit = explicitQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        switch activeSource {
        case .internalSystem:
            return selectedLoopbackDeviceUID
        case .externalMic, .combined:
            return selectedInputDeviceUID
        }
    }

    public static func defaultStateFileURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return appSupport
            .appendingPathComponent("MeetingRecorderMac", isDirectory: true)
            .appendingPathComponent("audio-source-state.json", isDirectory: false)
    }

    public static func load(from url: URL) throws -> AudioSourceState {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        return try decoder.decode(AudioSourceState.self, from: data)
    }

    public func save(to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}

public enum RecordingOutputNaming {
    public static var defaultMeetingMinutesDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs
            .appendingPathComponent("MeetingRecorder", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    private static func makeHKTFormatter(format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Hong_Kong") ?? .current
        formatter.dateFormat = format
        return formatter
    }

    public static func hktYearMonthString(from date: Date = Date()) -> String {
        makeHKTFormatter(format: "yyyy-MM").string(from: date)
    }

    public static func hktIsoDateString(from date: Date = Date()) -> String {
        makeHKTFormatter(format: "yyyy-MM-dd").string(from: date)
    }

    public static func hktDateString(from date: Date = Date()) -> String {
        makeHKTFormatter(format: "yyyyMMdd").string(from: date)
    }

    public static func hktTimeString(from date: Date = Date()) -> String {
        makeHKTFormatter(format: "HHmm").string(from: date)
    }

    public static func hktColonTimeString(from date: Date = Date()) -> String {
        makeHKTFormatter(format: "HH:mm").string(from: date)
    }

    public static func archiveDirectory(
        rootDirectory: URL = defaultMeetingMinutesDirectory,
        date: Date = Date()
    ) -> URL {
        rootDirectory
            .appendingPathComponent(hktYearMonthString(from: date), isDirectory: true)
            .appendingPathComponent(hktIsoDateString(from: date), isDirectory: true)
    }

    public static func relativeArchivePreview(
        title: String,
        source: AudioSourceMode,
        format: AudioOutputFormat = .m4a,
        date: Date = Date()
    ) -> String {
        let ym = hktYearMonthString(from: date)
        let isoDate = hktIsoDateString(from: date)
        let ymd = hktDateString(from: date)
        let hm = hktTimeString(from: date)
        let safeTitle = sanitizeTitle(title)
        return "\(ym)/\(isoDate)/\(ymd)_\(hm)_\(safeTitle)_\(source.sourceTag).\(format.fileExtension)"
    }

    public static func sanitizeTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = trimmed.isEmpty ? "會議錄音" : trimmed
        let invalidChars = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let parts = fallback.components(separatedBy: invalidChars).filter { !$0.isEmpty }
        let joined = parts.joined(separator: "_")
        let collapsed = joined
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "__+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_.-"))
        return collapsed.isEmpty ? "會議錄音" : String(collapsed.prefix(80))
    }

    public static func makeOutputURL(
        directory: URL = defaultMeetingMinutesDirectory,
        title: String,
        source: AudioSourceMode,
        format: AudioOutputFormat = .m4a,
        date: Date = Date(),
        archiveByDate: Bool = true
    ) -> URL {
        let targetDir = archiveByDate
            ? archiveDirectory(rootDirectory: directory, date: date)
            : directory
        let ymd = hktDateString(from: date)
        let hm = hktTimeString(from: date)
        let safeTitle = sanitizeTitle(title)
        let baseName = "\(ymd)_\(hm)_\(safeTitle)_\(source.sourceTag)"
        let candidate = targetDir.appendingPathComponent("\(baseName).\(format.fileExtension)", isDirectory: false)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        var version = 2
        while true {
            let next = targetDir.appendingPathComponent("\(baseName)_v\(version).\(format.fileExtension)", isDirectory: false)
            if !FileManager.default.fileExists(atPath: next.path) {
                return next
            }
            version += 1
        }
    }
}

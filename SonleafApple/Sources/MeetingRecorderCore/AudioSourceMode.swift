import Foundation

public enum AudioSourceMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case externalMic
    case internalReplayKit

    public var id: String { rawValue }

    /// Machine-readable tag used in exported filenames (`external` / `internal`),
    /// shared across Sonleaf macOS, iOS, and watchOS recording metadata.
    public var sourceTag: String {
        switch self {
        case .externalMic:
            return "external"
        case .internalReplayKit:
            return "internal"
        }
    }

    /// Primary UI display label shown under **目前音源 (Active Audio Source)**.
    public var displayName: String {
        switch self {
        case .externalMic:
            return uiText("外面的聲音 (External Microphone)")
        case .internalReplayKit:
            return uiText("手機內部的聲音 (Internal Screen/App Audio)")
        }
    }

    public var shortLabel: String {
        switch self {
        case .externalMic:
            return uiText("外面的聲音")
        case .internalReplayKit:
            return uiText("手機內部的聲音")
        }
    }

    public var englishLabel: String {
        switch self {
        case .externalMic:
            return "External Microphone"
        case .internalReplayKit:
            return "Internal Audio (ReplayKit)"
        }
    }

    public var captureMechanismLabel: String {
        switch self {
        case .externalMic:
            return "AVAudioSession + AVAudioRecorder (48 kbps AAC)"
        case .internalReplayKit:
            return "ReplayKit Broadcast Extension (48 kbps AAC)"
        }
    }

    public var systemImageName: String {
        switch self {
        case .externalMic:
            return "mic.fill"
        case .internalReplayKit:
            return "iphone.gen3.radiowaves.left.and.right"
        }
    }

    public var restrictionHint: String {
        switch self {
        case .externalMic:
            return uiText("錄製現場環境與外放語音；若來電或接聽 PSTN 電話，iOS 系統會中斷麥克風錄音。")
        case .internalReplayKit:
            return uiText("透過 ReplayKit 螢幕廣播擷取支援 App 內部音訊；iOS 不允許第三方錄製傳統電話通話音訊，部分 VoIP 通話模式（CallKit）亦可能被系統靜音。")
        }
    }
}

public enum SupportedMeetingApp: String, CaseIterable, Codable, Sendable, Identifiable {
    case teams = "Teams"
    case zoom = "Zoom"
    case wechat = "WeChat"
    case tencentMeeting = "Tencent Meeting"
    case other = "Other"

    public var id: String { rawValue }

    public var localizedLabel: String {
        switch self {
        case .teams: return "Microsoft Teams"
        case .zoom: return "Zoom"
        case .wechat: return uiText("WeChat (微信)")
        case .tencentMeeting: return uiText("騰訊會議 (VooV / Tencent Meeting)")
        case .other: return uiText("一般會議 / 其他")
        }
    }
}

public enum RecordingNaming {
    /// Hong Kong Timezone (`Asia/Hong_Kong`) used across the pipeline (`YYYYMMDD`).
    public static let hktTimeZone = TimeZone(identifier: "Asia/Hong_Kong") ?? TimeZone(secondsFromGMT: 8 * 3600)!

    private static func makeHKTFormatter(format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = hktTimeZone
        formatter.dateFormat = format
        return formatter
    }

    public static func hktYearMonth(for date: Date = Date()) -> String {
        makeHKTFormatter(format: "yyyy-MM").string(from: date)
    }

    public static func hktIsoDate(for date: Date = Date()) -> String {
        makeHKTFormatter(format: "yyyy-MM-dd").string(from: date)
    }

    public static func hktDatePrefix(for date: Date = Date()) -> String {
        makeHKTFormatter(format: "yyyyMMdd").string(from: date)
    }

    public static func hktTimeHHMM(for date: Date = Date()) -> String {
        makeHKTFormatter(format: "HHmm").string(from: date)
    }

    public static func hktColonTime(for date: Date = Date()) -> String {
        makeHKTFormatter(format: "HH:mm").string(from: date)
    }

    public static func hktTimestampSuffix(for date: Date = Date()) -> String {
        makeHKTFormatter(format: "HHmmss").string(from: date)
    }

    public static func hktArchiveSubpath(for date: Date = Date()) -> String {
        "\(hktYearMonth(for: date))/\(hktIsoDate(for: date))"
    }

    /// Infers `YYYY-MM/YYYY-MM-DD` archive subfolder from a leading `YYYYMMDD_` filename prefix,
    /// falling back to `fallbackDate` in Asia/Hong_Kong timezone.
    public static func inferArchiveSubpath(from fileName: String, fallbackDate: Date = Date()) -> String {
        let chars = Array(fileName)
        if chars.count >= 9, chars[8] == "_" || chars[8] == "-" {
            let prefix = String(chars[0..<8])
            if prefix.allSatisfy(\.isNumber) {
                let y = String(chars[0..<4])
                let m = String(chars[4..<6])
                let d = String(chars[6..<8])
                if let monthInt = Int(m), (1...12).contains(monthInt),
                   let dayInt = Int(d), (1...31).contains(dayInt) {
                    return "\(y)-\(m)/\(y)-\(m)-\(d)"
                }
            }
        }
        return hktArchiveSubpath(for: fallbackDate)
    }

    /// Sanitizes user-supplied meeting title for safe cross-platform Drive/Obsidian filenames.
    public static func sanitizeTitle(_ rawTitle: String, fallback: String = "iPhone_Meeting") -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return fallback
        }
        let forbidden = CharacterSet(charactersIn: "/\\:?*\"<>|\n\r\t")
        let replaced = trimmed
            .components(separatedBy: forbidden)
            .joined(separator: "_")
            .replacingOccurrences(of: " ", with: "_")
        let collapsed = replaced.replacingOccurrences(of: "_+", with: "_", options: .regularExpression)
        let final = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        return final.isEmpty ? fallback : String(final.prefix(80))
    }

    /// Builds canonical Drive-ready filename: `YYYYMMDD_HHmm_<Title>[_<App>]_<sourceTag>.m4a`
    public static func makeRecordingFileName(
        title: String,
        meetingApp: SupportedMeetingApp? = nil,
        sourceMode: AudioSourceMode,
        date: Date = Date(),
        fileExtension: String = "m4a"
    ) -> String {
        let datePrefix = hktDatePrefix(for: date)
        let timePrefix = hktTimeHHMM(for: date)
        let cleanTitle = sanitizeTitle(title)
        let appPart: String
        if let app = meetingApp, app != .other {
            appPart = "_" + sanitizeTitle(app.rawValue)
        } else {
            appPart = ""
        }
        return "\(datePrefix)_\(timePrefix)_\(cleanTitle)\(appPart)_\(sourceMode.sourceTag).\(fileExtension)"
    }
}

import MeetingRecorderCore
import Foundation

// MARK: - Errors

public enum AppStoreError: Error, LocalizedError, Equatable, Sendable {
    case invalidInput(String)
    case insecureBaseURL(String)
    case missingCredentials(String)
    case authenticationFailed(provider: String, statusCode: Int, message: String)
    case rateLimited(provider: String, retryAfterSeconds: Int?, message: String)
    case providerUnavailable(provider: String, message: String)
    case providerBadResponse(provider: String, message: String)
    case inputTooLarge(limitBytes: Int, actualBytes: Int, message: String)
    case keychainError(status: Int32, message: String)
    case storagePermissionDenied(String)
    case emailDeliveryFailed(String)
    case destinationDeliveryFailed(destination: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let message):
            return message
        case .insecureBaseURL(let message):
            return message
        case .missingCredentials(let message):
            return message
        case .authenticationFailed(let provider, let statusCode, let message):
            return uiText("{0} 驗證失敗 (HTTP {1})：{2}", provider, statusCode, message)
        case .rateLimited(let provider, let retryAfter, let message):
            if let retryAfter {
                return uiText("{0} 已達請求上限（建議 {1} 秒後重試）：{2}", provider, retryAfter, message)
            }
            return uiText("{0} 已達請求上限：{1}", provider, message)
        case .providerUnavailable(let provider, let message):
            return uiText("{0} 服務暫時無法連線：{1}", provider, message)
        case .providerBadResponse(let provider, let message):
            return uiText("{0} 回應格式異常：{1}", provider, message)
        case .inputTooLarge(let limitBytes, let actualBytes, let message):
            return uiText("{0}（上限 {1} 位元組，實際 {2} 位元組）", message, limitBytes, actualBytes)
        case .keychainError(let status, let message):
            return uiText("鑰匙圈存取錯誤 (OSStatus {0})：{1}", status, message)
        case .storagePermissionDenied(let message):
            return uiText("無法存取指定的儲存資料夾：{0}", message)
        case .emailDeliveryFailed(let message):
            return uiText("電子郵件傳送失敗：{0}", message)
        case .destinationDeliveryFailed(let destination, let message):
            return uiText("{0} 傳送失敗：{1}", destination, message)
        }
    }
}

// MARK: - URL Security Validator

public enum URLSecurityValidator {
    private static let loopbackHosts: Set<String> = [
        "localhost",
        "127.0.0.1",
        "::1",
        "[::1]"
    ]

    public static func validateHTTPSOrLoopback(_ urlString: String) throws -> URL {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              let url = components.url
        else {
            throw AppStoreError.insecureBaseURL(uiText("無效的伺服器網址：{0}", urlString))
        }

        if scheme == "https" {
            return url
        }

        if scheme == "http" && loopbackHosts.contains(host) {
            return url
        }

        throw AppStoreError.insecureBaseURL(
            uiText("基於安全規範，遠端伺服器必須使用 HTTPS 加密連線（僅允許本機測試網址使用 HTTP）：{0}", urlString)
        )
    }
}

// MARK: - Secret Redactor

public enum SecretRedactor {
    private static let headerPatterns: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            (#"(?i)(Authorization\s*:\s*Bearer\s+)[^\s,;]+"#, "$1[REDACTED]"),
            (#"(?i)(Bearer\s+)[A-Za-z0-9._\-+/=]{8,}"#, "$1[REDACTED]"),
            (#"(?i)(x-goog-api-key\s*:\s*)[^\s,;]+"#, "$1[REDACTED]"),
            (#"(?i)([?&](?:key|api_key|token|access_token)=)[^&\s]+"#, "$1[REDACTED]"),
            (#"\b(?:sk-[A-Za-z0-9_-]{8,}|AIza[A-Za-z0-9_-]{12,}|AQ\.[A-Za-z0-9_.-]{8,}|ntn_[A-Za-z0-9_-]{8,}|secret_[A-Za-z0-9_-]{8,}|gsk_[A-Za-z0-9_-]{8,}|re_[A-Za-z0-9_-]{8,}|SG\.[A-Za-z0-9_.-]{8,}|ya29\.[A-Za-z0-9_.-]{8,})\b"#, "[REDACTED]")
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, template)
        }
    }()

    public static func redact(_ text: String, knownSecrets: [String] = []) -> String {
        var result = text
        let uniqueSecrets = Set(
            knownSecrets
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 4 }
        ).sorted { $0.count > $1.count }

        for secret in uniqueSecrets {
            result = result.replacingOccurrences(of: secret, with: "[REDACTED]")
        }

        for (regex, template) in headerPatterns {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: template)
        }
        return result
    }

    public static func mask(_ secret: String) -> String {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 6 else {
            return "••••"
        }
        return "••••" + String(trimmed.suffix(4))
    }
}

// MARK: - Written Traditional Chinese Normalizer

public enum TraditionalChineseNormalizer {
    private static let cantoneseRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[我佢你]哋|嘅|咗|唔|啲|咁|嘢|喺|嚟|冇|咩|佢|點解|邊個|而家|邊度|嗰個|呢個|講緊|睇吓|(?:唔|就|都|真|定|仲|重|點|目標|問題)係|係(?:咪|咁|度|唔係|咩|啦|呀|喎|囉)"#
    )

    private static let simplifiedTokens: [String] = [
        "会议", "纪要", "记录", "决定", "行动", "项目", "风险", "问题",
        "总结", "讨论", "确认", "负责", "音频", "视频", "软件", "硬件",
        "数据", "链接", "文件", "我们", "他们", "你们", "这个", "那个",
        "没有", "已经", "后续", "进行", "计划", "时间", "详见", "谢谢",
        "联系", "检查", "邮件", "账号", "设置", "转录", "设备", "备份",
        "与", "为", "这", "会", "议", "说", "请", "对", "关", "开",
        "发", "现", "实", "体", "国", "来", "点", "题", "项", "计",
        "标", "签", "录", "总", "结", "论", "责", "优", "线", "处",
        "无", "给", "将", "区", "广", "详", "谢", "检", "邮", "账",
        "设", "转", "备", "简", "见"
    ]

    private static let cantoneseReplacements: [(String, String)] = [
        ("我哋", "我們"),
        ("佢哋", "他們"),
        ("你哋", "你們"),
        ("係唔係", "是不是"),
        ("唔係", "不是"),
        ("唔會", "不會"),
        ("唔知", "不知"),
        ("唔好", "不要"),
        ("唔使", "不用"),
        ("唔洗", "不用"),
        ("唔得", "不行"),
        ("唔該", "謝謝"),
        ("唔同", "不同"),
        ("唔", "不"),
        ("係咪", "是不是"),
        ("係咁", "是這樣"),
        ("係度", "在這裡"),
        ("係啦", "是的"),
        ("係呀", "是的"),
        ("係喎", "是的"),
        ("係囉", "是的"),
        ("定係", "還是"),
        ("仲係", "仍是"),
        ("重係", "仍是"),
        ("重點係", "重點是"),
        ("焦點係", "焦點是"),
        ("要點係", "要點是"),
        ("優點係", "優點是"),
        ("缺點係", "缺點是"),
        ("觀點係", "觀點是"),
        ("特點係", "特點是"),
        ("亮點係", "亮點是"),
        ("痛點係", "痛點是"),
        ("起點係", "起點是"),
        ("終點係", "終點是"),
        ("盲點係", "盲點是"),
        ("難點係", "難點是"),
        ("論點係", "論點是"),
        ("點樣係", "怎樣是"),
        ("點係", "怎麼是"),
        ("目標係", "目標是"),
        ("問題係", "問題是"),
        ("就係", "就是"),
        ("都係", "都是"),
        ("真係", "真是"),
        ("講緊", "正在說明"),
        ("嘅", "的"),
        ("咗", "了"),
        ("一啲", "一些"),
        ("多啲", "多一些"),
        ("快啲", "快一點"),
        ("好啲", "好一點"),
        ("啲", "些"),
        ("咁樣", "這樣"),
        ("咁", "這麼"),
        ("嘢", "東西"),
        ("喺度", "在這裡"),
        ("喺邊", "在哪裡"),
        ("喺", "在"),
        ("嚟緊", "接下來"),
        ("過嚟", "過來"),
        ("返嚟", "回來"),
        ("嚟", "來"),
        ("有冇", "有沒有"),
        ("冇", "沒有"),
        ("點解", "為什麼"),
        ("邊個", "誰"),
        ("邊度", "哪裡"),
        ("而家", "現在"),
        ("嗰個", "那個"),
        ("呢個", "這個"),
        ("睇吓", "看一下"),
        ("睇下", "看一下"),
        ("佢", "他"),
        ("咩", "什麼")
    ]

    private static let simplifiedPhraseReplacements: [(String, String)] = [
        ("会议纪要", "會議紀要"),
        ("会议", "會議"),
        ("纪要", "紀要"),
        ("记录", "記錄"),
        ("决定", "決定"),
        ("行动", "行動"),
        ("项目", "項目"),
        ("风险", "風險"),
        ("问题", "問題"),
        ("总结", "總結"),
        ("讨论", "討論"),
        ("确认", "確認"),
        ("负责", "負責"),
        ("音频", "音訊"),
        ("视频", "視訊"),
        ("软件", "軟體"),
        ("硬件", "硬體"),
        ("数据", "資料"),
        ("链接", "連結"),
        ("文件", "檔案"),
        ("我们", "我們"),
        ("他们", "他們"),
        ("你们", "你們"),
        ("这个", "這個"),
        ("那个", "那個"),
        ("这些", "這些"),
        ("没有", "沒有"),
        ("已经", "已經"),
        ("后续", "後續"),
        ("进行", "進行"),
        ("通过", "通過"),
        ("计划", "計畫"),
        ("时间", "時間"),
        ("详见", "詳見"),
        ("谢谢", "謝謝"),
        ("检查", "檢查"),
        ("邮件", "郵件"),
        ("账号", "帳號"),
        ("设置", "設定"),
        ("转录", "轉錄"),
        ("设备", "設備"),
        ("备份", "備份"),
        ("简体", "簡體"),
        ("繁体", "繁體"),
        ("关系", "關係"),
        ("系数", "係數"),
        ("系统", "系統"),
        ("体系", "體系"),
        ("联系", "聯繫")
    ]

    private static let simplifiedCharReplacements: [(String, String)] = [
        ("与", "與"),
        ("为", "為"),
        ("这", "這"),
        ("会", "會"),
        ("议", "議"),
        ("说", "說"),
        ("请", "請"),
        ("对", "對"),
        ("关", "關"),
        ("开", "開"),
        ("发", "發"),
        ("现", "現"),
        ("实", "實"),
        ("体", "體"),
        ("国", "國"),
        ("来", "來"),
        ("点", "點"),
        ("题", "題"),
        ("项", "項"),
        ("计", "計"),
        ("标", "標"),
        ("签", "簽"),
        ("录", "錄"),
        ("总", "總"),
        ("结", "結"),
        ("论", "論"),
        ("责", "責"),
        ("优", "優"),
        ("线", "線"),
        ("处", "處"),
        ("无", "無"),
        ("给", "給"),
        ("将", "將"),
        ("区", "區"),
        ("广", "廣"),
        ("详", "詳"),
        ("谢", "謝"),
        ("检", "檢"),
        ("邮", "郵"),
        ("账", "帳"),
        ("设", "設"),
        ("转", "轉"),
        ("备", "備"),
        ("简", "簡"),
        ("见", "見")
    ]

    public static func containsColloquialCantonese(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let regex = cantoneseRegex else {
            return false
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.firstMatch(in: trimmed, options: [], range: range) != nil
    }

    public static func containsSimplifiedChinese(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        for token in simplifiedTokens where trimmed.contains(token) {
            return true
        }
        return false
    }

    private static let replacements = cantoneseReplacements + simplifiedPhraseReplacements + simplifiedCharReplacements

    public static func normalize(_ text: String) -> String {
        guard !text.isEmpty else { return text }

        // Only Han text is replaced. ASCII URLs, email, times and IDs already
        // pass through unchanged. Never rescan the document per timestamp.
        var present = Set(text)
        var working = text
        for (source, target) in replacements {
            guard let first = source.first, present.contains(first), working.contains(source) else { continue }
            working = working.replacingOccurrences(of: source, with: target)
            // Preserve the ordered rules, including matches created by an earlier substitution.
            present.formUnion(target)
        }
        return working
    }
}

// MARK: - Canonical Transcript & Minutes Models (Schema v1.0)

public struct TranscriptTurn: Codable, Equatable, Sendable {
    public var start: String
    public var end: String?
    public var speaker: String?
    public var text: String

    public init(start: String, end: String? = nil, speaker: String? = nil, text: String) {
        self.start = start
        self.end = end
        self.speaker = speaker
        self.text = text
    }
}

public struct TranscriptResult: Codable, Equatable, Sendable {
    public var providerUsed: String
    public var modelUsed: String
    public var language: String
    public var onDevice: Bool
    public var durationSeconds: Double
    public var turns: [TranscriptTurn]
    public var text: String

    public init(
        providerUsed: String,
        modelUsed: String,
        language: String,
        onDevice: Bool,
        durationSeconds: Double,
        turns: [TranscriptTurn],
        text: String
    ) {
        self.providerUsed = providerUsed
        self.modelUsed = modelUsed
        self.language = language
        self.onDevice = onDevice
        self.durationSeconds = durationSeconds
        self.turns = turns
        self.text = text
    }
}

public struct MinutesMetadata: Codable, Equatable, Sendable {
    public var title: String
    public var date: String
    public var time: String?
    public var duration: String?
    public var language: String
    public var attendees: [String]
    public var sourceFile: String
    public var sourceFormat: String
    public var generatedAt: String

    public init(
        title: String,
        date: String,
        time: String? = nil,
        duration: String? = nil,
        language: String = "zh-TW",
        attendees: [String] = [],
        sourceFile: String,
        sourceFormat: String = "m4a",
        generatedAt: String
    ) {
        self.title = title
        self.date = date
        self.time = time
        self.duration = duration
        self.language = language
        self.attendees = attendees
        self.sourceFile = sourceFile
        self.sourceFormat = sourceFormat
        self.generatedAt = generatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.date = try container.decodeIfPresent(String.self, forKey: .date) ?? ""
        self.time = try container.decodeIfPresent(String.self, forKey: .time)
        self.duration = try container.decodeIfPresent(String.self, forKey: .duration)
        self.language = try container.decodeIfPresent(String.self, forKey: .language) ?? "zh-TW"
        self.attendees = try container.decodeIfPresent([String].self, forKey: .attendees) ?? []
        self.sourceFile = try container.decodeIfPresent(String.self, forKey: .sourceFile) ?? ""
        self.sourceFormat = try container.decodeIfPresent(String.self, forKey: .sourceFormat) ?? "m4a"
        self.generatedAt = try container.decodeIfPresent(String.self, forKey: .generatedAt) ?? ""
    }
}

public struct MinutesTopic: Codable, Equatable, Sendable {
    public var title: String
    public var summary: String
    public var keyPoints: [String]
    public var speakers: [String]

    public init(
        title: String,
        summary: String,
        keyPoints: [String] = [],
        speakers: [String] = []
    ) {
        self.title = title
        self.summary = summary
        self.keyPoints = keyPoints
        self.speakers = speakers
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.keyPoints = try container.decodeIfPresent([String].self, forKey: .keyPoints) ?? []
        self.speakers = try container.decodeIfPresent([String].self, forKey: .speakers) ?? []
    }
}

public struct MinutesDecision: Codable, Equatable, Sendable {
    public var id: String
    public var decision: String
    public var owner: String?
    public var rationale: String?

    public init(
        id: String,
        decision: String,
        owner: String? = nil,
        rationale: String? = nil
    ) {
        self.id = id
        self.decision = decision
        self.owner = owner
        self.rationale = rationale
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.decision = try container.decodeIfPresent(String.self, forKey: .decision) ?? ""
        self.owner = try container.decodeIfPresent(String.self, forKey: .owner)
        self.rationale = try container.decodeIfPresent(String.self, forKey: .rationale)
    }
}

public struct MinutesActionItem: Codable, Equatable, Sendable {
    public var id: String
    public var task: String
    public var owner: String
    public var dueDate: String?
    public var priority: String
    public var status: String
    public var context: String?

    public init(
        id: String,
        task: String,
        owner: String,
        dueDate: String? = nil,
        priority: String = "medium",
        status: String = "open",
        context: String? = nil
    ) {
        self.id = id
        self.task = task
        self.owner = owner
        self.dueDate = dueDate
        self.priority = priority
        self.status = status
        self.context = context
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.task = try container.decodeIfPresent(String.self, forKey: .task) ?? ""
        self.owner = try container.decodeIfPresent(String.self, forKey: .owner) ?? "Unassigned"
        self.dueDate = try container.decodeIfPresent(String.self, forKey: .dueDate)
        self.priority = try container.decodeIfPresent(String.self, forKey: .priority) ?? "medium"
        self.status = try container.decodeIfPresent(String.self, forKey: .status) ?? "open"
        self.context = try container.decodeIfPresent(String.self, forKey: .context)
    }
}

public struct MinutesOpenQuestion: Codable, Equatable, Sendable {
    public var question: String
    public var owner: String?
    public var impact: String?

    public init(
        question: String,
        owner: String? = nil,
        impact: String? = nil
    ) {
        self.question = question
        self.owner = owner
        self.impact = impact
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.question = try container.decodeIfPresent(String.self, forKey: .question) ?? ""
        self.owner = try container.decodeIfPresent(String.self, forKey: .owner)
        self.impact = try container.decodeIfPresent(String.self, forKey: .impact)
    }
}

public struct MinutesRisk: Codable, Equatable, Sendable {
    public var risk: String
    public var severity: String
    public var mitigation: String?

    public init(
        risk: String,
        severity: String = "medium",
        mitigation: String? = nil
    ) {
        self.risk = risk
        self.severity = severity
        self.mitigation = mitigation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.risk = try container.decodeIfPresent(String.self, forKey: .risk) ?? ""
        self.severity = try container.decodeIfPresent(String.self, forKey: .severity) ?? "medium"
        self.mitigation = try container.decodeIfPresent(String.self, forKey: .mitigation)
    }
}

public struct VisualSlideHighlight: Codable, Equatable, Sendable {
    public var timestamp: String
    public var frameFile: String
    public var slideTitle: String
    public var visualContent: String
    public var keyFiguresOrText: [String]
    public var speakerContext: String?

    public init(
        timestamp: String = "00:00:00",
        frameFile: String = "",
        slideTitle: String,
        visualContent: String,
        keyFiguresOrText: [String] = [],
        speakerContext: String? = nil
    ) {
        self.timestamp = timestamp
        self.frameFile = frameFile
        self.slideTitle = slideTitle
        self.visualContent = visualContent
        self.keyFiguresOrText = keyFiguresOrText
        self.speakerContext = speakerContext
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.timestamp = try container.decodeIfPresent(String.self, forKey: .timestamp) ?? "00:00:00"
        self.frameFile = try container.decodeIfPresent(String.self, forKey: .frameFile) ?? ""
        self.slideTitle = try container.decodeIfPresent(String.self, forKey: .slideTitle) ?? ""
        self.visualContent = try container.decodeIfPresent(String.self, forKey: .visualContent) ?? ""
        self.keyFiguresOrText = try container.decodeIfPresent([String].self, forKey: .keyFiguresOrText) ?? []
        self.speakerContext = try container.decodeIfPresent(String.self, forKey: .speakerContext)
    }
}

public struct VisualPresentationBrief: Codable, Equatable, Sendable {
    public var capturedSlidesCount: Int
    public var analyzedSlidesCount: Int
    public var captureTarget: String
    public var screenVideoPath: String?
    public var screenVideoUrl: String?
    public var providerUsed: String
    public var modelUsed: String
    public var overview: String
    public var slideHighlights: [VisualSlideHighlight]
    public var screenOnlyDetails: [String]
    public var visualActionImplications: [String]
    public var warning: String?

    public init(
        capturedSlidesCount: Int = 0,
        analyzedSlidesCount: Int = 0,
        captureTarget: String = "會議視窗",
        screenVideoPath: String? = nil,
        screenVideoUrl: String? = nil,
        providerUsed: String = "none",
        modelUsed: String = "none",
        overview: String,
        slideHighlights: [VisualSlideHighlight] = [],
        screenOnlyDetails: [String] = [],
        visualActionImplications: [String] = [],
        warning: String? = nil
    ) {
        self.capturedSlidesCount = capturedSlidesCount
        self.analyzedSlidesCount = analyzedSlidesCount
        self.captureTarget = captureTarget
        self.screenVideoPath = screenVideoPath
        self.screenVideoUrl = screenVideoUrl
        self.providerUsed = providerUsed
        self.modelUsed = modelUsed
        self.overview = overview
        self.slideHighlights = slideHighlights
        self.screenOnlyDetails = screenOnlyDetails
        self.visualActionImplications = visualActionImplications
        self.warning = warning
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.capturedSlidesCount = try container.decodeIfPresent(Int.self, forKey: .capturedSlidesCount) ?? 0
        self.analyzedSlidesCount = try container.decodeIfPresent(Int.self, forKey: .analyzedSlidesCount) ?? 0
        self.captureTarget = try container.decodeIfPresent(String.self, forKey: .captureTarget) ?? "會議視窗"
        self.screenVideoPath = try container.decodeIfPresent(String.self, forKey: .screenVideoPath)
        self.screenVideoUrl = try container.decodeIfPresent(String.self, forKey: .screenVideoUrl)
        self.providerUsed = try container.decodeIfPresent(String.self, forKey: .providerUsed) ?? "none"
        self.modelUsed = try container.decodeIfPresent(String.self, forKey: .modelUsed) ?? "none"
        self.overview = try container.decodeIfPresent(String.self, forKey: .overview) ?? ""
        self.slideHighlights = try container.decodeIfPresent([VisualSlideHighlight].self, forKey: .slideHighlights) ?? []
        self.screenOnlyDetails = try container.decodeIfPresent([String].self, forKey: .screenOnlyDetails) ?? []
        self.visualActionImplications = try container.decodeIfPresent([String].self, forKey: .visualActionImplications) ?? []
        self.warning = try container.decodeIfPresent(String.self, forKey: .warning)
    }

    public func normalizedForWrittenTraditionalChinese() -> VisualPresentationBrief {
        var copy = self
        copy.captureTarget = TraditionalChineseNormalizer.normalize(captureTarget)
        copy.overview = TraditionalChineseNormalizer.normalize(overview)
        copy.slideHighlights = slideHighlights.map { h in
            VisualSlideHighlight(
                timestamp: h.timestamp,
                frameFile: h.frameFile,
                slideTitle: TraditionalChineseNormalizer.normalize(h.slideTitle),
                visualContent: TraditionalChineseNormalizer.normalize(h.visualContent),
                keyFiguresOrText: h.keyFiguresOrText.map { TraditionalChineseNormalizer.normalize($0) },
                speakerContext: h.speakerContext.map { TraditionalChineseNormalizer.normalize($0) }
            )
        }
        copy.screenOnlyDetails = screenOnlyDetails.map { TraditionalChineseNormalizer.normalize($0) }
        copy.visualActionImplications = visualActionImplications.map { TraditionalChineseNormalizer.normalize($0) }
        return copy
    }
}

public struct MeetingMinutesDocument: Codable, Equatable, Sendable {
    public var schemaVersion: String
    public var metadata: MinutesMetadata
    public var executiveSummary: String
    public var topics: [MinutesTopic]
    public var decisions: [MinutesDecision]
    public var actionItems: [MinutesActionItem]
    public var openQuestions: [MinutesOpenQuestion]
    public var risks: [MinutesRisk]
    public var nextSteps: [String]
    public var memoryAnchors: [String]
    public var visualBrief: VisualPresentationBrief?

    public init(
        schemaVersion: String = "1.0",
        metadata: MinutesMetadata,
        executiveSummary: String,
        topics: [MinutesTopic] = [],
        decisions: [MinutesDecision] = [],
        actionItems: [MinutesActionItem] = [],
        openQuestions: [MinutesOpenQuestion] = [],
        risks: [MinutesRisk] = [],
        nextSteps: [String] = [],
        memoryAnchors: [String] = [],
        visualBrief: VisualPresentationBrief? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.metadata = metadata
        self.executiveSummary = executiveSummary
        self.topics = topics
        self.decisions = decisions
        self.actionItems = actionItems
        self.openQuestions = openQuestions
        self.risks = risks
        self.nextSteps = nextSteps
        self.memoryAnchors = memoryAnchors
        self.visualBrief = visualBrief
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(String.self, forKey: .schemaVersion) ?? "1.0"
        self.metadata = try container.decode(MinutesMetadata.self, forKey: .metadata)
        self.executiveSummary = try container.decodeIfPresent(String.self, forKey: .executiveSummary) ?? ""
        self.topics = try container.decodeIfPresent([MinutesTopic].self, forKey: .topics) ?? []
        self.decisions = try container.decodeIfPresent([MinutesDecision].self, forKey: .decisions) ?? []
        self.actionItems = try container.decodeIfPresent([MinutesActionItem].self, forKey: .actionItems) ?? []
        self.openQuestions = try container.decodeIfPresent([MinutesOpenQuestion].self, forKey: .openQuestions) ?? []
        self.risks = try container.decodeIfPresent([MinutesRisk].self, forKey: .risks) ?? []
        self.nextSteps = try container.decodeIfPresent([String].self, forKey: .nextSteps) ?? []
        self.memoryAnchors = try container.decodeIfPresent([String].self, forKey: .memoryAnchors) ?? []
        self.visualBrief = try container.decodeIfPresent(VisualPresentationBrief.self, forKey: .visualBrief)
    }

    public func normalizedForWrittenTraditionalChinese() -> MeetingMinutesDocument {
        var copy = self
        copy.metadata.title = TraditionalChineseNormalizer.normalize(metadata.title)
        copy.executiveSummary = TraditionalChineseNormalizer.normalize(executiveSummary)
        copy.topics = topics.map { topic in
            MinutesTopic(
                title: TraditionalChineseNormalizer.normalize(topic.title),
                summary: TraditionalChineseNormalizer.normalize(topic.summary),
                keyPoints: topic.keyPoints.map { TraditionalChineseNormalizer.normalize($0) },
                speakers: topic.speakers.map { TraditionalChineseNormalizer.normalize($0) }
            )
        }
        copy.decisions = decisions.map { decision in
            MinutesDecision(
                id: decision.id,
                decision: TraditionalChineseNormalizer.normalize(decision.decision),
                owner: decision.owner.map { TraditionalChineseNormalizer.normalize($0) },
                rationale: decision.rationale.map { TraditionalChineseNormalizer.normalize($0) }
            )
        }
        copy.actionItems = actionItems.map { item in
            MinutesActionItem(
                id: item.id,
                task: TraditionalChineseNormalizer.normalize(item.task),
                owner: TraditionalChineseNormalizer.normalize(item.owner),
                dueDate: item.dueDate,
                priority: item.priority,
                status: item.status,
                context: item.context.map { TraditionalChineseNormalizer.normalize($0) }
            )
        }
        copy.openQuestions = openQuestions.map { q in
            MinutesOpenQuestion(
                question: TraditionalChineseNormalizer.normalize(q.question),
                owner: q.owner.map { TraditionalChineseNormalizer.normalize($0) },
                impact: q.impact.map { TraditionalChineseNormalizer.normalize($0) }
            )
        }
        copy.risks = risks.map { r in
            MinutesRisk(
                risk: TraditionalChineseNormalizer.normalize(r.risk),
                severity: r.severity,
                mitigation: r.mitigation.map { TraditionalChineseNormalizer.normalize($0) }
            )
        }
        copy.nextSteps = nextSteps.map { TraditionalChineseNormalizer.normalize($0) }
        copy.memoryAnchors = memoryAnchors.map { TraditionalChineseNormalizer.normalize($0) }
        copy.visualBrief = visualBrief?.normalizedForWrittenTraditionalChinese()
        return copy
    }
}

// MARK: - Follow-up Partitioning & Written Traditional Chinese Markdown Renderer

public struct FollowUpPartition: Equatable, Sendable {
    public struct ReminderGroup: Equatable, Sendable {
        public let owner: String
        public let isUnassigned: Bool
        public let actionItems: [MinutesActionItem]
        public let openQuestions: [MinutesOpenQuestion]
    }

    public let myFollowUps: [MinutesActionItem]
    public let othersFollowUps: [MinutesActionItem]
    public let myOpenQuestions: [MinutesOpenQuestion]
    public let othersOpenQuestions: [MinutesOpenQuestion]
    public let followUpStatus: String
    public let nextFollowUpDate: String?
    public let groupedOthers: [ReminderGroup]
}

public enum MinutesMarkdownRenderer {
    public static let defaultOwnerAliases = ["我", "本人"]
    public static let unassignedOwnerLabel = "待確認負責人"
    private static let isoDateRegex = try? NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}$"#)

    public static func isValidISODate(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty,
              let regex = isoDateRegex
        else {
            return false
        }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return regex.firstMatch(in: value, options: [], range: range) != nil
    }

    public static func isUnassignedOwner(_ owner: String?) -> Bool {
        let trimmed = (owner ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lowered = trimmed.lowercased()
        return ["unassigned", "unknown", "none", "n/a", "tbd", "未指派", "待定", "待確認負責人"].contains(lowered)
    }

    public static func isSelfOwner(_ owner: String?, aliases: [String] = defaultOwnerAliases) -> Bool {
        guard let raw = owner?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let normalized = raw.lowercased()
        let effectiveAliases = (aliases.isEmpty ? defaultOwnerAliases : aliases)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        for alias in effectiveAliases {
            if normalized == alias {
                return true
            }
            if alias.range(of: #"^[a-z0-9\s._-]+$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                let escaped = NSRegularExpression.escapedPattern(for: alias)
                if normalized.range(of: "(?:^|[\\s(/、，,])\(escaped)(?:$|[\\s)/、，,])", options: [.regularExpression, .caseInsensitive]) != nil {
                    return true
                }
            }
        }
        return false
    }

    public static func partitionFollowUps(
        minutes: MeetingMinutesDocument,
        ownerAliases: [String] = defaultOwnerAliases,
        unassignedLabel: String = unassignedOwnerLabel
    ) -> FollowUpPartition {
        var myActions: [MinutesActionItem] = []
        var othersActions: [MinutesActionItem] = []

        for item in minutes.actionItems {
            let trimmedOwner = item.owner.trimmingCharacters(in: .whitespacesAndNewlines)
            if isSelfOwner(trimmedOwner, aliases: ownerAliases) {
                myActions.append(item)
            } else {
                var normalizedItem = item
                normalizedItem.owner = isUnassignedOwner(trimmedOwner) ? unassignedLabel : trimmedOwner
                othersActions.append(normalizedItem)
            }
        }

        let priorityRank: (String) -> Int = { value in
            switch value.lowercased() {
            case "high": return 0
            case "low": return 2
            default: return 1
            }
        }
        let sortActions: ([MinutesActionItem]) -> [MinutesActionItem] = { list in
            list.sorted { lhs, rhs in
                let lhsDone = lhs.status.lowercased() == "done" ? 1 : 0
                let rhsDone = rhs.status.lowercased() == "done" ? 1 : 0
                if lhsDone != rhsDone { return lhsDone < rhsDone }
                let prioDiff = priorityRank(lhs.priority) - priorityRank(rhs.priority)
                if prioDiff != 0 { return prioDiff < 0 }
                let lhsDate = isValidISODate(lhs.dueDate) ? (lhs.dueDate ?? "9999-99-99") : "9999-99-99"
                let rhsDate = isValidISODate(rhs.dueDate) ? (rhs.dueDate ?? "9999-99-99") : "9999-99-99"
                return lhsDate < rhsDate
            }
        }

        myActions = sortActions(myActions)
        othersActions = sortActions(othersActions)

        var myQuestions: [MinutesOpenQuestion] = []
        var othersQuestions: [MinutesOpenQuestion] = []
        for q in minutes.openQuestions {
            let trimmedOwner = (q.owner ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedOwner.isEmpty || isUnassignedOwner(trimmedOwner) {
                continue
            }
            if isSelfOwner(trimmedOwner, aliases: ownerAliases) {
                myQuestions.append(q)
            } else {
                othersQuestions.append(q)
            }
        }

        let openMyCount = myActions.filter { $0.status.lowercased() != "done" }.count + myQuestions.count
        let openOthersCount = othersActions.filter { $0.status.lowercased() != "done" }.count + othersQuestions.count

        let statusLabel: String
        if openMyCount > 0 && openOthersCount > 0 {
            statusLabel = "雙方待辦"
        } else if openMyCount > 0 {
            statusLabel = "待我跟進"
        } else if openOthersCount > 0 {
            statusLabel = "待追他人"
        } else {
            statusLabel = "純紀錄／已結清"
        }

        let dueDates = minutes.actionItems
            .filter { $0.status.lowercased() != "done" && isValidISODate($0.dueDate) }
            .compactMap(\.dueDate)
            .sorted()
        let nextDate = dueDates.first

        var groupOrder: [String] = []
        var groupActions: [String: [MinutesActionItem]] = [:]
        var groupQuestions: [String: [MinutesOpenQuestion]] = [:]
        var unassignedActions: [MinutesActionItem] = []

        for item in othersActions {
            if item.owner == unassignedLabel {
                unassignedActions.append(item)
                continue
            }
            if groupActions[item.owner] == nil && groupQuestions[item.owner] == nil {
                groupOrder.append(item.owner)
            }
            groupActions[item.owner, default: []].append(item)
        }
        for q in othersQuestions {
            let owner = (q.owner ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !owner.isEmpty else { continue }
            if groupActions[owner] == nil && groupQuestions[owner] == nil {
                groupOrder.append(owner)
            }
            groupQuestions[owner, default: []].append(q)
        }

        var groups = groupOrder.map { owner in
            FollowUpPartition.ReminderGroup(
                owner: owner,
                isUnassigned: false,
                actionItems: groupActions[owner] ?? [],
                openQuestions: groupQuestions[owner] ?? []
            )
        }
        if !unassignedActions.isEmpty {
            groups.append(
                FollowUpPartition.ReminderGroup(
                    owner: unassignedLabel,
                    isUnassigned: true,
                    actionItems: unassignedActions,
                    openQuestions: []
                )
            )
        }

        return FollowUpPartition(
            myFollowUps: myActions,
            othersFollowUps: othersActions,
            myOpenQuestions: myQuestions,
            othersOpenQuestions: othersQuestions,
            followUpStatus: statusLabel,
            nextFollowUpDate: nextDate,
            groupedOthers: groups
        )
    }

    public static func buildMemoryRecallCues(minutes: MeetingMinutesDocument) -> [String] {
        var cues: [String] = []
        var seen: Set<String> = []

        func addCue(_ raw: String) {
            let cleaned = TraditionalChineseNormalizer.normalize(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            let key = cleaned.lowercased()
            if seen.insert(key).inserted {
                cues.append(cleaned)
            }
        }

        for anchor in minutes.memoryAnchors {
            addCue(anchor)
        }
        if cues.count < 3 {
            for d in minutes.decisions.prefix(2) where !d.decision.isEmpty {
                addCue("決議：\(d.decision)")
            }
        }
        if cues.count < 4 {
            for t in minutes.topics.prefix(2) {
                let speakers = t.speakers.isEmpty ? "" : "（\(t.speakers.joined(separator: "、"))）"
                let leadPoint = t.keyPoints.first ?? t.summary
                if !t.title.isEmpty && !leadPoint.isEmpty {
                    addCue("\(t.title)\(speakers)：\(leadPoint)")
                }
            }
        }
        if cues.count < 5 {
            let topRisk = minutes.risks.first { $0.severity.lowercased() == "high" } ?? minutes.risks.first
            if let risk = topRisk, !risk.risk.isEmpty {
                addCue("注意風險：\(risk.risk)")
            }
            if let q = minutes.openQuestions.first, !q.question.isEmpty {
                addCue("待確認：\(q.question)")
            }
        }

        return Array(cues.prefix(6))
    }

    public static func resolveMeetingSourceLabel(
        meetingApp: String = "",
        sourceTag: String = "",
        isTranscriptRun: Bool = false
    ) -> String {
        let app = meetingApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if app.contains("teams") { return "Microsoft Teams" }
        if app.contains("zoom") { return "Zoom" }
        if app.contains("wechat") || app.contains("微信") { return "WeChat" }
        if app.contains("tencent") || app.contains("voov") || app.contains("騰訊") || app.contains("腾讯") {
            return "Tencent Meeting"
        }
        if isTranscriptRun { return "逐字稿匯入" }
        let tag = sourceTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if tag == "external" { return "現場／麥克風" }
        return "其他錄音"
    }

    public static func translatePriority(_ value: String) -> String {
        switch value.lowercased() {
        case "high": return "高"
        case "low": return "低"
        default: return "中"
        }
    }

    public static func translateStatus(_ value: String) -> String {
        switch value.lowercased() {
        case "done": return "已完成"
        case "in_progress": return "進行中"
        default: return "待處理"
        }
    }

    public static func translateSeverity(_ value: String) -> String {
        switch value.lowercased() {
        case "high": return "高"
        case "low": return "低"
        default: return "中"
        }
    }

    public static func formatActionDetailsSuffix(_ item: MinutesActionItem) -> String {
        let due = (item.dueDate?.isEmpty == false) ? item.dueDate! : "未定"
        let prio = translatePriority(item.priority)
        let status = translateStatus(item.status)
        var parts = ["期限：\(due)", "優先級：\(prio)"]
        if status != "待處理" {
            parts.append("狀態：\(status)")
        }
        if let context = item.context?.trimmingCharacters(in: .whitespacesAndNewlines), !context.isEmpty {
            parts.append("備註：\(TraditionalChineseNormalizer.normalize(context))")
        }
        return "（\(parts.joined(separator: "｜"))）"
    }

    public static func formatEnglishPriority(_ value: String) -> String {
        switch value.lowercased() {
        case "high": return "High"
        case "low": return "Low"
        default: return "Medium"
        }
    }

    public static func formatEnglishStatus(_ value: String) -> String {
        switch value.lowercased() {
        case "done": return "Done"
        case "in_progress": return "In Progress"
        default: return "Open"
        }
    }

    public static func formatEnglishSeverity(_ value: String) -> String {
        switch value.lowercased() {
        case "high": return "High"
        case "low": return "Low"
        default: return "Medium"
        }
    }

    public static func formatEnglishActionDetailsSuffix(_ item: MinutesActionItem) -> String {
        let due = (item.dueDate?.isEmpty == false) ? item.dueDate! : "TBD"
        let prio = formatEnglishPriority(item.priority)
        let status = formatEnglishStatus(item.status)
        var parts = ["Due: \(due)", "Priority: \(prio)"]
        if status != "Open" {
            parts.append("Status: \(status)")
        }
        if let context = item.context?.trimmingCharacters(in: .whitespacesAndNewlines), !context.isEmpty {
            parts.append("Note: \(context)")
        }
        return " (\(parts.joined(separator: " | ")))"
    }

    public static func resolveEnglishMeetingSourceLabel(
        meetingApp: String = "",
        sourceTag: String = "",
        isTranscriptRun: Bool = false
    ) -> String {
        let app = meetingApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if app.contains("teams") { return "Microsoft Teams" }
        if app.contains("zoom") { return "Zoom" }
        if app.contains("wechat") || app.contains("微信") { return "WeChat" }
        if app.contains("tencent") || app.contains("voov") || app.contains("騰訊") || app.contains("腾讯") {
            return "Tencent Meeting"
        }
        if isTranscriptRun { return "Transcript Import" }
        let tag = sourceTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if tag == "external" { return "In-Person / Microphone" }
        return "Audio Recording"
    }

    public static func buildEnglishMemoryRecallCues(minutes: MeetingMinutesDocument) -> [String] {
        var cues: [String] = []
        var seen: Set<String> = []

        func addCue(_ raw: String) {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            let key = cleaned.lowercased()
            if seen.insert(key).inserted {
                cues.append(cleaned)
            }
        }

        for anchor in minutes.memoryAnchors {
            addCue(anchor)
        }
        if cues.count < 3 {
            for d in minutes.decisions.prefix(2) where !d.decision.isEmpty {
                addCue("Decision: \(d.decision)")
            }
        }
        if cues.count < 4 {
            for t in minutes.topics.prefix(2) {
                let speakers = t.speakers.isEmpty ? "" : " (\(t.speakers.joined(separator: ", ")))"
                let leadPoint = t.keyPoints.first ?? t.summary
                if !t.title.isEmpty && !leadPoint.isEmpty {
                    addCue("\(t.title)\(speakers): \(leadPoint)")
                }
            }
        }
        if cues.count < 5 {
            let topRisk = minutes.risks.first { $0.severity.lowercased() == "high" } ?? minutes.risks.first
            if let risk = topRisk, !risk.risk.isEmpty {
                addCue("Risk: \(risk.risk)")
            }
            if let q = minutes.openQuestions.first, !q.question.isEmpty {
                addCue("Open Question: \(q.question)")
            }
        }

        return Array(cues.prefix(6))
    }

    public static func renderWrittenChinese(
        minutes: MeetingMinutesDocument,
        englishMinutes: MeetingMinutesDocument? = nil,
        driveLink: String? = nil,
        obsidianPath: String? = nil,
        meetingApp: String = "",
        sourceTag: String = "",
        ownerAliases: [String] = defaultOwnerAliases
    ) -> String {
        let normalizedMinutes = minutes.normalizedForWrittenTraditionalChinese()
        let meta = normalizedMinutes.metadata
        let title = meta.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "會議紀要" : meta.title
        let date = meta.date.isEmpty ? currentHKTDateString() : meta.date
        let attendees = meta.attendees.isEmpty ? "未指定" : meta.attendees.joined(separator: "、")
        let followUps = partitionFollowUps(minutes: normalizedMinutes, ownerAliases: ownerAliases)
        let recallCues = buildMemoryRecallCues(minutes: normalizedMinutes)
        let sourceLabel = resolveMeetingSourceLabel(meetingApp: meetingApp, sourceTag: sourceTag)

        let audioReference: String
        if let driveLink = driveLink?.trimmingCharacters(in: .whitespacesAndNewlines), !driveLink.isEmpty {
            audioReference = driveLink
        } else if !meta.sourceFile.isEmpty {
            audioReference = meta.sourceFile
        } else {
            audioReference = "（僅保留連結參考）"
        }

        var lines: [String] = [
            "# \(title)",
            "",
            "- **會議日期：** \(date)"
        ]
        if let time = meta.time?.trimmingCharacters(in: .whitespacesAndNewlines), !time.isEmpty {
            lines.append("- **會議時間：** \(time)（香港時間 HKT）")
        }
        if let duration = meta.duration?.trimmingCharacters(in: .whitespacesAndNewlines), !duration.isEmpty {
            lines.append("- **會議時長：** \(duration)")
        }
        lines.append("- **跟進狀態：** \(followUps.followUpStatus)")
        if let nextDate = followUps.nextFollowUpDate {
            lines.append("- **下次追蹤日：** \(nextDate)")
        }
        lines.append("- **會議軟體／來源：** \(sourceLabel)")
        lines.append("- **與會人員：** \(attendees)")
        lines.append("- **錄音檔位置（僅保留連結）：** \(audioReference)")
        if let obsidianPath = obsidianPath?.trimmingCharacters(in: .whitespacesAndNewlines), !obsidianPath.isEmpty {
            lines.append("- **Obsidian 逐字稿：** \(obsidianPath)")
        }

        lines.append("")
        lines.append("## 💬 會議核心摘要與討論重點")
        lines.append("")
        let exec = normalizedMinutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append(exec.isEmpty ? "（無摘要內容）" : exec)
        lines.append("")
        lines.append("### 重要決議")
        lines.append("")
        if normalizedMinutes.decisions.isEmpty {
            lines.append("無記錄重要決議。")
        } else {
            for decision in normalizedMinutes.decisions {
                let rationale = decision.rationale.flatMap { r in
                    let trimmed = r.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : "（依據：\(trimmed)）"
                } ?? ""
                let idLabel = decision.id.isEmpty ? "DEC" : decision.id
                lines.append("- **\(idLabel)：** \(decision.decision)\(rationale)")
            }
        }

        lines.append("")
        lines.append("### 討論議題與發言重點")
        lines.append("")
        if normalizedMinutes.topics.isEmpty {
            lines.append("無記錄討論議題。")
            lines.append("")
        } else {
            for topic in normalizedMinutes.topics {
                let speakersPart = topic.speakers.isEmpty ? "" : "（發言：\(topic.speakers.joined(separator: "、"))）"
                let topicTitle = topic.title.isEmpty ? "討論項目" : topic.title
                lines.append("#### \(topicTitle)\(speakersPart)")
                lines.append("")
                if !topic.summary.isEmpty {
                    lines.append(topic.summary)
                    lines.append("")
                }
                if !topic.keyPoints.isEmpty {
                    for kp in topic.keyPoints where !kp.isEmpty {
                        lines.append("- \(kp)")
                    }
                    lines.append("")
                }
            }
        }

        lines.append("## ✅ 我的待辦事項（Follow-up）")
        lines.append("")
        if followUps.myFollowUps.isEmpty && followUps.myOpenQuestions.isEmpty {
            lines.append("本次會議無直接指派給本人的待辦事項。")
        } else {
            for item in followUps.myFollowUps {
                let box = item.status.lowercased() == "done" ? "[x]" : "[ ]"
                let idLabel = item.id.isEmpty ? "ACT" : item.id
                lines.append("- \(box) **\(idLabel)：** \(item.task)\(formatActionDetailsSuffix(item))")
            }
            for q in followUps.myOpenQuestions {
                let impact = q.impact.flatMap { i in
                    let trimmed = i.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : "（影響：\(trimmed)）"
                } ?? ""
                lines.append("- [ ] **【待本人回覆確認】** \(q.question)\(impact)")
            }
        }
        lines.append("")

        lines.append("## 🔔 提醒他人待辦事項（需追蹤進度清單）")
        lines.append("")
        if followUps.groupedOthers.isEmpty {
            lines.append("本次會議無需提醒或追蹤進度的他人待辦事項。")
        } else {
            for group in followUps.groupedOthers {
                if group.isUnassigned {
                    lines.append("### ❓ \(group.owner)（需確認接手人選）")
                } else {
                    lines.append("### 👤 \(group.owner)")
                }
                lines.append("")
                for item in group.actionItems {
                    let box = item.status.lowercased() == "done" ? "[x]" : "[ ]"
                    let tag = group.isUnassigned ? "【待確認負責人】" : "【提醒 \(group.owner)】"
                    let idPrefix = item.id.isEmpty ? "" : "[\(item.id)] "
                    lines.append("- \(box) **\(tag)** \(idPrefix)\(item.task)\(formatActionDetailsSuffix(item))")
                }
                for q in group.openQuestions {
                    let impact = q.impact.flatMap { i in
                        let trimmed = i.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? nil : "（影響：\(trimmed)）"
                    } ?? ""
                    lines.append("- [ ] **【待 \(group.owner) 回覆】** \(q.question)\(impact)")
                }
                lines.append("")
            }
        }

        lines.append("## 🧠 快速記憶回顧與下一步")
        lines.append("")
        if recallCues.isEmpty {
            lines.append("無額外記憶線索。")
        } else {
            for cue in recallCues {
                lines.append("- \(cue)")
            }
        }
        lines.append("")

        if !normalizedMinutes.risks.isEmpty {
            lines.append("### 風險與阻礙")
            lines.append("")
            for risk in normalizedMinutes.risks {
                let sev = translateSeverity(risk.severity)
                let mitigation = risk.mitigation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? risk.mitigation!
                    : "待評估"
                lines.append("- \(risk.risk)（嚴重程度：\(sev)｜緩解措施：\(mitigation)）")
            }
            lines.append("")
        }

        if !normalizedMinutes.nextSteps.isEmpty {
            lines.append("### 下一步")
            lines.append("")
            for (idx, step) in normalizedMinutes.nextSteps.enumerated() {
                lines.append("\(idx + 1). \(step)")
            }
            lines.append("")
        }

        if let enMinutes = englishMinutes {
            let enFollowUps = partitionFollowUps(
                minutes: enMinutes,
                ownerAliases: ownerAliases,
                unassignedLabel: "Owner TBD"
            )
            let enRecallCues = buildEnglishMemoryRecallCues(minutes: enMinutes)
            let enSourceLabel = resolveEnglishMeetingSourceLabel(meetingApp: meetingApp, sourceTag: sourceTag)
            let enAttendees = enMinutes.metadata.attendees.isEmpty
                ? "Not specified"
                : enMinutes.metadata.attendees.joined(separator: ", ")

            lines.append("---")
            lines.append("")
            lines.append("# 🇬🇧 English Meeting Brief")
            lines.append("")
            lines.append("- **Date:** \(enMinutes.metadata.date.isEmpty ? date : enMinutes.metadata.date)")
            if let time = meta.time?.trimmingCharacters(in: .whitespacesAndNewlines), !time.isEmpty {
                lines.append("- **Time:** \(time) (HKT)")
            }
            lines.append("- **Source:** \(enSourceLabel)")
            lines.append("- **Attendees:** \(enAttendees)")
            lines.append("")
            lines.append("## 💬 Executive Summary & Discussion")
            lines.append("")
            let enExec = enMinutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(enExec.isEmpty ? "(No executive summary recorded)" : enExec)
            lines.append("")
            lines.append("### Key Decisions")
            lines.append("")
            if enMinutes.decisions.isEmpty {
                lines.append("No key decisions recorded.")
            } else {
                for decision in enMinutes.decisions {
                    let rationale = decision.rationale.flatMap { r in
                        let trimmed = r.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? nil : " (Rationale: \(trimmed))"
                    } ?? ""
                    let idLabel = decision.id.isEmpty ? "DEC" : decision.id
                    lines.append("- **\(idLabel):** \(decision.decision)\(rationale)")
                }
            }
            lines.append("")
            lines.append("### Topics & Discussion Highlights")
            lines.append("")
            if enMinutes.topics.isEmpty {
                lines.append("No discussion topics recorded.")
                lines.append("")
            } else {
                for topic in enMinutes.topics {
                    let speakersPart = topic.speakers.isEmpty ? "" : " (Speakers: \(topic.speakers.joined(separator: ", ")))"
                    lines.append("#### \(topic.title.isEmpty ? "Discussion Topic" : topic.title)\(speakersPart)")
                    lines.append("")
                    if !topic.summary.isEmpty {
                        lines.append(topic.summary)
                        lines.append("")
                    }
                    if !topic.keyPoints.isEmpty {
                        for kp in topic.keyPoints where !kp.isEmpty {
                            lines.append("- \(kp)")
                        }
                        lines.append("")
                    }
                }
            }

            lines.append("## ✅ My Follow-ups")
            lines.append("")
            if enFollowUps.myFollowUps.isEmpty && enFollowUps.myOpenQuestions.isEmpty {
                lines.append("No action items directly assigned to me in this meeting.")
            } else {
                for item in enFollowUps.myFollowUps {
                    let box = item.status.lowercased() == "done" ? "[x]" : "[ ]"
                    let idLabel = item.id.isEmpty ? "ACT" : item.id
                    lines.append("- \(box) **\(idLabel):** \(item.task)\(formatEnglishActionDetailsSuffix(item))")
                }
                for q in enFollowUps.myOpenQuestions {
                    let impact = q.impact.flatMap { i in
                        let trimmed = i.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? nil : " (Impact: \(trimmed))"
                    } ?? ""
                    lines.append("- [ ] **[Response Needed from Me]** \(q.question)\(impact)")
                }
            }
            lines.append("")

            lines.append("## 🔔 Follow-ups for Others (To Remind / Chase)")
            lines.append("")
            if enFollowUps.groupedOthers.isEmpty {
                lines.append("No external follow-ups requiring reminders or tracking.")
            } else {
                for group in enFollowUps.groupedOthers {
                    lines.append(group.isUnassigned ? "### ❓ \(group.owner) (Confirm assignee)" : "### 👤 \(group.owner)")
                    lines.append("")
                    for item in group.actionItems {
                        let box = item.status.lowercased() == "done" ? "[x]" : "[ ]"
                        let tag = group.isUnassigned ? "[Owner TBD]" : "[Remind \(group.owner)]"
                        let idPrefix = item.id.isEmpty ? "" : "[\(item.id)] "
                        lines.append("- \(box) **\(tag)** \(idPrefix)\(item.task)\(formatEnglishActionDetailsSuffix(item))")
                    }
                    for q in group.openQuestions {
                        let impact = q.impact.flatMap { i in
                            let trimmed = i.trimmingCharacters(in: .whitespacesAndNewlines)
                            return trimmed.isEmpty ? nil : " (Impact: \(trimmed))"
                        } ?? ""
                        lines.append("- [ ] **[Awaiting \(group.owner)]** \(q.question)\(impact)")
                    }
                    lines.append("")
                }
            }

            lines.append("## 🧠 Memory Recall Cues & Next Steps")
            lines.append("")
            if enRecallCues.isEmpty {
                lines.append("No additional recall cues.")
            } else {
                for cue in enRecallCues {
                    lines.append("- \(cue)")
                }
            }
            lines.append("")

            if !enMinutes.nextSteps.isEmpty {
                lines.append("### Next Steps")
                lines.append("")
                for (idx, step) in enMinutes.nextSteps.enumerated() {
                    lines.append("\(idx + 1). \(step)")
                }
                lines.append("")
            }
        }

        if let vb = normalizedMinutes.visualBrief {
            lines.append("## 🖥️ 對方展示畫面分析 Brief")
            lines.append("")
            lines.append("- **擷取目標：** \(vb.captureTarget)")
            lines.append("- **關鍵畫面數：** 共擷取 \(vb.capturedSlidesCount) 張（已分析 \(vb.analyzedSlidesCount) 張）")
            if let videoRef = vb.screenVideoUrl ?? vb.screenVideoPath, !videoRef.isEmpty {
                lines.append("- **錄屏影片位置（僅保留連結）：** \(videoRef)")
            }
            lines.append("")
            if !vb.overview.isEmpty {
                lines.append(vb.overview)
                lines.append("")
            }
            if !vb.screenOnlyDetails.isEmpty {
                lines.append("### 👀 畫面上有但口頭未詳述的關鍵細節")
                lines.append("")
                for detail in vb.screenOnlyDetails where !detail.isEmpty {
                    lines.append("- \(detail)")
                }
                lines.append("")
            }
            if !vb.slideHighlights.isEmpty {
                lines.append("### 分頁／時段畫面重點")
                lines.append("")
                for slide in vb.slideHighlights {
                    let ts = slide.timestamp.isEmpty ? "" : "[\(slide.timestamp)] "
                    lines.append("- **\(ts)\(slide.slideTitle)：** \(slide.visualContent)")
                    if !slide.keyFiguresOrText.isEmpty {
                        lines.append("  - 關鍵數據／文字：\(slide.keyFiguresOrText.joined(separator: "；"))")
                    }
                    if let ctx = slide.speakerContext, !ctx.isEmpty {
                        lines.append("  - 口頭說明對照：\(ctx)")
                    }
                }
                lines.append("")
            }
            if !vb.visualActionImplications.isEmpty {
                lines.append("### 由展示畫面延伸的後續確認建議")
                lines.append("")
                for item in vb.visualActionImplications where !item.isEmpty {
                    lines.append("- \(item)")
                }
                lines.append("")
            }
        }

        return lines.joined(separator: "\n")
    }

    public static func renderVisualBriefMarkdown(
        brief: VisualPresentationBrief,
        title: String,
        date: String,
        time: String? = nil
    ) -> String {
        let vb = brief.normalizedForWrittenTraditionalChinese()
        let cleanTitle = TraditionalChineseNormalizer.normalize(title).trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = cleanTitle.isEmpty ? "會議錄音" : cleanTitle
        let timeSuffix = (time?.isEmpty == false) ? " \(time!)（HKT）" : ""
        let videoRef = vb.screenVideoUrl ?? vb.screenVideoPath ?? "（僅保留換頁截圖，無錄屏影片檔）"

        var lines: [String] = [
            "# \(displayTitle) — 對方展示畫面分析 Brief",
            "",
            "- **會議日期：** \(date)\(timeSuffix)",
            "- **擷取目標：** \(vb.captureTarget)",
            "- **關鍵畫面數：** 共擷取 \(vb.capturedSlidesCount) 張（已分析 \(vb.analyzedSlidesCount) 張）",
            "- **錄屏影片位置（僅保留連結）：** \(videoRef)",
            ""
        ]
        if let warn = vb.warning, !warn.isEmpty {
            lines.append("> [!warning] 畫面分析提醒：\(warn)")
            lines.append("")
        }
        lines.append("## 展示畫面總覽")
        lines.append("")
        lines.append(vb.overview.isEmpty ? "（無總覽內容）" : vb.overview)
        lines.append("")
        if !vb.screenOnlyDetails.isEmpty {
            lines.append("## 畫面上有但口頭未詳述的關鍵細節")
            lines.append("")
            for detail in vb.screenOnlyDetails where !detail.isEmpty {
                lines.append("- \(detail)")
            }
            lines.append("")
        }
        lines.append("## 分頁／時段畫面重點")
        lines.append("")
        if vb.slideHighlights.isEmpty {
            lines.append("無分頁畫面紀錄。")
            lines.append("")
        } else {
            for slide in vb.slideHighlights {
                let ts = slide.timestamp.isEmpty ? "" : "[\(slide.timestamp)] "
                lines.append("### \(ts)\(slide.slideTitle)")
                lines.append("")
                if !slide.visualContent.isEmpty {
                    lines.append(slide.visualContent)
                    lines.append("")
                }
                if !slide.keyFiguresOrText.isEmpty {
                    lines.append("- **畫面關鍵數據／文字：** \(slide.keyFiguresOrText.joined(separator: "；"))")
                }
                if let ctx = slide.speakerContext, !ctx.isEmpty {
                    lines.append("- **當時口頭說明對照：** \(ctx)")
                }
                if !slide.frameFile.isEmpty {
                    lines.append("- **對應截圖檔：** `\(slide.frameFile)`")
                }
                lines.append("")
            }
        }
        if !vb.visualActionImplications.isEmpty {
            lines.append("## 由展示畫面延伸的後續確認與行動建議")
            lines.append("")
            for (idx, item) in vb.visualActionImplications.enumerated() where !item.isEmpty {
                lines.append("\(idx + 1). \(item)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func currentHKTDateString() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }
}

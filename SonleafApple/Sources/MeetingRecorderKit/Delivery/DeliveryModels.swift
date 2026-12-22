import MeetingRecorderCore
import Foundation

// MARK: - Destination Kinds & Status

public enum DeliveryDestinationKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case email
    case googleDrive
    case obsidian
    case notion
    case webhook

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .email:
            return uiText("電子郵件")
        case .googleDrive:
            return "Google Drive"
        case .obsidian:
            return uiText("Obsidian / Markdown 資料夾")
        case .notion:
            return "Notion"
        case .webhook:
            return uiText("Webhook 自動化整合")
        }
    }
}

public enum DeliveryStatus: String, Codable, Equatable, Sendable {
    case succeeded
    case failed
    case skipped
    case composePrepared

    public var displayName: String {
        switch self {
        case .succeeded:
            return uiText("已傳送")
        case .failed:
            return uiText("傳送失敗")
        case .skipped:
            return uiText("已略過")
        case .composePrepared:
            return uiText("已開啟郵件草稿")
        }
    }
}

// MARK: - Email Configuration

public enum EmailDeliveryMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    case directSMTP
    case transactionalAPI
    case systemMailCompose

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .directSMTP:
            return uiText("SMTP 帳號寄信（Gmail / iCloud / Outlook / 自訂）")
        case .transactionalAPI:
            return uiText("HTTPS 郵件服務 API（Resend / SendGrid）")
        case .systemMailCompose:
            return uiText("系統「郵件」App 草稿一鍵寄出")
        }
    }
}

public enum SMTPProviderPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case gmail
    case icloud
    case outlook
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .gmail:   return uiText("Gmail（應用程式密碼）")
        case .icloud:  return uiText("iCloud 郵件（專屬密碼）")
        case .outlook: return "Outlook / Microsoft 365"
        case .custom:  return uiText("自訂 SMTP 伺服器")
        }
    }

    public var defaultHost: String {
        switch self {
        case .gmail:   return "smtp.gmail.com"
        case .icloud:  return "smtp.mail.me.com"
        case .outlook: return "smtp.office365.com"
        case .custom:  return ""
        }
    }

    public var defaultPort: Int {
        switch self {
        case .gmail:   return 587
        case .icloud:  return 587
        case .outlook: return 587
        case .custom:  return 587
        }
    }

    public var defaultUseTLS: Bool {
        true
    }
}

public enum EmailAPIProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case resend
    case sendgrid

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .resend:   return "Resend"
        case .sendgrid: return "SendGrid"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .resend:   return "https://api.resend.com"
        case .sendgrid: return "https://api.sendgrid.com/v3"
        }
    }
}

public enum EmailRecapLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case chinese
    case english
    case bilingual

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .chinese:
            return uiText("中文 Recap（書面繁體中文）")
        case .english:
            return uiText("English Recap（英文商務紀要）")
        case .bilingual:
            return uiText("雙語 Recap（中文 ＋ English）")
        }
    }

    public var shortLabel: String {
        switch self {
        case .chinese:
            return uiText("中文 Recap")
        case .english:
            return "English Recap"
        case .bilingual:
            return uiText("雙語 (中/英)")
        }
    }

    public var attachmentSuffix: String {
        switch self {
        case .chinese:
            return "會議紀要"
        case .english:
            return "Meeting_Recap_EN"
        case .bilingual:
            return "Meeting_Recap_Bilingual"
        }
    }

    public var defaultSubjectTemplate: String {
        switch self {
        case .chinese:
            return EmailDeliveryConfig.defaultSubjectTemplate
        case .english:
            return "Meeting Recap: {{title}} ({{date}})"
        case .bilingual:
            return "會議紀要 Recap / Meeting Recap：{{title}} ({{date}})"
        }
    }
}

public struct EmailDeliveryConfig: Codable, Equatable, Sendable {
    public static let defaultSubjectTemplate = "會議紀要：{{title}} ({{date}})"

    public var enabled: Bool
    public var method: EmailDeliveryMethod
    public var senderName: String
    public var senderEmail: String
    public var recipientEmails: [String]
    public var ccEmails: [String]
    public var smtpHost: String
    public var smtpPort: Int
    public var smtpUsername: String
    public var smtpUseTLS: Bool
    public var smtpPreset: SMTPProviderPreset
    public var transactionalProvider: EmailAPIProvider
    public var transactionalBaseURL: String
    public var attachMarkdownFile: Bool
    public var subjectTemplate: String
    public var recapLanguage: EmailRecapLanguage

    public init(
        enabled: Bool = false,
        method: EmailDeliveryMethod = .systemMailCompose,
        senderName: String = "",
        senderEmail: String = "",
        recipientEmails: [String] = [],
        ccEmails: [String] = [],
        smtpHost: String = SMTPProviderPreset.gmail.defaultHost,
        smtpPort: Int = SMTPProviderPreset.gmail.defaultPort,
        smtpUsername: String = "",
        smtpUseTLS: Bool = true,
        smtpPreset: SMTPProviderPreset = .gmail,
        transactionalProvider: EmailAPIProvider = .resend,
        transactionalBaseURL: String = EmailAPIProvider.resend.defaultBaseURL,
        attachMarkdownFile: Bool = true,
        subjectTemplate: String = EmailDeliveryConfig.defaultSubjectTemplate,
        recapLanguage: EmailRecapLanguage = .chinese
    ) {
        self.enabled = enabled
        self.method = method
        self.senderName = senderName
        self.senderEmail = senderEmail
        self.recipientEmails = recipientEmails
        self.ccEmails = ccEmails
        self.smtpHost = smtpHost
        self.smtpPort = smtpPort
        self.smtpUsername = smtpUsername
        self.smtpUseTLS = smtpUseTLS
        self.smtpPreset = smtpPreset
        self.transactionalProvider = transactionalProvider
        self.transactionalBaseURL = transactionalBaseURL
        self.attachMarkdownFile = attachMarkdownFile
        self.subjectTemplate = subjectTemplate
        self.recapLanguage = recapLanguage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.method = try container.decodeIfPresent(EmailDeliveryMethod.self, forKey: .method) ?? .systemMailCompose
        self.senderName = try container.decodeIfPresent(String.self, forKey: .senderName) ?? ""
        self.senderEmail = try container.decodeIfPresent(String.self, forKey: .senderEmail) ?? ""
        self.recipientEmails = try container.decodeIfPresent([String].self, forKey: .recipientEmails) ?? []
        self.ccEmails = try container.decodeIfPresent([String].self, forKey: .ccEmails) ?? []
        self.smtpHost = try container.decodeIfPresent(String.self, forKey: .smtpHost) ?? SMTPProviderPreset.gmail.defaultHost
        self.smtpPort = try container.decodeIfPresent(Int.self, forKey: .smtpPort) ?? SMTPProviderPreset.gmail.defaultPort
        self.smtpUsername = try container.decodeIfPresent(String.self, forKey: .smtpUsername) ?? ""
        self.smtpUseTLS = try container.decodeIfPresent(Bool.self, forKey: .smtpUseTLS) ?? true
        self.smtpPreset = try container.decodeIfPresent(SMTPProviderPreset.self, forKey: .smtpPreset) ?? .gmail
        self.transactionalProvider = try container.decodeIfPresent(EmailAPIProvider.self, forKey: .transactionalProvider) ?? .resend
        self.transactionalBaseURL = try container.decodeIfPresent(String.self, forKey: .transactionalBaseURL) ?? EmailAPIProvider.resend.defaultBaseURL
        self.attachMarkdownFile = try container.decodeIfPresent(Bool.self, forKey: .attachMarkdownFile) ?? true
        self.subjectTemplate = try container.decodeIfPresent(String.self, forKey: .subjectTemplate) ?? EmailDeliveryConfig.defaultSubjectTemplate
        self.recapLanguage = try container.decodeIfPresent(EmailRecapLanguage.self, forKey: .recapLanguage) ?? .chinese
    }
}

// MARK: - Google Drive, Obsidian, Notion & Webhook Configurations

public enum GoogleDriveDeliveryMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case localSyncedFolder
    case restAPI

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .localSyncedFolder:
            return uiText("本機同步資料夾（Google Drive 桌面版 / 檔案 App）")
        case .restAPI:
            return uiText("Google Drive 雲端 API（自動產生分享連結）")
        }
    }
}

public struct GoogleDriveDeliveryConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var mode: GoogleDriveDeliveryMode
    public var folderDisplayName: String
    public var bookmarkData: Data?
    public var driveFolderId: String?
    public var uploadAudioFile: Bool
    public var uploadMinutesMarkdown: Bool

    public init(
        enabled: Bool = false,
        mode: GoogleDriveDeliveryMode = .localSyncedFolder,
        folderDisplayName: String = "Google Drive 會議錄音",
        bookmarkData: Data? = nil,
        driveFolderId: String? = nil,
        uploadAudioFile: Bool = true,
        uploadMinutesMarkdown: Bool = true
    ) {
        self.enabled = enabled
        self.mode = mode
        self.folderDisplayName = folderDisplayName
        self.bookmarkData = bookmarkData
        self.driveFolderId = driveFolderId
        self.uploadAudioFile = uploadAudioFile
        self.uploadMinutesMarkdown = uploadMinutesMarkdown
    }
}

public struct ObsidianDeliveryConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var vaultDisplayName: String
    public var vaultBookmarkData: Data?
    public var transcriptsSubfolder: String
    public var saveMinutesSummaryFile: Bool

    public init(
        enabled: Bool = false,
        vaultDisplayName: String = "Obsidian 筆記庫",
        vaultBookmarkData: Data? = nil,
        transcriptsSubfolder: String = "本機逐字稿",
        saveMinutesSummaryFile: Bool = true
    ) {
        self.enabled = enabled
        self.vaultDisplayName = vaultDisplayName
        self.vaultBookmarkData = vaultBookmarkData
        self.transcriptsSubfolder = transcriptsSubfolder
        self.saveMinutesSummaryFile = saveMinutesSummaryFile
    }
}

public struct NotionDeliveryConfig: Codable, Equatable, Sendable {
    public static let defaultAPIBaseURL = "https://api.notion.com/v1"

    public var enabled: Bool
    public var databaseId: String
    public var fallbackParentPageId: String
    public var apiBaseURL: String
    public var ownerAliases: [String]

    public init(
        enabled: Bool = false,
        databaseId: String = "",
        fallbackParentPageId: String = "",
        apiBaseURL: String = NotionDeliveryConfig.defaultAPIBaseURL,
        ownerAliases: [String] = MinutesMarkdownRenderer.defaultOwnerAliases
    ) {
        self.enabled = enabled
        self.databaseId = databaseId
        self.fallbackParentPageId = fallbackParentPageId
        self.apiBaseURL = apiBaseURL
        self.ownerAliases = ownerAliases
    }
}

public enum WebhookPayloadFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case genericJSON
    case slackBlock
    case discordEmbed

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .genericJSON:  return uiText("標準 JSON（Zapier / Make / n8n）")
        case .slackBlock:   return "Slack Incoming Webhook"
        case .discordEmbed: return "Discord Webhook"
        }
    }
}

public struct WebhookDeliveryConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var endpointURL: String
    public var payloadFormat: WebhookPayloadFormat

    public init(
        enabled: Bool = false,
        endpointURL: String = "",
        payloadFormat: WebhookPayloadFormat = .genericJSON
    ) {
        self.enabled = enabled
        self.endpointURL = endpointURL
        self.payloadFormat = payloadFormat
    }
}

// MARK: - Combined Delivery Settings & Store (Zero Secrets)

public struct DeliverySettings: Codable, Equatable, Sendable {
    public var email: EmailDeliveryConfig
    public var googleDrive: GoogleDriveDeliveryConfig
    public var obsidian: ObsidianDeliveryConfig
    public var notion: NotionDeliveryConfig
    public var webhook: WebhookDeliveryConfig

    public init(
        email: EmailDeliveryConfig = EmailDeliveryConfig(),
        googleDrive: GoogleDriveDeliveryConfig = GoogleDriveDeliveryConfig(),
        obsidian: ObsidianDeliveryConfig = ObsidianDeliveryConfig(),
        notion: NotionDeliveryConfig = NotionDeliveryConfig(),
        webhook: WebhookDeliveryConfig = WebhookDeliveryConfig()
    ) {
        self.email = email
        self.googleDrive = googleDrive
        self.obsidian = obsidian
        self.notion = notion
        self.webhook = webhook
    }

    public var enabledDestinations: [DeliveryDestinationKind] {
        var result: [DeliveryDestinationKind] = []
        if email.enabled { result.append(.email) }
        if googleDrive.enabled { result.append(.googleDrive) }
        if obsidian.enabled { result.append(.obsidian) }
        if notion.enabled { result.append(.notion) }
        if webhook.enabled { result.append(.webhook) }
        return result
    }
}

public final class DeliverySettingsStore: @unchecked Sendable {
    public static let defaultUserDefaultsKey = "dev.olk.sonleaf.deliverySettings.v1"

    private let userDefaults: UserDefaults
    private let keychain: any KeychainStoring
    private let defaultsKey: String
    private let lock = NSLock()

    public init(
        userDefaults: UserDefaults = .standard,
        defaultsKey: String = DeliverySettingsStore.defaultUserDefaultsKey,
        keychain: any KeychainStoring = InMemoryKeychainStore()
    ) {
        self.keychain = keychain
        self.userDefaults = userDefaults
        self.defaultsKey = defaultsKey
    }

    public func load() -> DeliverySettings {
        lock.lock()
        defer { lock.unlock() }
        guard let data = userDefaults.data(forKey: defaultsKey),
              var decoded = try? JSONDecoder().decode(DeliverySettings.self, from: data)
        else {
            return DeliverySettings()
        }
        if decoded.webhook.endpointURL.isEmpty {
            decoded.webhook.endpointURL = (try? keychain.loadSecret(for: .webhookEndpoint)) ?? ""
        } else if keychain is AppleKeychainStore {
            // Migrate only once Keychain has accepted the previous URL.
            try? persist(decoded)
        }
        return decoded
    }

    public func save(_ settings: DeliverySettings) throws {
        lock.lock()
        defer { lock.unlock() }
        try persist(settings)
    }

    private func persist(_ settings: DeliverySettings) throws {
        var publicSettings = settings
        let endpoint = settings.webhook.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        publicSettings.webhook.endpointURL = ""
        let data = try JSONEncoder().encode(publicSettings)
        if !endpoint.isEmpty {
            guard (try? URLSecurityValidator.validateHTTPSOrLoopback(endpoint)) != nil else {
                throw AppStoreError.invalidInput(uiText("請檢查 Webhook 網址。"))
            }
            try keychain.saveSecret(endpoint, for: .webhookEndpoint)
        } else if try keychain.allStoredAccounts().contains(.webhookEndpoint) {
            try keychain.deleteSecret(for: .webhookEndpoint)
        }
        userDefaults.set(data, forKey: defaultsKey)
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        userDefaults.removeObject(forKey: defaultsKey)
    }
}

// MARK: - Mail Compose Payload & Delivery Reports

public struct MailComposePayload: Codable, Equatable, Sendable {
    public let to: [String]
    public let cc: [String]
    public let subject: String
    public let plainTextBody: String
    public let htmlBody: String
    public let attachmentURL: URL?

    public init(
        to: [String],
        cc: [String] = [],
        subject: String,
        plainTextBody: String,
        htmlBody: String,
        attachmentURL: URL? = nil
    ) {
        self.to = to
        self.cc = cc
        self.subject = subject
        self.plainTextBody = plainTextBody
        self.htmlBody = htmlBody
        self.attachmentURL = attachmentURL
    }

    public func mailtoURL() -> URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = to.joined(separator: ",")
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(name: "body", value: plainTextBody)
        ]
        if !cc.isEmpty {
            queryItems.append(URLQueryItem(name: "cc", value: cc.joined(separator: ",")))
        }
        components.queryItems = queryItems
        return components.url
    }
}

public struct DeliveryDestinationResult: Codable, Equatable, Sendable {
    public let destination: DeliveryDestinationKind
    public let status: DeliveryStatus
    public let summary: String
    public let externalURL: String?
    public let localPath: String?
    public let errorMessage: String?
    public let timestampISO8601: String
    public let composePayload: MailComposePayload?

    public init(
        destination: DeliveryDestinationKind,
        status: DeliveryStatus,
        summary: String,
        externalURL: String? = nil,
        localPath: String? = nil,
        errorMessage: String? = nil,
        timestampISO8601: String = DeliveryTimestamp.currentISO8601(),
        composePayload: MailComposePayload? = nil
    ) {
        self.destination = destination
        self.status = status
        self.summary = summary
        self.externalURL = externalURL
        self.localPath = localPath
        self.errorMessage = errorMessage
        self.timestampISO8601 = timestampISO8601
        self.composePayload = composePayload
    }
}

public struct DeliveryExecutionReport: Codable, Equatable, Sendable {
    public let recordingFileName: String
    public let results: [DeliveryDestinationResult]
    public let allEnabledSucceeded: Bool

    public init(
        recordingFileName: String,
        results: [DeliveryDestinationResult],
        allEnabledSucceeded: Bool? = nil
    ) {
        self.recordingFileName = recordingFileName
        self.results = results
        if let allEnabledSucceeded {
            self.allEnabledSucceeded = allEnabledSucceeded
        } else {
            self.allEnabledSucceeded = !results.contains { $0.status == .failed }
        }
    }

    public func result(for destination: DeliveryDestinationKind) -> DeliveryDestinationResult? {
        results.first { $0.destination == destination }
    }
}

public struct MeetingWorkflowResult: Codable, Equatable, Sendable {
    public let transcript: TranscriptResult
    public let minutes: MeetingMinutesDocument
    public let englishMinutes: MeetingMinutesDocument?
    public let deliveryReport: DeliveryExecutionReport
    public let minutesMarkdownURL: URL?
    public let minutesJSONURL: URL?
    public let englishMinutesJSONURL: URL?

    public init(
        transcript: TranscriptResult,
        minutes: MeetingMinutesDocument,
        englishMinutes: MeetingMinutesDocument? = nil,
        deliveryReport: DeliveryExecutionReport,
        minutesMarkdownURL: URL? = nil,
        minutesJSONURL: URL? = nil,
        englishMinutesJSONURL: URL? = nil
    ) {
        self.transcript = transcript
        self.minutes = minutes
        self.englishMinutes = englishMinutes
        self.deliveryReport = deliveryReport
        self.minutesMarkdownURL = minutesMarkdownURL
        self.minutesJSONURL = minutesJSONURL
        self.englishMinutesJSONURL = englishMinutesJSONURL
    }
}

// MARK: - Delivery Context & Date Helpers

public struct DeliveryContext: Equatable, Sendable {
    public var audioFileURL: URL?
    public var recordingFileName: String
    public var title: String
    public var date: String
    public var time: String?
    public var meetingApp: String
    public var sourceTag: String
    public var attendees: [String]
    public var audioSHA256: String
    public var audioByteSize: Int64
    public var transcript: TranscriptResult
    public var minutes: MeetingMinutesDocument
    public var englishMinutes: MeetingMinutesDocument?
    public var minutesMarkdown: String
    public var minutesMarkdownFileURL: URL?
    public var minutesJSONFileURL: URL?
    public var driveLocalPath: String?
    public var driveURL: String?
    public var notionPageURL: String?
    public var obsidianPath: String?
    public var isTranscriptRun: Bool

    public init(
        audioFileURL: URL? = nil,
        recordingFileName: String? = nil,
        title: String? = nil,
        date: String? = nil,
        time: String? = nil,
        meetingApp: String = "",
        sourceTag: String = "external",
        attendees: [String]? = nil,
        audioSHA256: String = "",
        audioByteSize: Int64 = 0,
        transcript: TranscriptResult,
        minutes: MeetingMinutesDocument,
        englishMinutes: MeetingMinutesDocument? = nil,
        minutesMarkdown: String? = nil,
        minutesMarkdownFileURL: URL? = nil,
        minutesJSONFileURL: URL? = nil,
        driveLocalPath: String? = nil,
        driveURL: String? = nil,
        notionPageURL: String? = nil,
        obsidianPath: String? = nil,
        isTranscriptRun: Bool = false
    ) {
        self.audioFileURL = audioFileURL
        let resolvedFileName = recordingFileName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let resolvedFileName, !resolvedFileName.isEmpty {
            self.recordingFileName = resolvedFileName
        } else if let audioFileURL {
            self.recordingFileName = audioFileURL.lastPathComponent
        } else {
            self.recordingFileName = minutes.metadata.sourceFile
        }

        let resolvedTitle = (title ?? minutes.metadata.title).trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = resolvedTitle.isEmpty ? "會議紀要" : resolvedTitle

        let resolvedDate = (date ?? minutes.metadata.date).trimmingCharacters(in: .whitespacesAndNewlines)
        self.date = DeliveryHKTDate.isValidISODate(resolvedDate) ? resolvedDate : DeliveryHKTDate.todayISODate()

        self.time = DeliveryHKTDate.normalizeTime(time ?? minutes.metadata.time)?.time
        self.meetingApp = meetingApp
        self.sourceTag = sourceTag
        self.attendees = attendees ?? minutes.metadata.attendees
        self.audioSHA256 = audioSHA256
        self.audioByteSize = audioByteSize
        self.transcript = transcript
        self.minutes = minutes
        self.englishMinutes = englishMinutes
        self.minutesMarkdown = minutesMarkdown ?? MinutesMarkdownRenderer.renderWrittenChinese(
            minutes: minutes,
            englishMinutes: englishMinutes,
            driveLink: driveURL,
            obsidianPath: obsidianPath,
            meetingApp: meetingApp,
            sourceTag: sourceTag
        )
        self.minutesMarkdownFileURL = minutesMarkdownFileURL
        self.minutesJSONFileURL = minutesJSONFileURL
        self.driveLocalPath = driveLocalPath
        self.driveURL = driveURL
        self.notionPageURL = notionPageURL
        self.obsidianPath = obsidianPath
        self.isTranscriptRun = isTranscriptRun
    }
}

public enum DeliveryTimestamp {
    public static func currentISO8601() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }
}

enum DeliveryHKTDate {
    private static let hktZone = TimeZone(secondsFromGMT: 8 * 3600)!
    private static let isoDateRegex = try? NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}$"#)

    static func isValidISODate(_ value: String?) -> Bool {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let regex = isoDateRegex
        else {
            return false
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.firstMatch(in: trimmed, options: [], range: range) != nil
    }

    static func todayISODate(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = hktZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: now)
    }

    static func yyyymmdd(fromISODate dateStr: String?) -> String {
        let effective = isValidISODate(dateStr) ? dateStr!.trimmingCharacters(in: .whitespacesAndNewlines) : todayISODate()
        return effective.replacingOccurrences(of: "-", with: "")
    }

    static func archiveSubdir(fromISODate dateStr: String?) -> String {
        let effective = isValidISODate(dateStr) ? dateStr!.trimmingCharacters(in: .whitespacesAndNewlines) : todayISODate()
        return "\(effective.prefix(7))/\(effective)"
    }

    static func normalizeTime(_ raw: String?) -> (time: String, hhmm: String)? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let hour: Int
        let minute: Int
        let second: Int

        if let colonMatch = trimmed.range(of: #"^(\d{1,2}):(\d{2})(?::(\d{2}))?$"#, options: .regularExpression) {
            let sub = String(trimmed[colonMatch])
            let parts = sub.split(separator: ":").compactMap { Int($0) }
            guard parts.count >= 2 else { return nil }
            hour = parts[0]
            minute = parts[1]
            second = parts.count >= 3 ? parts[2] : 0
        } else if trimmed.range(of: #"^\d{4}(?:\d{2})?$"#, options: .regularExpression) != nil {
            let digits = Array(trimmed)
            hour = Int(String(digits[0..<2])) ?? -1
            minute = Int(String(digits[2..<4])) ?? -1
            second = digits.count == 6 ? (Int(String(digits[4..<6])) ?? -1) : 0
        } else {
            return nil
        }

        guard (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else {
            return nil
        }
        let hh = String(format: "%02d", hour)
        let mm = String(format: "%02d", minute)
        return ("\(hh):\(mm)", "\(hh)\(mm)")
    }
}

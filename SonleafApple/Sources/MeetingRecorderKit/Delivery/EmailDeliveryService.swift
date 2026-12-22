import MeetingRecorderCore
import Foundation
import Network

// MARK: - Email Address Validation & Parsing

public enum EmailAddressValidator {
    private static let emailRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$"#
    )

    public static func containsHeaderInjection(_ value: String) -> Bool {
        value.contains("\r") || value.contains("\n") || value.contains("\0")
    }

    public static func validate(_ address: String) throws -> String {
        if containsHeaderInjection(address) {
            throw AppStoreError.invalidInput(uiText("電子郵件地址不可包含換行或控制字元。"))
        }
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 320, let regex = emailRegex else {
            throw AppStoreError.invalidInput(uiText("電子郵件地址格式不正確：{0}", address))
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard regex.firstMatch(in: trimmed, options: [], range: range) != nil else {
            throw AppStoreError.invalidInput(uiText("電子郵件地址格式不正確：{0}", trimmed))
        }
        return trimmed
    }

    public static func isValid(_ address: String) -> Bool {
        (try? validate(address)) != nil
    }

    public static func parseAddressList(_ raw: String) throws -> [String] {
        if containsHeaderInjection(raw) {
            // Allow normal newlines as list separators ONLY if individual items have no \r/\0;
            // reject \r and \0 explicitly, then split by comma/semicolon/newline.
            if raw.contains("\r") || raw.contains("\0") {
                throw AppStoreError.invalidInput(uiText("電子郵件清單不可包含控制字元。"))
            }
        }
        let separators = CharacterSet(charactersIn: ",;\n")
        let tokens = raw
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var validated: [String] = []
        var seen: Set<String> = []
        for token in tokens {
            let valid = try validate(token)
            let key = valid.lowercased()
            if seen.insert(key).inserted {
                validated.append(valid)
            }
        }
        return validated
    }
}

// MARK: - SMTP Protocol Models & Transport

public enum SMTPTLSMode: String, Codable, Equatable, Sendable {
    case implicitTLS
    case startTLS
    case plain
}

public struct SMTPResponse: Equatable, Sendable {
    public let code: Int
    public let lines: [String]
    public let rawText: String

    public init(code: Int, lines: [String], rawText: String) {
        self.code = code
        self.lines = lines
        self.rawText = rawText
    }

    public var isPositiveCompletion: Bool {
        (200...299).contains(code)
    }

    public var isPositiveIntermediate: Bool {
        (300...399).contains(code)
    }
}

public protocol SMTPTransport: Sendable {
    var didUpgradeDuringConnect: Bool { get }
    func connect(host: String, port: Int, tlsMode: SMTPTLSMode, timeoutSeconds: TimeInterval) async throws
    func upgradeToTLSIfNeeded() async throws
    func readResponse() async throws -> SMTPResponse
    func sendCommand(_ command: String) async throws
    func sendDataBlock(_ rawMessage: String) async throws
    func close() async
}

public extension SMTPTransport {
    var didUpgradeDuringConnect: Bool { false }
}

// MARK: - Raw Byte SMTP Response Parser

enum SMTPRawResponseParser {
    static func popCompleteResponse(from buffer: inout Data) -> SMTPResponse? {
        guard !buffer.isEmpty else { return nil }

        var lineStart = buffer.startIndex
        var collectedLines: [String] = []
        var terminalCode: Int?
        var terminalEndIndex: Data.Index?

        while lineStart < buffer.endIndex {
            guard let newlineIndex = buffer[lineStart...].firstIndex(of: 0x0A) else {
                break
            }
            var lineEnd = newlineIndex
            if lineEnd > lineStart && buffer[buffer.index(before: lineEnd)] == 0x0D {
                lineEnd = buffer.index(before: lineEnd)
            }
            let lineData = buffer[lineStart..<lineEnd]
            let decodedLine = String(data: lineData, encoding: .utf8)
                ?? String(data: lineData, encoding: .isoLatin1)
                ?? ""
            collectedLines.append(decodedLine)

            if decodedLine.count >= 3 {
                let codePrefix = decodedLine.prefix(3)
                if codePrefix.allSatisfy({ $0.isASCII && $0.isNumber }),
                   let code = Int(codePrefix) {
                    let sepIndex = decodedLine.index(decodedLine.startIndex, offsetBy: 3)
                    if decodedLine.count == 3 || decodedLine[sepIndex] == " " {
                        terminalCode = code
                        terminalEndIndex = buffer.index(after: newlineIndex)
                        break
                    }
                }
            }

            lineStart = buffer.index(after: newlineIndex)
        }

        guard let code = terminalCode, let endIndex = terminalEndIndex else {
            return nil
        }

        let consumedData = buffer[buffer.startIndex..<endIndex]
        buffer.removeSubrange(buffer.startIndex..<endIndex)
        let rawText = String(data: consumedData, encoding: .utf8)
            ?? String(data: consumedData, encoding: .isoLatin1)
            ?? collectedLines.joined(separator: "\n")
        return SMTPResponse(code: code, lines: collectedLines, rawText: rawText)
    }
}

// MARK: - Network.framework STARTTLS Framer & Transport

final class SMTPStartTLSFramer: NWProtocolFramerImplementation, @unchecked Sendable {
    static let label = "SMTPStartTLSFramer"
    static let definition = NWProtocolFramer.Definition(implementation: SMTPStartTLSFramer.self)

    private enum HandshakeStage {
        case awaitingGreeting
        case awaitingEHLOResponse
        case awaitingSTARTTLSResponse
        case passThrough
        case failed
    }

    private var stage: HandshakeStage = .awaitingGreeting
    private var readBuffer = Data()

    init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        if stage == .failed {
            return 0
        }

        if stage == .passThrough {
            forwardPassThroughInput(framer: framer)
            return 0
        }

        while true {
            var receivedChunk = Data()
            let parsedOK = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 4096) { buffer, _ in
                guard let buffer, !buffer.isEmpty else {
                    return 0
                }
                receivedChunk.append(contentsOf: buffer)
                return buffer.count
            }
            if !parsedOK || receivedChunk.isEmpty {
                break
            }
            readBuffer.append(receivedChunk)

            while let response = popCompleteSMTPResponse() {
                handleHandshakeResponse(response, framer: framer)
                if stage == .failed {
                    return 0
                }
                if stage == .passThrough {
                    if !readBuffer.isEmpty {
                        let remaining = readBuffer
                        readBuffer.removeAll(keepingCapacity: false)
                        framer.deliverInput(
                            data: remaining,
                            message: NWProtocolFramer.Message(definition: Self.definition),
                            isComplete: true
                        )
                    }
                    forwardPassThroughInput(framer: framer)
                    return 0
                }
            }
        }
        return 0
    }

    private func forwardPassThroughInput(framer: NWProtocolFramer.Instance) {
        while true {
            var chunkLength = 0
            let parsedOK = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65536) { buffer, _ in
                guard let buffer, !buffer.isEmpty else { return 0 }
                chunkLength = buffer.count
                return buffer.count
            }
            if !parsedOK || chunkLength == 0 {
                break
            }
            _ = framer.deliverInputNoCopy(
                length: chunkLength,
                message: NWProtocolFramer.Message(definition: Self.definition),
                isComplete: true
            )
        }
    }

    func handleOutput(
        framer: NWProtocolFramer.Instance,
        message: NWProtocolFramer.Message,
        messageLength: Int,
        isComplete: Bool
    ) {
        if stage == .passThrough {
            try? framer.writeOutputNoCopy(length: messageLength)
        }
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}

    func stop(framer: NWProtocolFramer.Instance) -> Bool {
        true
    }

    func cleanup(framer: NWProtocolFramer.Instance) {
        readBuffer.removeAll(keepingCapacity: false)
    }

    private func popCompleteSMTPResponse() -> SMTPResponse? {
        SMTPRawResponseParser.popCompleteResponse(from: &readBuffer)
    }

    private func handleHandshakeResponse(_ response: SMTPResponse, framer: NWProtocolFramer.Instance) {
        switch stage {
        case .awaitingGreeting:
            guard response.code == 220 else {
                stage = .failed
                framer.markFailed(error: .posix(.EPROTO))
                return
            }
            stage = .awaitingEHLOResponse
            framer.writeOutput(data: Data("EHLO localhost\r\n".utf8))

        case .awaitingEHLOResponse:
            guard response.code == 250 else {
                stage = .failed
                framer.markFailed(error: .posix(.EPROTO))
                return
            }
            let supportsSTARTTLS = response.lines.contains {
                $0.localizedCaseInsensitiveContains("STARTTLS")
            }
            guard supportsSTARTTLS else {
                stage = .failed
                framer.markFailed(error: .posix(.ENOTSUP))
                return
            }
            stage = .awaitingSTARTTLSResponse
            framer.writeOutput(data: Data("STARTTLS\r\n".utf8))

        case .awaitingSTARTTLSResponse:
            guard response.code == 220 else {
                stage = .failed
                framer.markFailed(error: .posix(.EPROTO))
                return
            }
            stage = .passThrough
            framer.markReady()

        case .passThrough, .failed:
            break
        }
    }
}

public final class NetworkSMTPTransport: SMTPTransport, @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.olk.sonleaf.smtp.network")
    private let lock = NSLock()
    private var connection: NWConnection?
    private var readBuffer = Data()
    private var timeoutSeconds: TimeInterval = 30
    private var tlsMode: SMTPTLSMode = .startTLS

    public init() {}

    public var didUpgradeDuringConnect: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tlsMode == .startTLS
    }

    public func connect(host: String, port: Int, tlsMode: SMTPTLSMode, timeoutSeconds: TimeInterval) async throws {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...65535).contains(port),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port))
        else {
            throw AppStoreError.emailDeliveryFailed(uiText("無效的 SMTP 伺服器主機或連接埠：{0}:{1}", host, port))
        }

        lock.withLock {
            self.timeoutSeconds = max(1, timeoutSeconds)
            self.tlsMode = tlsMode
            self.readBuffer.removeAll(keepingCapacity: false)
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = max(5, Int(ceil(timeoutSeconds)))

        let parameters: NWParameters
        switch tlsMode {
        case .implicitTLS:
            let tlsOptions = NWProtocolTLS.Options()
            parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        case .startTLS:
            let tlsOptions = NWProtocolTLS.Options()
            let framerOptions = NWProtocolFramer.Options(definition: SMTPStartTLSFramer.definition)
            parameters = NWParameters(tls: nil, tcp: tcpOptions)
            // NWProtocolTLS on top (index 0), SMTPStartTLSFramer below (index 1, closest to TCP)
            parameters.defaultProtocolStack.applicationProtocols = [tlsOptions, framerOptions]
        case .plain:
            parameters = NWParameters(tls: nil, tcp: tcpOptions)
        }

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        lock.withLock {
            self.connection = conn
        }

        try await withBoundedTimeout(seconds: timeoutSeconds, operationName: uiText("連線 SMTP 伺服器")) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let gate = ContinuationGate()
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if gate.tryResume() {
                            continuation.resume(returning: ())
                        }
                    case .waiting(let error):
                        if Self.shouldFailFast(on: error), gate.tryResume() {
                            conn.cancel()
                            continuation.resume(throwing: AppStoreError.emailDeliveryFailed(uiText("無法連線至 SMTP 伺服器：{0}", error.localizedDescription)))
                        }
                    case .failed(let error):
                        if gate.tryResume() {
                            continuation.resume(throwing: AppStoreError.emailDeliveryFailed(uiText("無法連線至 SMTP 伺服器：{0}", error.localizedDescription)))
                        }
                    case .cancelled:
                        if gate.tryResume() {
                            continuation.resume(throwing: AppStoreError.emailDeliveryFailed(uiText("SMTP 連線已取消或逾時。")))
                        }
                    default:
                        break
                    }
                }
                conn.start(queue: self.queue)
            }
        }
    }

    public func upgradeToTLSIfNeeded() async throws {
        // For NetworkSMTPTransport, implicitTLS and startTLS complete TLS setup inside `connect(...)`
        // via NWProtocolTLS / SMTPStartTLSFramer before `NWConnection` reaches `.ready`.
    }

    public func readResponse() async throws -> SMTPResponse {
        let timeout = currentTimeout()
        return try await withBoundedTimeout(seconds: timeout, operationName: uiText("讀取 SMTP 回應")) {
            while true {
                if let existing = self.popBufferedResponse() {
                    return existing
                }
                let chunk = try await self.receiveChunk()
                if chunk.isEmpty {
                    throw AppStoreError.emailDeliveryFailed(uiText("SMTP 伺服器在回應完成前關閉了連線。"))
                }
                self.lock.withLock {
                    self.readBuffer.append(chunk)
                }
            }
        }
    }

    public func sendCommand(_ command: String) async throws {
        let normalized = command.hasSuffix("\r\n") ? command : "\(command)\r\n"
        try await sendRawData(Data(normalized.utf8), operationName: uiText("傳送 SMTP 指令"))
    }

    public func sendDataBlock(_ rawMessage: String) async throws {
        try await sendRawData(Data(rawMessage.utf8), operationName: uiText("傳送郵件內容"))
    }

    public func close() async {
        let conn = lock.withLock { () -> NWConnection? in
            let current = connection
            connection = nil
            readBuffer.removeAll(keepingCapacity: false)
            return current
        }
        conn?.cancel()
    }

    private func currentTimeout() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return timeoutSeconds
    }

    private func currentConnection() throws -> NWConnection {
        lock.lock()
        defer { lock.unlock() }
        guard let connection else {
            throw AppStoreError.emailDeliveryFailed(uiText("SMTP 連線尚未建立。"))
        }
        return connection
    }

    private func receiveChunk() async throws -> Data {
        let conn = try currentConnection()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: AppStoreError.emailDeliveryFailed(uiText("讀取 SMTP 回應失敗：{0}", error.localizedDescription)))
                    return
                }
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                    return
                }
                if isComplete {
                    continuation.resume(returning: Data())
                    return
                }
                continuation.resume(returning: Data())
            }
        }
    }

    private func sendRawData(_ data: Data, operationName: String) async throws {
        let conn = try currentConnection()
        let timeout = currentTimeout()
        try await withBoundedTimeout(seconds: timeout, operationName: operationName) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                conn.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: AppStoreError.emailDeliveryFailed(uiText("{0}失敗：{1}", operationName, error.localizedDescription)))
                    } else {
                        continuation.resume(returning: ())
                    }
                })
            }
        }
    }

    private static func shouldFailFast(on error: NWError) -> Bool {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH, .ECONNRESET, .ETIMEDOUT, .EADDRNOTAVAIL:
                return true
            default:
                return false
            }
        case .dns, .tls:
            return true
        default:
            return false
        }
    }

    private func popBufferedResponse() -> SMTPResponse? {
        lock.withLock {
            SMTPRawResponseParser.popCompleteResponse(from: &readBuffer)
        }
    }

    private func withBoundedTimeout<T: Sendable>(
        seconds: TimeInterval,
        operationName: String,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let clampedSeconds = max(0.2, seconds)
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(clampedSeconds * 1_000_000_000))
                await self.close()
                throw AppStoreError.emailDeliveryFailed(uiText("{0}逾時（超過 {1} 秒）。", operationName, Int(ceil(clampedSeconds))))
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw AppStoreError.emailDeliveryFailed(uiText("{0}失敗。", operationName))
            }
            return first
        }
    }
}

private final class ContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func tryResume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return false }
        resumed = true
        return true
    }
}

// MARK: - RFC 5322 MIME & Executive Meeting Recap Builder

public enum EmailMIMEBuilder {
    public static func renderSubject(template: String, title: String, date: String) -> String {
        renderSubject(
            template: template,
            title: title,
            englishTitle: nil,
            date: date,
            language: .chinese
        )
    }

    public static func renderSubject(
        template: String,
        title: String,
        englishTitle: String? = nil,
        date: String,
        language: EmailRecapLanguage
    ) -> String {
        let trimmedTemplate = template.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesDefaultTemplate = trimmedTemplate.isEmpty || trimmedTemplate == EmailDeliveryConfig.defaultSubjectTemplate
        let effectiveTemplate = usesDefaultTemplate ? language.defaultSubjectTemplate : trimmedTemplate

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEnTitle = englishTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effectiveTitle: String
        switch language {
        case .chinese:
            effectiveTitle = cleanTitle.isEmpty ? "會議紀要" : cleanTitle
        case .english:
            if !cleanEnTitle.isEmpty {
                effectiveTitle = cleanEnTitle
            } else {
                effectiveTitle = cleanTitle.isEmpty ? "Meeting Minutes" : cleanTitle
            }
        case .bilingual:
            if !cleanTitle.isEmpty && !cleanEnTitle.isEmpty && cleanTitle.lowercased() != cleanEnTitle.lowercased() {
                effectiveTitle = "\(cleanTitle) / \(cleanEnTitle)"
            } else {
                effectiveTitle = cleanTitle.isEmpty ? (cleanEnTitle.isEmpty ? "Meeting Minutes" : cleanEnTitle) : cleanTitle
            }
        }

        let raw = effectiveTemplate
            .replacingOccurrences(of: "{{title}}", with: effectiveTitle)
            .replacingOccurrences(of: "{{date}}", with: date)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if language == .english {
            return raw
        }
        return TraditionalChineseNormalizer.normalize(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func renderPlainTextBody(
        minutes: MeetingMinutesDocument,
        markdown: String,
        driveURL: String?
    ) -> String {
        renderPlainTextBody(
            minutes: minutes,
            englishMinutes: nil,
            language: .chinese,
            driveURL: driveURL,
            notionURL: nil,
            meetingApp: "",
            sourceTag: "",
            ownerAliases: MinutesMarkdownRenderer.defaultOwnerAliases
        )
    }

    public static func renderPlainTextBody(
        minutes: MeetingMinutesDocument,
        englishMinutes: MeetingMinutesDocument?,
        language: EmailRecapLanguage,
        driveURL: String? = nil,
        notionURL: String? = nil,
        meetingApp: String = "",
        sourceTag: String = "",
        ownerAliases: [String] = MinutesMarkdownRenderer.defaultOwnerAliases
    ) -> String {
        let zhMinutes = minutes.normalizedForWrittenTraditionalChinese()
        switch language {
        case .chinese:
            return renderChinesePlainTextRecap(
                minutes: zhMinutes,
                driveURL: driveURL,
                notionURL: notionURL,
                meetingApp: meetingApp,
                sourceTag: sourceTag,
                ownerAliases: ownerAliases
            )
        case .english:
            if let en = englishMinutes {
                return renderEnglishPlainTextRecap(
                    minutes: en,
                    fallbackDate: zhMinutes.metadata.date,
                    fallbackTime: zhMinutes.metadata.time,
                    fallbackDuration: zhMinutes.metadata.duration,
                    driveURL: driveURL,
                    notionURL: notionURL,
                    meetingApp: meetingApp,
                    sourceTag: sourceTag,
                    ownerAliases: ownerAliases,
                    missingTranslationNotice: false
                )
            }
            return renderEnglishPlainTextRecap(
                minutes: zhMinutes,
                fallbackDate: zhMinutes.metadata.date,
                fallbackTime: zhMinutes.metadata.time,
                fallbackDuration: zhMinutes.metadata.duration,
                driveURL: driveURL,
                notionURL: notionURL,
                meetingApp: meetingApp,
                sourceTag: sourceTag,
                ownerAliases: ownerAliases,
                missingTranslationNotice: true
            )
        case .bilingual:
            let zhSection = renderChinesePlainTextRecap(
                minutes: zhMinutes,
                driveURL: driveURL,
                notionURL: notionURL,
                meetingApp: meetingApp,
                sourceTag: sourceTag,
                ownerAliases: ownerAliases
            )
            let enSection: String
            if let en = englishMinutes {
                enSection = renderEnglishPlainTextRecap(
                    minutes: en,
                    fallbackDate: zhMinutes.metadata.date,
                    fallbackTime: zhMinutes.metadata.time,
                    fallbackDuration: zhMinutes.metadata.duration,
                    driveURL: driveURL,
                    notionURL: notionURL,
                    meetingApp: meetingApp,
                    sourceTag: sourceTag,
                    ownerAliases: ownerAliases,
                    missingTranslationNotice: false
                )
            } else {
                enSection = [
                    "ENGLISH MEETING RECAP",
                    "Note: English translation has not been generated for this recording yet. Generate the English version in Meeting Recorder to populate full English details."
                ].joined(separator: "\n")
            }
            return [
                "【中英雙語會議 Recap ｜ Bilingual Meeting Recap】",
                "（中文 Recap 置於上方，English Recap 緊接於下方）",
                "",
                zhSection,
                "",
                "============================================================",
                "",
                enSection
            ].joined(separator: "\n")
        }
    }

    public static func renderHTMLBody(
        minutes: MeetingMinutesDocument,
        markdown: String,
        driveURL: String?
    ) -> String {
        renderHTMLBody(
            minutes: minutes,
            englishMinutes: nil,
            language: .chinese,
            driveURL: driveURL,
            notionURL: nil,
            meetingApp: "",
            sourceTag: "",
            ownerAliases: MinutesMarkdownRenderer.defaultOwnerAliases
        )
    }

    public static func renderHTMLBody(
        minutes: MeetingMinutesDocument,
        englishMinutes: MeetingMinutesDocument?,
        language: EmailRecapLanguage,
        driveURL: String? = nil,
        notionURL: String? = nil,
        meetingApp: String = "",
        sourceTag: String = "",
        ownerAliases: [String] = MinutesMarkdownRenderer.defaultOwnerAliases
    ) -> String {
        let zhMinutes = minutes.normalizedForWrittenTraditionalChinese()
        let htmlLang = language == .english ? "en" : "zh-Hant"
        let docTitle: String
        switch language {
        case .chinese:
            docTitle = zhMinutes.metadata.title.isEmpty ? "會議紀要 Recap" : zhMinutes.metadata.title
        case .english:
            let enTitle = englishMinutes?.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            docTitle = !enTitle.isEmpty ? enTitle : (zhMinutes.metadata.title.isEmpty ? "Meeting Recap" : zhMinutes.metadata.title)
        case .bilingual:
            docTitle = zhMinutes.metadata.title.isEmpty ? "Meeting Recap" : "\(zhMinutes.metadata.title) — Bilingual Recap"
        }

        var bodySections: [String] = []
        switch language {
        case .chinese:
            bodySections.append(
                renderChineseHTMLSection(
                    minutes: zhMinutes,
                    driveURL: driveURL,
                    notionURL: notionURL,
                    meetingApp: meetingApp,
                    sourceTag: sourceTag,
                    ownerAliases: ownerAliases
                )
            )
        case .english:
            if let en = englishMinutes {
                bodySections.append(
                    renderEnglishHTMLSection(
                        minutes: en,
                        fallbackDate: zhMinutes.metadata.date,
                        fallbackTime: zhMinutes.metadata.time,
                        fallbackDuration: zhMinutes.metadata.duration,
                        driveURL: driveURL,
                        notionURL: notionURL,
                        meetingApp: meetingApp,
                        sourceTag: sourceTag,
                        ownerAliases: ownerAliases,
                        missingTranslationNotice: false
                    )
                )
            } else {
                bodySections.append(
                    renderEnglishHTMLSection(
                        minutes: zhMinutes,
                        fallbackDate: zhMinutes.metadata.date,
                        fallbackTime: zhMinutes.metadata.time,
                        fallbackDuration: zhMinutes.metadata.duration,
                        driveURL: driveURL,
                        notionURL: notionURL,
                        meetingApp: meetingApp,
                        sourceTag: sourceTag,
                        ownerAliases: ownerAliases,
                        missingTranslationNotice: true
                    )
                )
            }
        case .bilingual:
            bodySections.append("""
            <div style="background: #eef2ff; border: 1px solid #c7d2fe; border-radius: 10px; padding: 12px 16px; margin-bottom: 20px; font-size: 13px; color: #312e81;">
              <strong>中英雙語會議紀要 · Bilingual Meeting Recap</strong> — 中文 Recap 置於上方，English Recap 緊接於下方。
            </div>
            """)
            bodySections.append(
                renderChineseHTMLSection(
                    minutes: zhMinutes,
                    driveURL: driveURL,
                    notionURL: notionURL,
                    meetingApp: meetingApp,
                    sourceTag: sourceTag,
                    ownerAliases: ownerAliases
                )
            )
            bodySections.append("""
            <hr style="border: none; border-top: 2px solid #cbd5e1; margin: 32px 0;" />
            """)
            if let en = englishMinutes {
                bodySections.append(
                    renderEnglishHTMLSection(
                        minutes: en,
                        fallbackDate: zhMinutes.metadata.date,
                        fallbackTime: zhMinutes.metadata.time,
                        fallbackDuration: zhMinutes.metadata.duration,
                        driveURL: driveURL,
                        notionURL: notionURL,
                        meetingApp: meetingApp,
                        sourceTag: sourceTag,
                        ownerAliases: ownerAliases,
                        missingTranslationNotice: false
                    )
                )
            } else {
                bodySections.append("""
                <div style="background: #fffbeb; border: 1px solid #fde68a; border-radius: 10px; padding: 14px 16px; color: #92400e; font-size: 13px;">
                  <strong>English Meeting Recap Unavailable:</strong> English translation has not been generated for this recording yet. Use Meeting Recorder to generate the English version first.
                </div>
                """)
            }
        }

        return """
        <!DOCTYPE html>
        <html lang="\(htmlLang)">
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1.0" />
          <title>\(escapeHTML(docTitle))</title>
        </head>
        <body style="margin: 0; padding: 20px; background-color: #ffffff; font-family: -apple-system, BlinkMacSystemFont, 'PingFang TC', 'Noto Sans TC', 'Helvetica Neue', Arial, sans-serif; color: #1f2937; line-height: 1.65;">
          <div style="max-width: 780px; margin: 0 auto;">
            \(bodySections.joined(separator: "\n"))
          </div>
        </body>
        </html>
        """
    }

    public static func renderAttachmentMarkdown(
        minutes: MeetingMinutesDocument,
        englishMinutes: MeetingMinutesDocument?,
        language: EmailRecapLanguage,
        driveURL: String? = nil,
        notionURL: String? = nil,
        meetingApp: String = "",
        sourceTag: String = "",
        ownerAliases: [String] = MinutesMarkdownRenderer.defaultOwnerAliases
    ) -> String {
        switch language {
        case .chinese:
            return MinutesMarkdownRenderer.renderWrittenChinese(
                minutes: minutes,
                englishMinutes: nil,
                driveLink: driveURL,
                meetingApp: meetingApp,
                sourceTag: sourceTag,
                ownerAliases: ownerAliases
            )
        case .english:
            return renderPlainTextBody(
                minutes: minutes,
                englishMinutes: englishMinutes,
                language: .english,
                driveURL: driveURL,
                notionURL: notionURL,
                meetingApp: meetingApp,
                sourceTag: sourceTag,
                ownerAliases: ownerAliases
            )
        case .bilingual:
            return MinutesMarkdownRenderer.renderWrittenChinese(
                minutes: minutes,
                englishMinutes: englishMinutes,
                driveLink: driveURL,
                meetingApp: meetingApp,
                sourceTag: sourceTag,
                ownerAliases: ownerAliases
            )
        }
    }

    // MARK: - Core Recap Synthesis Helpers

    public static func buildCoreHighlightBullets(
        from minutes: MeetingMinutesDocument,
        isEnglish: Bool
    ) -> [String] {
        var bullets: [String] = []
        var seen: Set<String> = []

        func appendUnique(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let normalized = isEnglish ? trimmed : TraditionalChineseNormalizer.normalize(trimmed)
            let key = normalized.lowercased()
            if seen.insert(key).inserted {
                bullets.append(normalized)
            }
        }

        for anchor in minutes.memoryAnchors {
            appendUnique(anchor)
        }

        for topic in minutes.topics {
            let topicTitle = topic.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanPoints = topic.keyPoints
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !cleanPoints.isEmpty {
                for point in cleanPoints.prefix(3) {
                    if !topicTitle.isEmpty && !point.localizedCaseInsensitiveContains(topicTitle) {
                        appendUnique(isEnglish ? "\(topicTitle): \(point)" : "\(topicTitle)：\(point)")
                    } else {
                        appendUnique(point)
                    }
                }
            } else {
                let summary = topic.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty {
                    if !topicTitle.isEmpty {
                        appendUnique(isEnglish ? "\(topicTitle): \(summary)" : "\(topicTitle)：\(summary)")
                    } else {
                        appendUnique(summary)
                    }
                }
            }
        }

        if bullets.count < 4 {
            for decision in minutes.decisions.prefix(3) {
                let text = decision.decision.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    appendUnique(isEnglish ? "Decision: \(text)" : "決議：\(text)")
                }
            }
        }

        if bullets.isEmpty {
            let summaryText = minutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !summaryText.isEmpty {
                let lineCandidates = summaryText
                    .components(separatedBy: .newlines)
                    .map { line -> String in
                        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        for prefix in ["- ", "* ", "• ", "・"] {
                            if s.hasPrefix(prefix) {
                                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                        return s
                    }
                    .filter { !$0.isEmpty && !$0.hasPrefix("#") }
                if lineCandidates.count >= 2 {
                    for line in lineCandidates.prefix(6) {
                        appendUnique(line)
                    }
                } else {
                    let sentenceSeparators = CharacterSet(charactersIn: "。！？!?;\n")
                    let sentences = summaryText
                        .components(separatedBy: sentenceSeparators)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { $0.count >= 6 }
                    if !sentences.isEmpty {
                        for sentence in sentences.prefix(5) {
                            appendUnique(sentence)
                        }
                    } else {
                        appendUnique(summaryText)
                    }
                }
            }
        }

        return Array(bullets.prefix(8))
    }

    private static func sortedActionItems(_ items: [MinutesActionItem]) -> [MinutesActionItem] {
        let priorityRank: (String) -> Int = { value in
            switch value.lowercased() {
            case "high": return 0
            case "low": return 2
            default: return 1
            }
        }
        return items.sorted { lhs, rhs in
            let lhsDone = lhs.status.lowercased() == "done" ? 1 : 0
            let rhsDone = rhs.status.lowercased() == "done" ? 1 : 0
            if lhsDone != rhsDone { return lhsDone < rhsDone }
            let prioDiff = priorityRank(lhs.priority) - priorityRank(rhs.priority)
            if prioDiff != 0 { return prioDiff < 0 }
            let lhsDate = MinutesMarkdownRenderer.isValidISODate(lhs.dueDate) ? (lhs.dueDate ?? "9999-99-99") : "9999-99-99"
            let rhsDate = MinutesMarkdownRenderer.isValidISODate(rhs.dueDate) ? (rhs.dueDate ?? "9999-99-99") : "9999-99-99"
            return lhsDate < rhsDate
        }
    }

    private static func resolveParticipantsDisplay(
        from minutes: MeetingMinutesDocument,
        isEnglish: Bool
    ) -> (label: String, value: String)? {
        let explicit = minutes.metadata.attendees
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !explicit.isEmpty {
            let sep = isEnglish ? ", " : "、"
            return (isEnglish ? "Attendees" : "與會人員", explicit.joined(separator: sep))
        }

        var inferred: [String] = []
        var seen: Set<String> = []
        func addName(_ raw: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  !MinutesMarkdownRenderer.isUnassignedOwner(trimmed)
            else {
                return
            }
            if seen.insert(trimmed.lowercased()).inserted {
                inferred.append(trimmed)
            }
        }
        for topic in minutes.topics {
            for speaker in topic.speakers {
                addName(speaker)
            }
        }
        for item in minutes.actionItems {
            addName(item.owner)
        }
        for decision in minutes.decisions {
            addName(decision.owner)
        }
        guard !inferred.isEmpty else { return nil }
        let sep = isEnglish ? ", " : "、"
        return (isEnglish ? "Participants / Owners" : "提及與會／負責人", inferred.joined(separator: sep))
    }

    private static func cleanDisplayDuration(_ duration: String?) -> String? {
        guard let trimmed = duration?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != "00:00:00",
              trimmed != "00:00",
              trimmed != "--:--"
        else {
            return nil
        }
        return trimmed
    }

    private static func ownerSummaryLine(
        actionItems: [MinutesActionItem],
        isEnglish: Bool
    ) -> String? {
        guard !actionItems.isEmpty else { return nil }
        var order: [String] = []
        var counts: [String: Int] = [:]
        let unassignedLabel = isEnglish ? "Unassigned" : "待確認負責人"
        for item in actionItems {
            let owner = MinutesMarkdownRenderer.isUnassignedOwner(item.owner)
                ? unassignedLabel
                : item.owner.trimmingCharacters(in: .whitespacesAndNewlines)
            if counts[owner] == nil {
                order.append(owner)
            }
            counts[owner, default: 0] += 1
        }
        let breakdown = order.map { owner -> String in
            let count = counts[owner] ?? 0
            return isEnglish ? "\(owner) (\(count))" : "\(owner) \(count) 項"
        }.joined(separator: isEnglish ? ", " : "、")
        return isEnglish
            ? "Total \(actionItems.count) follow-up item(s): \(breakdown)"
            : "共 \(actionItems.count) 項跟進待辦：\(breakdown)"
    }

    private static func priorityBadgeStyle(_ priority: String) -> (bg: String, fg: String) {
        switch priority.lowercased() {
        case "high":
            return ("#fee2e2", "#991b1b")
        case "low":
            return ("#f1f5f9", "#475569")
        default:
            return ("#fef3c7", "#92400e")
        }
    }

    private static func englishFollowUpStatusLabel(_ partition: FollowUpPartition) -> String {
        let openMine = partition.myFollowUps.filter { $0.status.lowercased() != "done" }.count + partition.myOpenQuestions.count
        let openOthers = partition.othersFollowUps.filter { $0.status.lowercased() != "done" }.count + partition.othersOpenQuestions.count
        if openMine > 0 && openOthers > 0 { return "Shared Follow-ups" }
        if openMine > 0 { return "Action Needed" }
        if openOthers > 0 { return "Awaiting Others" }
        return "Informational / Closed"
    }

    // MARK: - Chinese Recap Rendering (Plain Text & HTML)

    private static func renderChinesePlainTextRecap(
        minutes: MeetingMinutesDocument,
        driveURL: String?,
        notionURL: String?,
        meetingApp: String,
        sourceTag: String,
        ownerAliases: [String]
    ) -> String {
        let title = minutes.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "會議紀要"
            : minutes.metadata.title
        let date = minutes.metadata.date.trimmingCharacters(in: .whitespacesAndNewlines)
        let time = minutes.metadata.time?.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = cleanDisplayDuration(minutes.metadata.duration)
        let followUps = MinutesMarkdownRenderer.partitionFollowUps(minutes: minutes, ownerAliases: ownerAliases)
        let sortedActions = sortedActionItems(minutes.actionItems)
        let coreBullets = buildCoreHighlightBullets(from: minutes, isEnglish: false)
        let participants = resolveParticipantsDisplay(from: minutes, isEnglish: false)
        let sourceLabel = (!meetingApp.isEmpty || !sourceTag.isEmpty)
            ? MinutesMarkdownRenderer.resolveMeetingSourceLabel(meetingApp: meetingApp, sourceTag: sourceTag)
            : nil

        var lines: [String] = []
        lines.append("【會議紀要 Recap】\(title)")
        var metaLineParts: [String] = []
        if !date.isEmpty {
            if let time, !time.isEmpty {
                metaLineParts.append("日期時間：\(date) \(time) (HKT)")
            } else {
                metaLineParts.append("日期：\(date)")
            }
        }
        if let duration {
            metaLineParts.append("時長：\(duration)")
        }
        if let sourceLabel {
            metaLineParts.append("來源：\(sourceLabel)")
        }
        metaLineParts.append("跟進狀態：\(followUps.followUpStatus)")
        if let nextDate = followUps.nextFollowUpDate {
            metaLineParts.append("下次追蹤日：\(nextDate)")
        }
        lines.append(metaLineParts.joined(separator: " ｜ "))
        if let participants {
            lines.append("\(participants.label)：\(participants.value)")
        }
        lines.append("概覽統計：核心議題 \(minutes.topics.count) ｜ 重要決議 \(minutes.decisions.count) ｜ Follow-up \(sortedActions.count) ｜ 待確認 \(minutes.openQuestions.count) ｜ 風險 \(minutes.risks.count)")
        if let drive = driveURL?.trimmingCharacters(in: .whitespacesAndNewlines), !drive.isEmpty {
            lines.append("錄音檔雲端連結（僅保留連結）：\(drive)")
        }
        if let notion = notionURL?.trimmingCharacters(in: .whitespacesAndNewlines), !notion.isEmpty {
            lines.append("Notion 完整紀要：\(notion)")
        }

        lines.append("")
        lines.append("1. 會議核心內容重點（Core Highlights）")
        lines.append("----------------------------------------")
        let exec = minutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !exec.isEmpty {
            lines.append("總覽：\(exec)")
            lines.append("")
        }
        if coreBullets.isEmpty {
            lines.append("• （無額外重點摘要）")
        } else {
            for bullet in coreBullets {
                lines.append("• \(bullet)")
            }
        }

        lines.append("")
        lines.append("2. 後續跟進事項（Follow-up & Action Items）")
        lines.append("----------------------------------------")
        if sortedActions.isEmpty {
            lines.append("• 本次會議無新增指派之待辦事項。")
        } else {
            if let ownerSummary = ownerSummaryLine(actionItems: sortedActions, isEnglish: false) {
                lines.append(ownerSummary)
            }
            for item in sortedActions {
                let box = item.status.lowercased() == "done" ? "[x]" : "[ ]"
                let idPart = item.id.isEmpty ? "" : "[\(item.id)] "
                let owner = MinutesMarkdownRenderer.isUnassignedOwner(item.owner) ? "待確認負責人" : item.owner
                lines.append("\(box) \(idPart)[\(owner)] \(item.task)\(MinutesMarkdownRenderer.formatActionDetailsSuffix(item))")
            }
        }

        if !minutes.nextSteps.isEmpty {
            lines.append("")
            lines.append("下一步行動計畫（Next Steps）：")
            for (idx, step) in minutes.nextSteps.enumerated() where !step.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append("  \(idx + 1). \(step)")
            }
        }

        lines.append("")
        lines.append("3. 重要決議與依據（Key Decisions）")
        lines.append("----------------------------------------")
        if minutes.decisions.isEmpty {
            lines.append("• 本次會議未記錄正式決議。")
        } else {
            for decision in minutes.decisions {
                let idLabel = decision.id.isEmpty ? "DEC" : decision.id
                var details: [String] = []
                if let owner = decision.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    details.append("負責人：\(owner)")
                }
                if let rationale = decision.rationale?.trimmingCharacters(in: .whitespacesAndNewlines), !rationale.isEmpty {
                    details.append("依據：\(rationale)")
                }
                let suffix = details.isEmpty ? "" : "（\(details.joined(separator: "｜"))）"
                lines.append("• [\(idLabel)] \(decision.decision)\(suffix)")
            }
        }

        if !minutes.openQuestions.isEmpty {
            lines.append("")
            lines.append("4. 待確認問題與影響（Open Questions）")
            lines.append("----------------------------------------")
            for q in minutes.openQuestions {
                var details: [String] = []
                if let owner = q.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    details.append("待回覆：\(owner)")
                }
                if let impact = q.impact?.trimmingCharacters(in: .whitespacesAndNewlines), !impact.isEmpty {
                    details.append("影響：\(impact)")
                }
                let suffix = details.isEmpty ? "" : "（\(details.joined(separator: "｜"))）"
                lines.append("• \(q.question)\(suffix)")
            }
        }

        if !minutes.risks.isEmpty {
            lines.append("")
            lines.append("5. 風險、阻礙與緩解措施（Risks & Blockers）")
            lines.append("----------------------------------------")
            for r in minutes.risks {
                let sev = MinutesMarkdownRenderer.translateSeverity(r.severity)
                let mitigation = r.mitigation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? r.mitigation!
                    : "待評估"
                lines.append("• [嚴重度：\(sev)] \(r.risk)（緩解措施：\(mitigation)）")
            }
        }

        if !minutes.topics.isEmpty {
            lines.append("")
            lines.append("6. 各議題詳細討論紀要（Discussion Topics）")
            lines.append("----------------------------------------")
            for (idx, topic) in minutes.topics.enumerated() {
                let speakers = topic.speakers.isEmpty ? "" : "（發言：\(topic.speakers.joined(separator: "、"))）"
                let topicTitle = topic.title.isEmpty ? "討論議題 \(idx + 1)" : topic.title
                lines.append("\(idx + 1)) \(topicTitle)\(speakers)")
                if !topic.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.append("   \(topic.summary)")
                }
                for kp in topic.keyPoints where !kp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.append("   • \(kp)")
                }
            }
        }

        if let vb = minutes.visualBrief {
            lines.append("")
            lines.append("7. 展示畫面重點摘要（Visual Brief）")
            lines.append("----------------------------------------")
            if !vb.overview.isEmpty {
                lines.append(vb.overview)
            }
            for detail in vb.screenOnlyDetails where !detail.isEmpty {
                lines.append("• [畫面細節] \(detail)")
            }
            for slide in vb.slideHighlights {
                let ts = slide.timestamp.isEmpty ? "" : "[\(slide.timestamp)] "
                lines.append("• \(ts)\(slide.slideTitle)：\(slide.visualContent)")
            }
            for imp in vb.visualActionImplications where !imp.isEmpty {
                lines.append("• [畫面後續確認] \(imp)")
            }
        }

        return TraditionalChineseNormalizer.normalize(lines.joined(separator: "\n"))
    }

    private static func renderChineseHTMLSection(
        minutes: MeetingMinutesDocument,
        driveURL: String?,
        notionURL: String?,
        meetingApp: String,
        sourceTag: String,
        ownerAliases: [String]
    ) -> String {
        let title = escapeHTML(minutes.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "會議紀要" : minutes.metadata.title)
        let date = escapeHTML(minutes.metadata.date)
        let time = minutes.metadata.time?.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = cleanDisplayDuration(minutes.metadata.duration)
        let followUps = MinutesMarkdownRenderer.partitionFollowUps(minutes: minutes, ownerAliases: ownerAliases)
        let sortedActions = sortedActionItems(minutes.actionItems)
        let coreBullets = buildCoreHighlightBullets(from: minutes, isEnglish: false)
        let participants = resolveParticipantsDisplay(from: minutes, isEnglish: false)
        let sourceLabel = (!meetingApp.isEmpty || !sourceTag.isEmpty)
            ? MinutesMarkdownRenderer.resolveMeetingSourceLabel(meetingApp: meetingApp, sourceTag: sourceTag)
            : nil

        var metaItems: [String] = []
        if !date.isEmpty {
            if let time, !time.isEmpty {
                metaItems.append("<strong>日期時間：</strong>\(date) \(escapeHTML(time)) (HKT)")
            } else {
                metaItems.append("<strong>會議日期：</strong>\(date)")
            }
        }
        if let duration {
            metaItems.append("<strong>時長：</strong>\(escapeHTML(duration))")
        }
        if let sourceLabel {
            metaItems.append("<strong>來源：</strong>\(escapeHTML(sourceLabel))")
        }
        metaItems.append("<strong>跟進狀態：</strong>\(escapeHTML(followUps.followUpStatus))")
        if let nextDate = followUps.nextFollowUpDate {
            metaItems.append("<strong>下次追蹤日：</strong>\(escapeHTML(nextDate))")
        }
        if let participants {
            metaItems.append("<strong>\(escapeHTML(participants.label))：</strong>\(escapeHTML(participants.value))")
        }

        var html = """
        <div style="border: 1px solid #e2e8f0; border-radius: 12px; padding: 18px 20px; background: #f8fafc; margin-bottom: 20px;">
          <div style="font-size: 11px; font-weight: 700; letter-spacing: 0.08em; color: #2563eb; text-transform: uppercase; margin-bottom: 6px;">MEETING RECAP · 會議紀要</div>
          <h1 style="margin: 0 0 10px 0; font-size: 22px; line-height: 1.3; color: #0f172a;">\(title)</h1>
          <p style="margin: 0 0 10px 0; font-size: 13px; color: #475569; line-height: 1.6;">\(metaItems.joined(separator: " &nbsp;｜&nbsp; "))</p>
          <div style="font-size: 12px; color: #334155; background: #ffffff; border: 1px solid #e2e8f0; border-radius: 8px; padding: 8px 12px;">
            <strong>概覽：</strong>核心議題 \(minutes.topics.count) &nbsp;·&nbsp; 重要決議 \(minutes.decisions.count) &nbsp;·&nbsp; Follow-up 待辦 \(sortedActions.count) &nbsp;·&nbsp; 待確認 \(minutes.openQuestions.count) &nbsp;·&nbsp; 風險阻礙 \(minutes.risks.count)
          </div>
        """

        var linkTags: [String] = []
        if let drive = driveURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !drive.isEmpty,
           let u = URL(string: drive), u.scheme?.lowercased() == "https", !(u.host ?? "").isEmpty {
            let escaped = escapeHTML(drive)
            linkTags.append("<strong>錄音雲端連結：</strong><a href=\"\(escaped)\" style=\"color: #2563eb;\">開啟錄音檔</a>")
        }
        if let notion = notionURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !notion.isEmpty,
           let u = URL(string: notion), u.scheme?.lowercased() == "https", !(u.host ?? "").isEmpty {
            let escaped = escapeHTML(notion)
            linkTags.append("<strong>Notion 完整紀要：</strong><a href=\"\(escaped)\" style=\"color: #2563eb;\">開啟 Notion 頁面</a>")
        }
        if !linkTags.isEmpty {
            html += "<p style=\"margin: 10px 0 0 0; font-size: 13px; color: #334155;\">\(linkTags.joined(separator: " &nbsp;｜&nbsp; "))</p>"
        }
        html += "</div>"

        // 1. Core Highlights (Bullet Points)
        html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">📌 會議核心內容重點</h2>"
        let exec = minutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !exec.isEmpty {
            let execHTML = escapeHTML(exec).replacingOccurrences(of: "\n", with: "<br/>")
            html += """
            <div style="background: #f0f9ff; border-left: 4px solid #0284c7; padding: 12px 14px; border-radius: 6px; margin-bottom: 12px; font-size: 14px; color: #0f172a;">
              <strong>會議總覽：</strong>\(execHTML)
            </div>
            """
        }
        if !coreBullets.isEmpty {
            html += "<ul style=\"margin: 6px 0 16px 0; padding-left: 20px; font-size: 14px;\">"
            for bullet in coreBullets {
                html += "<li style=\"margin-bottom: 6px;\">\(escapeHTML(bullet))</li>"
            }
            html += "</ul>"
        }

        // 2. Follow-ups & Action Items
        html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">✅ 後續跟進事項（Follow-up）</h2>"
        if sortedActions.isEmpty {
            html += "<p style=\"font-size: 14px; color: #64748b;\">本次會議無新增指派之待辦事項。</p>"
        } else {
            if let ownerSummary = ownerSummaryLine(actionItems: sortedActions, isEnglish: false) {
                html += "<p style=\"margin: 0 0 10px 0; font-size: 13px; color: #475569;\">\(escapeHTML(ownerSummary))</p>"
            }
            html += """
            <table style="width: 100%; border-collapse: collapse; font-size: 13px; margin-bottom: 14px;">
              <thead>
                <tr style="background: #f1f5f9; text-align: left;">
                  <th style="padding: 8px 10px; border: 1px solid #e2e8f0; width: 100px;">負責人</th>
                  <th style="padding: 8px 10px; border: 1px solid #e2e8f0;">跟進事項與背景說明</th>
                  <th style="padding: 8px 10px; border: 1px solid #e2e8f0; width: 92px;">期限</th>
                  <th style="padding: 8px 10px; border: 1px solid #e2e8f0; width: 68px;">優先級</th>
                  <th style="padding: 8px 10px; border: 1px solid #e2e8f0; width: 72px;">狀態</th>
                </tr>
              </thead>
              <tbody>
            """
            for item in sortedActions {
                let owner = MinutesMarkdownRenderer.isUnassignedOwner(item.owner) ? "待確認" : item.owner
                let idTag = item.id.isEmpty ? "" : "<span style=\"color: #64748b; font-size: 12px;\">[\(escapeHTML(item.id))]</span> "
                let contextHTML: String
                if let ctx = item.context?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
                    contextHTML = "<div style=\"font-size: 12px; color: #64748b; margin-top: 3px;\">備註：\(escapeHTML(ctx))</div>"
                } else {
                    contextHTML = ""
                }
                let due = (item.dueDate?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? item.dueDate! : "待定"
                let prioText = MinutesMarkdownRenderer.translatePriority(item.priority)
                let prioColors = priorityBadgeStyle(item.priority)
                let statusText = MinutesMarkdownRenderer.translateStatus(item.status)
                html += """
                <tr>
                  <td style="padding: 8px 10px; border: 1px solid #e2e8f0; vertical-align: top; font-weight: 600;">\(escapeHTML(owner))</td>
                  <td style="padding: 8px 10px; border: 1px solid #e2e8f0; vertical-align: top;">\(idTag)\(escapeHTML(item.task))\(contextHTML)</td>
                  <td style="padding: 8px 10px; border: 1px solid #e2e8f0; vertical-align: top; white-space: nowrap;">\(escapeHTML(due))</td>
                  <td style="padding: 8px 10px; border: 1px solid #e2e8f0; vertical-align: top; text-align: center;">
                    <span style="display: inline-block; padding: 2px 8px; border-radius: 999px; font-size: 12px; font-weight: 600; background: \(prioColors.bg); color: \(prioColors.fg);">\(escapeHTML(prioText))</span>
                  </td>
                  <td style="padding: 8px 10px; border: 1px solid #e2e8f0; vertical-align: top; white-space: nowrap; color: #334155;">\(escapeHTML(statusText))</td>
                </tr>
                """
            }
            html += "</tbody></table>"
        }

        if !minutes.nextSteps.isEmpty {
            html += "<h3 style=\"font-size: 14px; color: #0f172a; margin: 14px 0 6px 0;\">➡️ 下一步行動計畫</h3><ol style=\"margin: 4px 0 14px 0; padding-left: 20px; font-size: 14px;\">"
            for step in minutes.nextSteps where !step.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                html += "<li style=\"margin-bottom: 5px;\">\(escapeHTML(step))</li>"
            }
            html += "</ol>"
        }

        // 3. Key Decisions & Rationale
        html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">🎯 重要決議與依據</h2>"
        if minutes.decisions.isEmpty {
            html += "<p style=\"font-size: 14px; color: #64748b;\">本次會議未記錄正式決議。</p>"
        } else {
            html += "<ul style=\"margin: 6px 0 14px 0; padding-left: 20px; font-size: 14px;\">"
            for decision in minutes.decisions {
                let idLabel = decision.id.isEmpty ? "DEC" : decision.id
                var subParts: [String] = []
                if let owner = decision.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    subParts.append("負責：\(escapeHTML(owner))")
                }
                if let rationale = decision.rationale?.trimmingCharacters(in: .whitespacesAndNewlines), !rationale.isEmpty {
                    subParts.append("依據：\(escapeHTML(rationale))")
                }
                let subLine = subParts.isEmpty ? "" : "<div style=\"font-size: 12px; color: #64748b; margin-top: 2px;\">\(subParts.joined(separator: " ｜ "))</div>"
                html += "<li style=\"margin-bottom: 8px;\"><strong>[\(escapeHTML(idLabel))]</strong> \(escapeHTML(decision.decision))\(subLine)</li>"
            }
            html += "</ul>"
        }

        // 4. Open Questions
        if !minutes.openQuestions.isEmpty {
            html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">❓ 待確認事項與影響</h2><ul style=\"margin: 6px 0 14px 0; padding-left: 20px; font-size: 14px;\">"
            for q in minutes.openQuestions {
                var meta: [String] = []
                if let owner = q.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    meta.append("待回覆：\(escapeHTML(owner))")
                }
                if let impact = q.impact?.trimmingCharacters(in: .whitespacesAndNewlines), !impact.isEmpty {
                    meta.append("潛在影響：\(escapeHTML(impact))")
                }
                let sub = meta.isEmpty ? "" : "<div style=\"font-size: 12px; color: #64748b; margin-top: 2px;\">\(meta.joined(separator: " ｜ "))</div>"
                html += "<li style=\"margin-bottom: 8px;\">\(escapeHTML(q.question))\(sub)</li>"
            }
            html += "</ul>"
        }

        // 5. Risks & Mitigations
        if !minutes.risks.isEmpty {
            html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">⚠️ 風險、阻礙與緩解措施</h2><ul style=\"margin: 6px 0 14px 0; padding-left: 20px; font-size: 14px;\">"
            for r in minutes.risks {
                let sevText = MinutesMarkdownRenderer.translateSeverity(r.severity)
                let colors = priorityBadgeStyle(r.severity)
                let mitigation = r.mitigation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? r.mitigation!
                    : "待評估"
                html += """
                <li style="margin-bottom: 8px;">
                  <span style="display: inline-block; padding: 1px 7px; border-radius: 999px; font-size: 11px; font-weight: 600; background: \(colors.bg); color: \(colors.fg); margin-right: 6px;">嚴重度：\(escapeHTML(sevText))</span>
                  \(escapeHTML(r.risk))
                  <div style="font-size: 12px; color: #64748b; margin-top: 2px;">緩解措施：\(escapeHTML(mitigation))</div>
                </li>
                """
            }
            html += "</ul>"
        }

        // 6. Detailed Discussion Topics
        if !minutes.topics.isEmpty {
            html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">💬 各議題詳細討論重點</h2>"
            for (idx, topic) in minutes.topics.enumerated() {
                let topicTitle = topic.title.isEmpty ? "討論議題 \(idx + 1)" : topic.title
                let speakersHTML = topic.speakers.isEmpty
                    ? ""
                    : " <span style=\"font-size: 12px; font-weight: 400; color: #64748b;\">（發言：\(escapeHTML(topic.speakers.joined(separator: "、")))）</span>"
                html += "<div style=\"margin-bottom: 14px;\"><h3 style=\"font-size: 14px; color: #1e293b; margin: 0 0 4px 0;\">\(idx + 1). \(escapeHTML(topicTitle))\(speakersHTML)</h3>"
                if !topic.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    html += "<p style=\"margin: 0 0 6px 0; font-size: 13px; color: #475569;\">\(escapeHTML(topic.summary))</p>"
                }
                let validPoints = topic.keyPoints.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !validPoints.isEmpty {
                    html += "<ul style=\"margin: 0; padding-left: 20px; font-size: 13px;\">"
                    for kp in validPoints {
                        html += "<li style=\"margin-bottom: 4px;\">\(escapeHTML(kp))</li>"
                    }
                    html += "</ul>"
                }
                html += "</div>"
            }
        }

        // 7. Visual Presentation Brief (if captured)
        if let vb = minutes.visualBrief {
            html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">🖥️ 展示畫面重點摘要（Visual Brief）</h2>"
            if !vb.overview.isEmpty {
                html += "<p style=\"font-size: 14px; margin: 0 0 8px 0;\">\(escapeHTML(vb.overview))</p>"
            }
            if !vb.screenOnlyDetails.isEmpty {
                html += "<p style=\"font-size: 13px; font-weight: 600; margin: 8px 0 4px 0;\">畫面上有但口頭未詳述之細節：</p><ul style=\"margin: 0 0 10px 0; padding-left: 20px; font-size: 13px;\">"
                for detail in vb.screenOnlyDetails where !detail.isEmpty {
                    html += "<li style=\"margin-bottom: 4px;\">\(escapeHTML(detail))</li>"
                }
                html += "</ul>"
            }
            if !vb.slideHighlights.isEmpty {
                html += "<ul style=\"margin: 0 0 10px 0; padding-left: 20px; font-size: 13px;\">"
                for slide in vb.slideHighlights {
                    let ts = slide.timestamp.isEmpty ? "" : "[\(escapeHTML(slide.timestamp))] "
                    html += "<li style=\"margin-bottom: 5px;\"><strong>\(ts)\(escapeHTML(slide.slideTitle))：</strong>\(escapeHTML(slide.visualContent))</li>"
                }
                html += "</ul>"
            }
            if !vb.visualActionImplications.isEmpty {
                html += "<p style=\"font-size: 13px; font-weight: 600; margin: 8px 0 4px 0;\">畫面延伸之確認建議：</p><ul style=\"margin: 0; padding-left: 20px; font-size: 13px;\">"
                for item in vb.visualActionImplications where !item.isEmpty {
                    html += "<li style=\"margin-bottom: 4px;\">\(escapeHTML(item))</li>"
                }
                html += "</ul>"
            }
        }

        return html
    }

    // MARK: - English Recap Rendering (Plain Text & HTML)

    private static func renderEnglishPlainTextRecap(
        minutes: MeetingMinutesDocument,
        fallbackDate: String,
        fallbackTime: String?,
        fallbackDuration: String?,
        driveURL: String?,
        notionURL: String?,
        meetingApp: String,
        sourceTag: String,
        ownerAliases: [String],
        missingTranslationNotice: Bool
    ) -> String {
        let title = minutes.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Meeting Recap"
            : minutes.metadata.title
        let date = minutes.metadata.date.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? fallbackDate
            : minutes.metadata.date
        let time = (minutes.metadata.time?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? minutes.metadata.time
            : fallbackTime
        let duration = cleanDisplayDuration(minutes.metadata.duration) ?? cleanDisplayDuration(fallbackDuration)
        let followUps = MinutesMarkdownRenderer.partitionFollowUps(
            minutes: minutes,
            ownerAliases: ownerAliases,
            unassignedLabel: "Owner TBD"
        )
        let sortedActions = sortedActionItems(minutes.actionItems)
        let coreBullets = buildCoreHighlightBullets(from: minutes, isEnglish: true)
        let participants = resolveParticipantsDisplay(from: minutes, isEnglish: true)
        let sourceLabel = (!meetingApp.isEmpty || !sourceTag.isEmpty)
            ? MinutesMarkdownRenderer.resolveEnglishMeetingSourceLabel(meetingApp: meetingApp, sourceTag: sourceTag)
            : nil

        var lines: [String] = []
        if missingTranslationNotice {
            lines.append("[Note: English translation has not been generated for this recording yet. Displaying available structured minutes.]")
            lines.append("")
        }
        lines.append("[MEETING RECAP] \(title)")
        var metaParts: [String] = []
        if !date.isEmpty {
            if let time, !time.isEmpty {
                metaParts.append("Date & Time: \(date) \(time) (HKT)")
            } else {
                metaParts.append("Date: \(date)")
            }
        }
        if let duration {
            metaParts.append("Duration: \(duration)")
        }
        if let sourceLabel {
            metaParts.append("Source: \(sourceLabel)")
        }
        metaParts.append("Status: \(englishFollowUpStatusLabel(followUps))")
        if let nextDate = followUps.nextFollowUpDate {
            metaParts.append("Next Follow-up: \(nextDate)")
        }
        lines.append(metaParts.joined(separator: " | "))
        if let participants {
            lines.append("\(participants.label): \(participants.value)")
        }
        lines.append("Snapshot: Topics \(minutes.topics.count) | Decisions \(minutes.decisions.count) | Follow-ups \(sortedActions.count) | Open Questions \(minutes.openQuestions.count) | Risks \(minutes.risks.count)")
        if let drive = driveURL?.trimmingCharacters(in: .whitespacesAndNewlines), !drive.isEmpty {
            lines.append("Recording Link (Drive): \(drive)")
        }
        if let notion = notionURL?.trimmingCharacters(in: .whitespacesAndNewlines), !notion.isEmpty {
            lines.append("Full Minutes (Notion): \(notion)")
        }

        lines.append("")
        lines.append("1. Core Meeting Highlights & Key Takeaways")
        lines.append("----------------------------------------")
        let exec = minutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !exec.isEmpty {
            lines.append("Executive Summary: \(exec)")
            lines.append("")
        }
        if coreBullets.isEmpty {
            lines.append("• (No key highlights recorded)")
        } else {
            for bullet in coreBullets {
                lines.append("• \(bullet)")
            }
        }

        lines.append("")
        lines.append("2. Follow-ups & Action Items")
        lines.append("----------------------------------------")
        if sortedActions.isEmpty {
            lines.append("• No action items were assigned during this meeting.")
        } else {
            if let ownerSummary = ownerSummaryLine(actionItems: sortedActions, isEnglish: true) {
                lines.append(ownerSummary)
            }
            for item in sortedActions {
                let box = item.status.lowercased() == "done" ? "[x]" : "[ ]"
                let idPart = item.id.isEmpty ? "" : "[\(item.id)] "
                let owner = MinutesMarkdownRenderer.isUnassignedOwner(item.owner) ? "Unassigned" : item.owner
                lines.append("\(box) \(idPart)[\(owner)] \(item.task)\(MinutesMarkdownRenderer.formatEnglishActionDetailsSuffix(item))")
            }
        }

        if !minutes.nextSteps.isEmpty {
            lines.append("")
            lines.append("Next Steps:")
            for (idx, step) in minutes.nextSteps.enumerated() where !step.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append("  \(idx + 1). \(step)")
            }
        }

        lines.append("")
        lines.append("3. Key Decisions & Rationale")
        lines.append("----------------------------------------")
        if minutes.decisions.isEmpty {
            lines.append("• No formal decisions were recorded in this meeting.")
        } else {
            for decision in minutes.decisions {
                let idLabel = decision.id.isEmpty ? "DEC" : decision.id
                var details: [String] = []
                if let owner = decision.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    details.append("Owner: \(owner)")
                }
                if let rationale = decision.rationale?.trimmingCharacters(in: .whitespacesAndNewlines), !rationale.isEmpty {
                    details.append("Rationale: \(rationale)")
                }
                let suffix = details.isEmpty ? "" : " (\(details.joined(separator: " | ")))"
                lines.append("• [\(idLabel)] \(decision.decision)\(suffix)")
            }
        }

        if !minutes.openQuestions.isEmpty {
            lines.append("")
            lines.append("4. Open Questions & Pending Confirmations")
            lines.append("----------------------------------------")
            for q in minutes.openQuestions {
                var details: [String] = []
                if let owner = q.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    details.append("Owner: \(owner)")
                }
                if let impact = q.impact?.trimmingCharacters(in: .whitespacesAndNewlines), !impact.isEmpty {
                    details.append("Impact: \(impact)")
                }
                let suffix = details.isEmpty ? "" : " (\(details.joined(separator: " | ")))"
                lines.append("• \(q.question)\(suffix)")
            }
        }

        if !minutes.risks.isEmpty {
            lines.append("")
            lines.append("5. Risks, Blockers & Mitigations")
            lines.append("----------------------------------------")
            for r in minutes.risks {
                let sev = MinutesMarkdownRenderer.formatEnglishSeverity(r.severity)
                let mitigation = r.mitigation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? r.mitigation!
                    : "TBD"
                lines.append("• [Severity: \(sev)] \(r.risk) (Mitigation: \(mitigation))")
            }
        }

        if !minutes.topics.isEmpty {
            lines.append("")
            lines.append("6. Detailed Discussion by Topic")
            lines.append("----------------------------------------")
            for (idx, topic) in minutes.topics.enumerated() {
                let speakers = topic.speakers.isEmpty ? "" : " (Speakers: \(topic.speakers.joined(separator: ", ")))"
                let topicTitle = topic.title.isEmpty ? "Discussion Topic \(idx + 1)" : topic.title
                lines.append("\(idx + 1)) \(topicTitle)\(speakers)")
                if !topic.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.append("   \(topic.summary)")
                }
                for kp in topic.keyPoints where !kp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.append("   • \(kp)")
                }
            }
        }

        if let vb = minutes.visualBrief {
            lines.append("")
            lines.append("7. Visual / Presentation Highlights")
            lines.append("----------------------------------------")
            if !vb.overview.isEmpty {
                lines.append(vb.overview)
            }
            for detail in vb.screenOnlyDetails where !detail.isEmpty {
                lines.append("• [On-Screen Detail] \(detail)")
            }
            for slide in vb.slideHighlights {
                let ts = slide.timestamp.isEmpty ? "" : "[\(slide.timestamp)] "
                lines.append("• \(ts)\(slide.slideTitle): \(slide.visualContent)")
            }
            for imp in vb.visualActionImplications where !imp.isEmpty {
                lines.append("• [Visual Follow-up] \(imp)")
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func renderEnglishHTMLSection(
        minutes: MeetingMinutesDocument,
        fallbackDate: String,
        fallbackTime: String?,
        fallbackDuration: String?,
        driveURL: String?,
        notionURL: String?,
        meetingApp: String,
        sourceTag: String,
        ownerAliases: [String],
        missingTranslationNotice: Bool
    ) -> String {
        let title = escapeHTML(minutes.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Meeting Recap" : minutes.metadata.title)
        let date = escapeHTML(minutes.metadata.date.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallbackDate : minutes.metadata.date)
        let time = (minutes.metadata.time?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? minutes.metadata.time
            : fallbackTime
        let duration = cleanDisplayDuration(minutes.metadata.duration) ?? cleanDisplayDuration(fallbackDuration)
        let followUps = MinutesMarkdownRenderer.partitionFollowUps(
            minutes: minutes,
            ownerAliases: ownerAliases,
            unassignedLabel: "Owner TBD"
        )
        let sortedActions = sortedActionItems(minutes.actionItems)
        let coreBullets = buildCoreHighlightBullets(from: minutes, isEnglish: true)
        let participants = resolveParticipantsDisplay(from: minutes, isEnglish: true)
        let sourceLabel = (!meetingApp.isEmpty || !sourceTag.isEmpty)
            ? MinutesMarkdownRenderer.resolveEnglishMeetingSourceLabel(meetingApp: meetingApp, sourceTag: sourceTag)
            : nil

        var html = ""
        if missingTranslationNotice {
            html += """
            <div style="background: #fffbeb; border: 1px solid #fde68a; border-radius: 10px; padding: 12px 14px; margin-bottom: 14px; font-size: 13px; color: #92400e;">
              <strong>Note:</strong> English translation has not been generated yet for this recording. Generate the English version in Meeting Recorder to translate narrative text into English.
            </div>
            """
        }

        var metaItems: [String] = []
        if !date.isEmpty {
            if let time, !time.isEmpty {
                metaItems.append("<strong>Date &amp; Time:</strong> \(date) \(escapeHTML(time)) (HKT)")
            } else {
                metaItems.append("<strong>Date:</strong> \(date)")
            }
        }
        if let duration {
            metaItems.append("<strong>Duration:</strong> \(escapeHTML(duration))")
        }
        if let sourceLabel {
            metaItems.append("<strong>Source:</strong> \(escapeHTML(sourceLabel))")
        }
        metaItems.append("<strong>Status:</strong> \(escapeHTML(englishFollowUpStatusLabel(followUps)))")
        if let nextDate = followUps.nextFollowUpDate {
            metaItems.append("<strong>Next Follow-up:</strong> \(escapeHTML(nextDate))")
        }
        if let participants {
            metaItems.append("<strong>\(escapeHTML(participants.label)):</strong> \(escapeHTML(participants.value))")
        }

        html += """
        <div style="border: 1px solid #e2e8f0; border-radius: 12px; padding: 18px 20px; background: #f8fafc; margin-bottom: 20px;">
          <div style="font-size: 11px; font-weight: 700; letter-spacing: 0.08em; color: #0f766e; text-transform: uppercase; margin-bottom: 6px;">EXECUTIVE MEETING RECAP</div>
          <h1 style="margin: 0 0 10px 0; font-size: 22px; line-height: 1.3; color: #0f172a;">\(title)</h1>
          <p style="margin: 0 0 10px 0; font-size: 13px; color: #475569; line-height: 1.6;">\(metaItems.joined(separator: " &nbsp;|&nbsp; "))</p>
          <div style="font-size: 12px; color: #334155; background: #ffffff; border: 1px solid #e2e8f0; border-radius: 8px; padding: 8px 12px;">
            <strong>At a Glance:</strong> Topics \(minutes.topics.count) &nbsp;·&nbsp; Decisions \(minutes.decisions.count) &nbsp;·&nbsp; Follow-ups \(sortedActions.count) &nbsp;·&nbsp; Open Questions \(minutes.openQuestions.count) &nbsp;·&nbsp; Risks \(minutes.risks.count)
          </div>
        """

        var linkTags: [String] = []
        if let drive = driveURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !drive.isEmpty,
           let u = URL(string: drive), u.scheme?.lowercased() == "https", !(u.host ?? "").isEmpty {
            let escaped = escapeHTML(drive)
            linkTags.append("<strong>Recording:</strong> <a href=\"\(escaped)\" style=\"color: #0f766e;\">Open Drive Link</a>")
        }
        if let notion = notionURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !notion.isEmpty,
           let u = URL(string: notion), u.scheme?.lowercased() == "https", !(u.host ?? "").isEmpty {
            let escaped = escapeHTML(notion)
            linkTags.append("<strong>Full Minutes:</strong> <a href=\"\(escaped)\" style=\"color: #0f766e;\">Open Notion Page</a>")
        }
        if !linkTags.isEmpty {
            html += "<p style=\"margin: 10px 0 0 0; font-size: 13px; color: #334155;\">\(linkTags.joined(separator: " &nbsp;|&nbsp; "))</p>"
        }
        html += "</div>"

        // 1. Core Highlights
        html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">📌 Core Meeting Highlights &amp; Key Takeaways</h2>"
        let exec = minutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !exec.isEmpty {
            let execHTML = escapeHTML(exec).replacingOccurrences(of: "\n", with: "<br/>")
            html += """
            <div style="background: #f0fdfa; border-left: 4px solid #0d9488; padding: 12px 14px; border-radius: 6px; margin-bottom: 12px; font-size: 14px; color: #0f172a;">
              <strong>Executive Summary:</strong> \(execHTML)
            </div>
            """
        }
        if !coreBullets.isEmpty {
            html += "<ul style=\"margin: 6px 0 16px 0; padding-left: 20px; font-size: 14px;\">"
            for bullet in coreBullets {
                html += "<li style=\"margin-bottom: 6px;\">\(escapeHTML(bullet))</li>"
            }
            html += "</ul>"
        }

        // 2. Follow-ups & Action Items
        html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">✅ Follow-ups &amp; Action Items</h2>"
        if sortedActions.isEmpty {
            html += "<p style=\"font-size: 14px; color: #64748b;\">No action items were assigned during this meeting.</p>"
        } else {
            if let ownerSummary = ownerSummaryLine(actionItems: sortedActions, isEnglish: true) {
                html += "<p style=\"margin: 0 0 10px 0; font-size: 13px; color: #475569;\">\(escapeHTML(ownerSummary))</p>"
            }
            html += """
            <table style="width: 100%; border-collapse: collapse; font-size: 13px; margin-bottom: 14px;">
              <thead>
                <tr style="background: #f1f5f9; text-align: left;">
                  <th style="padding: 8px 10px; border: 1px solid #e2e8f0; width: 100px;">Owner</th>
                  <th style="padding: 8px 10px; border: 1px solid #e2e8f0;">Action Item &amp; Context</th>
                  <th style="padding: 8px 10px; border: 1px solid #e2e8f0; width: 92px;">Due Date</th>
                  <th style="padding: 8px 10px; border: 1px solid #e2e8f0; width: 74px;">Priority</th>
                  <th style="padding: 8px 10px; border: 1px solid #e2e8f0; width: 82px;">Status</th>
                </tr>
              </thead>
              <tbody>
            """
            for item in sortedActions {
                let owner = MinutesMarkdownRenderer.isUnassignedOwner(item.owner) ? "Unassigned" : item.owner
                let idTag = item.id.isEmpty ? "" : "<span style=\"color: #64748b; font-size: 12px;\">[\(escapeHTML(item.id))]</span> "
                let contextHTML: String
                if let ctx = item.context?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
                    contextHTML = "<div style=\"font-size: 12px; color: #64748b; margin-top: 3px;\">Context: \(escapeHTML(ctx))</div>"
                } else {
                    contextHTML = ""
                }
                let due = (item.dueDate?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? item.dueDate! : "TBD"
                let prioText = MinutesMarkdownRenderer.formatEnglishPriority(item.priority)
                let prioColors = priorityBadgeStyle(item.priority)
                let statusText = MinutesMarkdownRenderer.formatEnglishStatus(item.status)
                html += """
                <tr>
                  <td style="padding: 8px 10px; border: 1px solid #e2e8f0; vertical-align: top; font-weight: 600;">\(escapeHTML(owner))</td>
                  <td style="padding: 8px 10px; border: 1px solid #e2e8f0; vertical-align: top;">\(idTag)\(escapeHTML(item.task))\(contextHTML)</td>
                  <td style="padding: 8px 10px; border: 1px solid #e2e8f0; vertical-align: top; white-space: nowrap;">\(escapeHTML(due))</td>
                  <td style="padding: 8px 10px; border: 1px solid #e2e8f0; vertical-align: top; text-align: center;">
                    <span style="display: inline-block; padding: 2px 8px; border-radius: 999px; font-size: 12px; font-weight: 600; background: \(prioColors.bg); color: \(prioColors.fg);">\(escapeHTML(prioText))</span>
                  </td>
                  <td style="padding: 8px 10px; border: 1px solid #e2e8f0; vertical-align: top; white-space: nowrap; color: #334155;">\(escapeHTML(statusText))</td>
                </tr>
                """
            }
            html += "</tbody></table>"
        }

        if !minutes.nextSteps.isEmpty {
            html += "<h3 style=\"font-size: 14px; color: #0f172a; margin: 14px 0 6px 0;\">➡️ Next Steps</h3><ol style=\"margin: 4px 0 14px 0; padding-left: 20px; font-size: 14px;\">"
            for step in minutes.nextSteps where !step.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                html += "<li style=\"margin-bottom: 5px;\">\(escapeHTML(step))</li>"
            }
            html += "</ol>"
        }

        // 3. Key Decisions
        html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">🎯 Key Decisions &amp; Rationale</h2>"
        if minutes.decisions.isEmpty {
            html += "<p style=\"font-size: 14px; color: #64748b;\">No formal decisions were recorded in this meeting.</p>"
        } else {
            html += "<ul style=\"margin: 6px 0 14px 0; padding-left: 20px; font-size: 14px;\">"
            for decision in minutes.decisions {
                let idLabel = decision.id.isEmpty ? "DEC" : decision.id
                var subParts: [String] = []
                if let owner = decision.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    subParts.append("Owner: \(escapeHTML(owner))")
                }
                if let rationale = decision.rationale?.trimmingCharacters(in: .whitespacesAndNewlines), !rationale.isEmpty {
                    subParts.append("Rationale: \(escapeHTML(rationale))")
                }
                let subLine = subParts.isEmpty ? "" : "<div style=\"font-size: 12px; color: #64748b; margin-top: 2px;\">\(subParts.joined(separator: " | "))</div>"
                html += "<li style=\"margin-bottom: 8px;\"><strong>[\(escapeHTML(idLabel))]</strong> \(escapeHTML(decision.decision))\(subLine)</li>"
            }
            html += "</ul>"
        }

        // 4. Open Questions
        if !minutes.openQuestions.isEmpty {
            html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">❓ Open Questions &amp; Pending Confirmations</h2><ul style=\"margin: 6px 0 14px 0; padding-left: 20px; font-size: 14px;\">"
            for q in minutes.openQuestions {
                var meta: [String] = []
                if let owner = q.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    meta.append("Owner: \(escapeHTML(owner))")
                }
                if let impact = q.impact?.trimmingCharacters(in: .whitespacesAndNewlines), !impact.isEmpty {
                    meta.append("Impact: \(escapeHTML(impact))")
                }
                let sub = meta.isEmpty ? "" : "<div style=\"font-size: 12px; color: #64748b; margin-top: 2px;\">\(meta.joined(separator: " | "))</div>"
                html += "<li style=\"margin-bottom: 8px;\">\(escapeHTML(q.question))\(sub)</li>"
            }
            html += "</ul>"
        }

        // 5. Risks & Blockers
        if !minutes.risks.isEmpty {
            html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">⚠️ Risks, Blockers &amp; Mitigations</h2><ul style=\"margin: 6px 0 14px 0; padding-left: 20px; font-size: 14px;\">"
            for r in minutes.risks {
                let sevText = MinutesMarkdownRenderer.formatEnglishSeverity(r.severity)
                let colors = priorityBadgeStyle(r.severity)
                let mitigation = r.mitigation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? r.mitigation!
                    : "TBD"
                html += """
                <li style="margin-bottom: 8px;">
                  <span style="display: inline-block; padding: 1px 7px; border-radius: 999px; font-size: 11px; font-weight: 600; background: \(colors.bg); color: \(colors.fg); margin-right: 6px;">Severity: \(escapeHTML(sevText))</span>
                  \(escapeHTML(r.risk))
                  <div style="font-size: 12px; color: #64748b; margin-top: 2px;">Mitigation: \(escapeHTML(mitigation))</div>
                </li>
                """
            }
            html += "</ul>"
        }

        // 6. Detailed Discussion Topics
        if !minutes.topics.isEmpty {
            html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">💬 Detailed Discussion by Topic</h2>"
            for (idx, topic) in minutes.topics.enumerated() {
                let topicTitle = topic.title.isEmpty ? "Discussion Topic \(idx + 1)" : topic.title
                let speakersHTML = topic.speakers.isEmpty
                    ? ""
                    : " <span style=\"font-size: 12px; font-weight: 400; color: #64748b;\">(Speakers: \(escapeHTML(topic.speakers.joined(separator: ", "))))</span>"
                html += "<div style=\"margin-bottom: 14px;\"><h3 style=\"font-size: 14px; color: #1e293b; margin: 0 0 4px 0;\">\(idx + 1). \(escapeHTML(topicTitle))\(speakersHTML)</h3>"
                if !topic.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    html += "<p style=\"margin: 0 0 6px 0; font-size: 13px; color: #475569;\">\(escapeHTML(topic.summary))</p>"
                }
                let validPoints = topic.keyPoints.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !validPoints.isEmpty {
                    html += "<ul style=\"margin: 0; padding-left: 20px; font-size: 13px;\">"
                    for kp in validPoints {
                        html += "<li style=\"margin-bottom: 4px;\">\(escapeHTML(kp))</li>"
                    }
                    html += "</ul>"
                }
                html += "</div>"
            }
        }

        // 7. Visual Brief
        if let vb = minutes.visualBrief {
            html += "<h2 style=\"font-size: 16px; color: #0f172a; border-bottom: 2px solid #e2e8f0; padding-bottom: 6px; margin: 22px 0 12px 0;\">🖥️ Visual / Presentation Highlights</h2>"
            if !vb.overview.isEmpty {
                html += "<p style=\"font-size: 14px; margin: 0 0 8px 0;\">\(escapeHTML(vb.overview))</p>"
            }
            if !vb.screenOnlyDetails.isEmpty {
                html += "<p style=\"font-size: 13px; font-weight: 600; margin: 8px 0 4px 0;\">On-Screen Details Not Fully Spoken:</p><ul style=\"margin: 0 0 10px 0; padding-left: 20px; font-size: 13px;\">"
                for detail in vb.screenOnlyDetails where !detail.isEmpty {
                    html += "<li style=\"margin-bottom: 4px;\">\(escapeHTML(detail))</li>"
                }
                html += "</ul>"
            }
            if !vb.slideHighlights.isEmpty {
                html += "<ul style=\"margin: 0 0 10px 0; padding-left: 20px; font-size: 13px;\">"
                for slide in vb.slideHighlights {
                    let ts = slide.timestamp.isEmpty ? "" : "[\(escapeHTML(slide.timestamp))] "
                    html += "<li style=\"margin-bottom: 5px;\"><strong>\(ts)\(escapeHTML(slide.slideTitle)):</strong> \(escapeHTML(slide.visualContent))</li>"
                }
                html += "</ul>"
            }
            if !vb.visualActionImplications.isEmpty {
                html += "<p style=\"font-size: 13px; font-weight: 600; margin: 8px 0 4px 0;\">Visual Follow-up Checks:</p><ul style=\"margin: 0; padding-left: 20px; font-size: 13px;\">"
                for item in vb.visualActionImplications where !item.isEmpty {
                    html += "<li style=\"margin-bottom: 4px;\">\(escapeHTML(item))</li>"
                }
                html += "</ul>"
            }
        }

        return html
    }

    public static func encodeRFC2047HeaderValue(_ value: String) -> String {
        let sanitized = value
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        if sanitized.unicodeScalars.allSatisfy({ $0.isASCII }) {
            return sanitized
        }
        let base64 = Data(sanitized.utf8).base64EncodedString()
        return "=?UTF-8?B?\(base64)?="
    }

    public static func buildRFC5322Message(
        fromName: String,
        fromEmail: String,
        to: [String],
        cc: [String],
        subject: String,
        plainTextBody: String,
        htmlBody: String,
        attachmentFileName: String?,
        attachmentData: Data?,
        messageIDDomain: String = "meetingrecorder.local",
        date: Date = Date()
    ) -> String {
        let mixedBoundary = "----=_Mixed_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let altBoundary = "----=_Alt_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        let cleanName = fromName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fromHeader: String
        if cleanName.isEmpty {
            fromHeader = "<\(fromEmail)>"
        } else {
            fromHeader = "\(encodeRFC2047HeaderValue(cleanName)) <\(fromEmail)>"
        }

        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        dateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"

        var headers: [String] = [
            "Date: \(dateFormatter.string(from: date))",
            "Message-ID: <\(UUID().uuidString)@\(messageIDDomain)>",
            "From: \(fromHeader)",
            "To: \(to.joined(separator: ", "))"
        ]
        if !cc.isEmpty {
            headers.append("Cc: \(cc.joined(separator: ", "))")
        }
        headers.append("Subject: \(encodeRFC2047HeaderValue(subject))")
        headers.append("MIME-Version: 1.0")

        let hasAttachment = (attachmentFileName?.isEmpty == false) && (attachmentData != nil)
        if hasAttachment {
            headers.append("Content-Type: multipart/mixed; boundary=\"\(mixedBoundary)\"")
        } else {
            headers.append("Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"")
        }

        var parts: [String] = []
        parts.append(headers.joined(separator: "\r\n"))
        parts.append("")

        if hasAttachment {
            parts.append("--\(mixedBoundary)")
            parts.append("Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"")
            parts.append("")
        }

        parts.append("--\(altBoundary)")
        parts.append("Content-Type: text/plain; charset=UTF-8")
        parts.append("Content-Transfer-Encoding: base64")
        parts.append("")
        parts.append(wrapBase64(Data(plainTextBody.utf8).base64EncodedString()))

        parts.append("--\(altBoundary)")
        parts.append("Content-Type: text/html; charset=UTF-8")
        parts.append("Content-Transfer-Encoding: base64")
        parts.append("")
        parts.append(wrapBase64(Data(htmlBody.utf8).base64EncodedString()))
        parts.append("--\(altBoundary)--")

        if hasAttachment, let fileName = attachmentFileName, let data = attachmentData {
            let encodedName = encodeRFC2047HeaderValue(fileName)
            parts.append("--\(mixedBoundary)")
            parts.append("Content-Type: text/markdown; charset=UTF-8; name=\"\(encodedName)\"")
            parts.append("Content-Disposition: attachment; filename=\"\(encodedName)\"")
            parts.append("Content-Transfer-Encoding: base64")
            parts.append("")
            parts.append(wrapBase64(data.base64EncodedString()))
            parts.append("--\(mixedBoundary)--")
        }

        let joined = parts.joined(separator: "\r\n")
        return dotStuff(joined) + "\r\n.\r\n"
    }

    /// Builds a native RFC 5322 `.eml` draft with `X-Unsent: 1` so Apple Mail opens an editable
    /// compose window preserving full WebKit HTML layout (cards, tables, badges, spacing, and attachments).
    public static func buildUnsentDraftEML(
        to: [String],
        cc: [String] = [],
        subject: String,
        plainTextBody: String,
        htmlBody: String,
        attachmentFileName: String? = nil,
        attachmentData: Data? = nil,
        date: Date = Date()
    ) -> Data {
        let mixedBoundary = "----=_Mixed_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let altBoundary = "----=_Alt_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        dateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"

        var headers: [String] = [
            "X-Unsent: 1",
            "Date: \(dateFormatter.string(from: date))"
        ]
        let cleanTo = to.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !cleanTo.isEmpty {
            headers.append("To: \(cleanTo.joined(separator: ", "))")
        }
        let cleanCc = cc.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !cleanCc.isEmpty {
            headers.append("Cc: \(cleanCc.joined(separator: ", "))")
        }
        headers.append("Subject: \(encodeRFC2047HeaderValue(subject))")
        headers.append("MIME-Version: 1.0")

        let hasAttachment = (attachmentFileName?.isEmpty == false) && (attachmentData != nil)
        if hasAttachment {
            headers.append("Content-Type: multipart/mixed; boundary=\"\(mixedBoundary)\"")
        } else {
            headers.append("Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"")
        }

        var parts: [String] = []
        parts.append(headers.joined(separator: "\r\n"))
        parts.append("")

        if hasAttachment {
            parts.append("--\(mixedBoundary)")
            parts.append("Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"")
            parts.append("")
        }

        parts.append("--\(altBoundary)")
        parts.append("Content-Type: text/plain; charset=UTF-8")
        parts.append("Content-Transfer-Encoding: base64")
        parts.append("")
        parts.append(wrapBase64(Data(plainTextBody.utf8).base64EncodedString()))

        parts.append("--\(altBoundary)")
        parts.append("Content-Type: text/html; charset=UTF-8")
        parts.append("Content-Transfer-Encoding: base64")
        parts.append("")
        parts.append(wrapBase64(Data(htmlBody.utf8).base64EncodedString()))
        parts.append("--\(altBoundary)--")

        if hasAttachment, let fileName = attachmentFileName, let data = attachmentData {
            let encodedName = encodeRFC2047HeaderValue(fileName)
            parts.append("--\(mixedBoundary)")
            parts.append("Content-Type: text/markdown; charset=UTF-8; name=\"\(encodedName)\"")
            parts.append("Content-Disposition: attachment; filename=\"\(encodedName)\"")
            parts.append("Content-Transfer-Encoding: base64")
            parts.append("")
            parts.append(wrapBase64(data.base64EncodedString()))
            parts.append("--\(mixedBoundary)--")
        }

        let raw = parts.joined(separator: "\r\n") + "\r\n"
        return Data(raw.utf8)
    }

    public static func dotStuff(_ message: String) -> String {
        let normalizedCRLF = message
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalizedCRLF.components(separatedBy: "\n")
        return lines.map { line in
            line.hasPrefix(".") ? "." + line : line
        }.joined(separator: "\r\n")
    }

    private static func wrapBase64(_ base64: String, lineLength: Int = 76) -> String {
        guard !base64.isEmpty else { return "" }
        var result: [String] = []
        var idx = base64.startIndex
        while idx < base64.endIndex {
            let next = base64.index(idx, offsetBy: lineLength, limitedBy: base64.endIndex) ?? base64.endIndex
            result.append(String(base64[idx..<next]))
            idx = next
        }
        return result.joined(separator: "\r\n")
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// MARK: - SMTP Client State Machine

public final class SMTPClient: @unchecked Sendable {
    private let transportFactory: @Sendable () -> any SMTPTransport

    public init(transportFactory: @escaping @Sendable () -> any SMTPTransport = { NetworkSMTPTransport() }) {
        self.transportFactory = transportFactory
    }

    public func send(
        host: String,
        port: Int,
        tlsMode: SMTPTLSMode,
        username: String,
        password: String,
        fromEmail: String,
        recipients: [String],
        rawMessageDataBlock: String,
        ehloDomain: String = "localhost",
        timeoutSeconds: TimeInterval = 30
    ) async throws {
        let validFrom = try EmailAddressValidator.validate(fromEmail)
        let validRecipients = try recipients.map { try EmailAddressValidator.validate($0) }
        guard !validRecipients.isEmpty else {
            throw AppStoreError.invalidInput(uiText("請至少指定一位收件人電子郵件地址。"))
        }
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else {
            throw AppStoreError.invalidInput(uiText("尚未設定 SMTP 伺服器主機位址。"))
        }
        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUsername.isEmpty, !password.isEmpty else {
            throw AppStoreError.missingCredentials(uiText("尚未設定 SMTP 帳號或密碼，請先於設定中儲存。"))
        }

        let transport = transportFactory()

        do {
            try await transport.connect(
                host: cleanHost,
                port: port,
                tlsMode: tlsMode,
                timeoutSeconds: timeoutSeconds
            )

            var capabilities: [String]
            if tlsMode == .startTLS && !transport.didUpgradeDuringConnect {
                let greeting = try await transport.readResponse()
                guard greeting.code == 220 else {
                    throw AppStoreError.emailDeliveryFailed(uiText("SMTP 伺服器未回傳 220 就緒訊息（HTTP/SMTP {0}）。", greeting.code))
                }

                try await transport.sendCommand("EHLO \(sanitizeEHLODomain(ehloDomain))")
                let ehloBeforeTLS = try await transport.readResponse()
                guard ehloBeforeTLS.code == 250 else {
                    throw AppStoreError.emailDeliveryFailed(uiText("SMTP EHLO 指令遭拒（{0}）。", ehloBeforeTLS.code))
                }

                let supportsStartTLS = ehloBeforeTLS.lines.contains {
                    $0.localizedCaseInsensitiveContains("STARTTLS")
                }
                guard supportsStartTLS else {
                    throw AppStoreError.emailDeliveryFailed(uiText("此 SMTP 伺服器未宣告支援 STARTTLS 加密連線。"))
                }

                try await transport.sendCommand("STARTTLS")
                let startTLSResp = try await transport.readResponse()
                guard startTLSResp.code == 220 else {
                    throw AppStoreError.emailDeliveryFailed(uiText("SMTP STARTTLS 交握遭拒（{0}）。", startTLSResp.code))
                }
                try await transport.upgradeToTLSIfNeeded()

                try await transport.sendCommand("EHLO \(sanitizeEHLODomain(ehloDomain))")
                let ehloAfterTLS = try await transport.readResponse()
                guard ehloAfterTLS.code == 250 else {
                    throw AppStoreError.emailDeliveryFailed(uiText("TLS 升級後 EHLO 遭拒（{0}）。", ehloAfterTLS.code))
                }
                capabilities = ehloAfterTLS.lines
            } else {
                if !(tlsMode == .startTLS && transport.didUpgradeDuringConnect) {
                    let greeting = try await transport.readResponse()
                    guard greeting.code == 220 else {
                        throw AppStoreError.emailDeliveryFailed(uiText("SMTP 伺服器未回傳 220 就緒訊息（{0}）。", greeting.code))
                    }
                }
                try await transport.sendCommand("EHLO \(sanitizeEHLODomain(ehloDomain))")
                let ehloResp = try await transport.readResponse()
                guard ehloResp.code == 250 else {
                    throw AppStoreError.emailDeliveryFailed(uiText("SMTP EHLO 指令遭拒（{0}）。", ehloResp.code))
                }
                capabilities = ehloResp.lines
            }

            try await authenticate(
                transport: transport,
                capabilities: capabilities,
                username: cleanUsername,
                password: password
            )

            try await transport.sendCommand("MAIL FROM:<\(validFrom)>")
            let mailFromResp = try await transport.readResponse()
            guard mailFromResp.code == 250 else {
                throw AppStoreError.emailDeliveryFailed(uiText("寄件人地址遭 SMTP 伺服器拒絕（{0}）：{1}", mailFromResp.code, mailFromResp.rawText))
            }

            for rcpt in validRecipients {
                try await transport.sendCommand("RCPT TO:<\(rcpt)>")
                let rcptResp = try await transport.readResponse()
                guard rcptResp.code == 250 || rcptResp.code == 251 else {
                    throw AppStoreError.emailDeliveryFailed(uiText("收件人 {0} 遭 SMTP 伺服器拒絕（{1}）。", rcpt, rcptResp.code))
                }
            }

            try await transport.sendCommand("DATA")
            let dataResp = try await transport.readResponse()
            guard dataResp.code == 354 else {
                throw AppStoreError.emailDeliveryFailed(uiText("SMTP DATA 指令未獲 354 回應（{0}）。", dataResp.code))
            }

            try await transport.sendDataBlock(rawMessageDataBlock)
            let queuedResp = try await transport.readResponse()
            guard queuedResp.code == 250 else {
                throw AppStoreError.emailDeliveryFailed(uiText("SMTP 伺服器未能完成郵件傳送（{0}）。", queuedResp.code))
            }

            try? await transport.sendCommand("QUIT")
            _ = try? await transport.readResponse()
            await transport.close()
        } catch let error as AppStoreError {
            await transport.close()
            throw redactError(error, knownSecrets: [password])
        } catch {
            await transport.close()
            throw AppStoreError.emailDeliveryFailed(SecretRedactor.redact(error.localizedDescription, knownSecrets: [password]))
        }
    }

    private func authenticate(
        transport: any SMTPTransport,
        capabilities: [String],
        username: String,
        password: String
    ) async throws {
        let authLine = capabilities.first { line in
            let upper = line.uppercased()
            return upper.contains("AUTH ") || upper.contains("AUTH=")
        }?.uppercased() ?? ""

        let prefersPlain = authLine.contains("PLAIN") || !authLine.contains("LOGIN")
        if prefersPlain {
            let token = Data("\u{00}\(username)\u{00}\(password)".utf8).base64EncodedString()
            try await transport.sendCommand("AUTH PLAIN \(token)")
            let resp = try await transport.readResponse()
            if resp.code == 235 {
                return
            }
            if resp.code == 535 {
                throw AppStoreError.authenticationFailed(
                    provider: "SMTP",
                    statusCode: 535,
                    message: "SMTP 帳號或應用程式密碼驗證失敗，請檢查設定（Gmail / iCloud 建議使用應用程式專屬密碼）。"
                )
            }
            if !authLine.contains("LOGIN") {
                throw AppStoreError.emailDeliveryFailed(uiText("SMTP AUTH PLAIN 驗證失敗（{0}）。", resp.code))
            }
        }

        // AUTH LOGIN fallback / explicit LOGIN
        try await transport.sendCommand("AUTH LOGIN")
        let userPrompt = try await transport.readResponse()
        guard userPrompt.code == 334 else {
            throw AppStoreError.emailDeliveryFailed(uiText("SMTP AUTH LOGIN 流程異常（{0}）。", userPrompt.code))
        }
        try await transport.sendCommand(Data(username.utf8).base64EncodedString())
        let passPrompt = try await transport.readResponse()
        guard passPrompt.code == 334 else {
            throw AppStoreError.emailDeliveryFailed(uiText("SMTP AUTH LOGIN 密碼提示異常（{0}）。", passPrompt.code))
        }
        try await transport.sendCommand(Data(password.utf8).base64EncodedString())
        let authResp = try await transport.readResponse()
        if authResp.code == 535 {
            throw AppStoreError.authenticationFailed(
                provider: "SMTP",
                statusCode: 535,
                message: "SMTP 帳號或應用程式密碼驗證失敗，請檢查設定。"
            )
        }
        guard authResp.code == 235 else {
            throw AppStoreError.emailDeliveryFailed(uiText("SMTP 登入驗證失敗（{0}）。", authResp.code))
        }
    }

    private func sanitizeEHLODomain(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        return cleaned.isEmpty ? "localhost" : cleaned
    }

    private func redactError(_ error: AppStoreError, knownSecrets: [String]) -> AppStoreError {
        switch error {
        case .emailDeliveryFailed(let message):
            return .emailDeliveryFailed(SecretRedactor.redact(message, knownSecrets: knownSecrets))
        case .authenticationFailed(let provider, let code, let message):
            return .authenticationFailed(provider: provider, statusCode: code, message: SecretRedactor.redact(message, knownSecrets: knownSecrets))
        default:
            return error
        }
    }
}

// MARK: - Email Delivery Service (SMTP / Transactional API / System Mail Compose)

public final class EmailDeliveryService: @unchecked Sendable {
    private let httpTransport: any HTTPTransport
    private let smtpClient: SMTPClient

    public init(
        httpTransport: any HTTPTransport = URLSessionHTTPTransport(),
        smtpTransportFactory: @escaping @Sendable () -> any SMTPTransport = { NetworkSMTPTransport() }
    ) {
        self.httpTransport = httpTransport
        self.smtpClient = SMTPClient(transportFactory: smtpTransportFactory)
    }

    public func buildMailComposePayload(
        config: EmailDeliveryConfig,
        context: DeliveryContext,
        languageOverride: EmailRecapLanguage? = nil,
        subjectOverride: String? = nil,
        allowEmptyRecipients: Bool = false,
        includeLinks: Bool = true
    ) throws -> MailComposePayload {
        let validTo = try config.recipientEmails.map { try EmailAddressValidator.validate($0) }
        if !allowEmptyRecipients && validTo.isEmpty {
            throw AppStoreError.invalidInput(uiText("請至少填寫一位收件人電子郵件地址。"))
        }
        let validCC = try config.ccEmails.map { try EmailAddressValidator.validate($0) }
        let effectiveLanguage = languageOverride ?? config.recapLanguage
        let subject: String
        if let subjectOverride = subjectOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !subjectOverride.isEmpty {
            subject = subjectOverride
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
        } else {
            subject = EmailMIMEBuilder.renderSubject(
                template: config.subjectTemplate,
                title: context.title,
                englishTitle: context.englishMinutes?.metadata.title,
                date: context.date,
                language: effectiveLanguage
            )
        }

        let effectiveDriveURL = includeLinks ? context.driveURL : nil
        let effectiveNotionURL = includeLinks ? context.notionPageURL : nil

        let plainText = EmailMIMEBuilder.renderPlainTextBody(
            minutes: context.minutes,
            englishMinutes: context.englishMinutes,
            language: effectiveLanguage,
            driveURL: effectiveDriveURL,
            notionURL: effectiveNotionURL,
            meetingApp: context.meetingApp,
            sourceTag: context.sourceTag
        )
        let html = EmailMIMEBuilder.renderHTMLBody(
            minutes: context.minutes,
            englishMinutes: context.englishMinutes,
            language: effectiveLanguage,
            driveURL: effectiveDriveURL,
            notionURL: effectiveNotionURL,
            meetingApp: context.meetingApp,
            sourceTag: context.sourceTag
        )
        let attachmentURL: URL?
        if config.attachMarkdownFile {
            if effectiveLanguage == .chinese, let existingURL = context.minutesMarkdownFileURL {
                attachmentURL = existingURL
            } else {
                attachmentURL = writeTemporaryAttachmentMarkdown(
                    context: context,
                    language: effectiveLanguage,
                    driveURL: effectiveDriveURL,
                    notionURL: effectiveNotionURL
                ) ?? context.minutesMarkdownFileURL
            }
        } else {
            attachmentURL = nil
        }
        return MailComposePayload(
            to: validTo,
            cc: validCC,
            subject: subject,
            plainTextBody: plainText,
            htmlBody: html,
            attachmentURL: attachmentURL
        )
    }

    private func writeTemporaryAttachmentMarkdown(
        context: DeliveryContext,
        language: EmailRecapLanguage,
        driveURL: String?,
        notionURL: String?
    ) -> URL? {
        let md = EmailMIMEBuilder.renderAttachmentMarkdown(
            minutes: context.minutes,
            englishMinutes: context.englishMinutes,
            language: language,
            driveURL: driveURL,
            notionURL: notionURL,
            meetingApp: context.meetingApp,
            sourceTag: context.sourceTag
        )
        let stem = DeliveryHKTDate.yyyymmdd(fromISODate: context.date) + "_" + sanitizeAttachmentStem(context.title)
        let fileName = "\(stem)_\(language.attachmentSuffix).md"
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingRecorderMailAttachments", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(fileName, isDirectory: false)
            try md.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    public func deliver(
        config: EmailDeliveryConfig,
        context: DeliveryContext,
        keychain: any KeychainStoring
    ) async -> DeliveryDestinationResult {
        guard config.enabled else {
            return DeliveryDestinationResult(
                destination: .email,
                status: .skipped,
                summary: uiText("未啟用電子郵件傳送。")
            )
        }

        do {
            switch config.method {
            case .systemMailCompose:
                let payload = try buildMailComposePayload(config: config, context: context)
                return DeliveryDestinationResult(
                    destination: .email,
                    status: .composePrepared,
                    summary: uiText("已準備系統「郵件」草稿，準備寄給 {0}。", payload.to.joined(separator: "、")),
                    composePayload: payload
                )

            case .directSMTP:
                return try await deliverViaSMTP(config: config, context: context, keychain: keychain)

            case .transactionalAPI:
                return try await deliverViaTransactionalAPI(config: config, context: context, keychain: keychain)
            }
        } catch {
            let knownSecrets: [String] = [
                try? keychain.loadSecret(for: .emailSmtpPassword),
                try? keychain.loadSecret(for: .emailProviderApiKey)
            ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            let redacted = SecretRedactor.redact(error.localizedDescription, knownSecrets: knownSecrets)
            return DeliveryDestinationResult(
                destination: .email,
                status: .failed,
                summary: uiText("電子郵件傳送失敗。"),
                errorMessage: redacted
            )
        }
    }

    private func deliverViaSMTP(
        config: EmailDeliveryConfig,
        context: DeliveryContext,
        keychain: any KeychainStoring
    ) async throws -> DeliveryDestinationResult {
        let senderEmail = try EmailAddressValidator.validate(config.senderEmail)
        let to = try config.recipientEmails.map { try EmailAddressValidator.validate($0) }
        guard !to.isEmpty else {
            throw AppStoreError.invalidInput(uiText("請先設定至少一位收件人電子郵件。"))
        }
        let cc = try config.ccEmails.map { try EmailAddressValidator.validate($0) }
        let allRecipients = to + cc

        guard let password = try keychain.loadSecret(for: .emailSmtpPassword)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !password.isEmpty
        else {
            throw AppStoreError.missingCredentials(uiText("尚未於鑰匙圈儲存 SMTP 密碼，請先於設定中輸入。"))
        }

        let username = config.smtpUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? senderEmail
            : config.smtpUsername.trimmingCharacters(in: .whitespacesAndNewlines)

        let effectiveLanguage = config.recapLanguage
        let subject = EmailMIMEBuilder.renderSubject(
            template: config.subjectTemplate,
            title: context.title,
            englishTitle: context.englishMinutes?.metadata.title,
            date: context.date,
            language: effectiveLanguage
        )
        let plainText = EmailMIMEBuilder.renderPlainTextBody(
            minutes: context.minutes,
            englishMinutes: context.englishMinutes,
            language: effectiveLanguage,
            driveURL: context.driveURL,
            notionURL: context.notionPageURL,
            meetingApp: context.meetingApp,
            sourceTag: context.sourceTag
        )
        let html = EmailMIMEBuilder.renderHTMLBody(
            minutes: context.minutes,
            englishMinutes: context.englishMinutes,
            language: effectiveLanguage,
            driveURL: context.driveURL,
            notionURL: context.notionPageURL,
            meetingApp: context.meetingApp,
            sourceTag: context.sourceTag
        )

        var attachmentName: String?
        var attachmentData: Data?
        if config.attachMarkdownFile {
            let stem = DeliveryHKTDate.yyyymmdd(fromISODate: context.date) + "_" + sanitizeAttachmentStem(context.title)
            attachmentName = "\(stem)_\(effectiveLanguage.attachmentSuffix).md"
            if effectiveLanguage == .chinese,
               let url = context.minutesMarkdownFileURL,
               let fileData = try? Data(contentsOf: url) {
                attachmentData = fileData
            } else {
                let renderedMD = EmailMIMEBuilder.renderAttachmentMarkdown(
                    minutes: context.minutes,
                    englishMinutes: context.englishMinutes,
                    language: effectiveLanguage,
                    driveURL: context.driveURL,
                    notionURL: context.notionPageURL,
                    meetingApp: context.meetingApp,
                    sourceTag: context.sourceTag
                )
                attachmentData = Data(renderedMD.utf8)
            }
        }

        let rawMessage = EmailMIMEBuilder.buildRFC5322Message(
            fromName: config.senderName,
            fromEmail: senderEmail,
            to: to,
            cc: cc,
            subject: subject,
            plainTextBody: plainText,
            htmlBody: html,
            attachmentFileName: attachmentName,
            attachmentData: attachmentData
        )

        let tlsMode: SMTPTLSMode
        if !config.smtpUseTLS {
            tlsMode = .plain
        } else if config.smtpPort == 465 {
            tlsMode = .implicitTLS
        } else {
            tlsMode = .startTLS
        }

        try await smtpClient.send(
            host: config.smtpHost,
            port: config.smtpPort,
            tlsMode: tlsMode,
            username: username,
            password: password,
            fromEmail: senderEmail,
            recipients: allRecipients,
            rawMessageDataBlock: rawMessage
        )

        return DeliveryDestinationResult(
            destination: .email,
            status: .succeeded,
            summary: uiText("已透過 SMTP（{0}）寄送會議紀要給 {1}。", config.smtpHost, allRecipients.joined(separator: "、"))
        )
    }

    private func deliverViaTransactionalAPI(
        config: EmailDeliveryConfig,
        context: DeliveryContext,
        keychain: any KeychainStoring
    ) async throws -> DeliveryDestinationResult {
        let senderEmail = try EmailAddressValidator.validate(config.senderEmail)
        let to = try config.recipientEmails.map { try EmailAddressValidator.validate($0) }
        guard !to.isEmpty else {
            throw AppStoreError.invalidInput(uiText("請先設定至少一位收件人電子郵件。"))
        }
        let cc = try config.ccEmails.map { try EmailAddressValidator.validate($0) }

        guard let apiKey = try keychain.loadSecret(for: .emailProviderApiKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty
        else {
            throw AppStoreError.missingCredentials(uiText("尚未於鑰匙圈儲存郵件 API 金鑰，請先於設定中輸入。"))
        }

        let rawBase = config.transactionalBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? config.transactionalProvider.defaultBaseURL
            : config.transactionalBaseURL
        let baseURL = try URLSecurityValidator.validateHTTPSOrLoopback(rawBase)
        let trimmedBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let effectiveLanguage = config.recapLanguage
        let subject = EmailMIMEBuilder.renderSubject(
            template: config.subjectTemplate,
            title: context.title,
            englishTitle: context.englishMinutes?.metadata.title,
            date: context.date,
            language: effectiveLanguage
        )
        let plainText = EmailMIMEBuilder.renderPlainTextBody(
            minutes: context.minutes,
            englishMinutes: context.englishMinutes,
            language: effectiveLanguage,
            driveURL: context.driveURL,
            notionURL: context.notionPageURL,
            meetingApp: context.meetingApp,
            sourceTag: context.sourceTag
        )
        let html = EmailMIMEBuilder.renderHTMLBody(
            minutes: context.minutes,
            englishMinutes: context.englishMinutes,
            language: effectiveLanguage,
            driveURL: context.driveURL,
            notionURL: context.notionPageURL,
            meetingApp: context.meetingApp,
            sourceTag: context.sourceTag
        )

        let attachmentName = "\(DeliveryHKTDate.yyyymmdd(fromISODate: context.date))_\(sanitizeAttachmentStem(context.title))_\(effectiveLanguage.attachmentSuffix).md"
        let attachmentData: Data?
        if config.attachMarkdownFile {
            if effectiveLanguage == .chinese,
               let url = context.minutesMarkdownFileURL,
               let fileData = try? Data(contentsOf: url) {
                attachmentData = fileData
            } else {
                let renderedMD = EmailMIMEBuilder.renderAttachmentMarkdown(
                    minutes: context.minutes,
                    englishMinutes: context.englishMinutes,
                    language: effectiveLanguage,
                    driveURL: context.driveURL,
                    notionURL: context.notionPageURL,
                    meetingApp: context.meetingApp,
                    sourceTag: context.sourceTag
                )
                attachmentData = Data(renderedMD.utf8)
            }
        } else {
            attachmentData = nil
        }

        let request: URLRequest
        switch config.transactionalProvider {
        case .resend:
            guard let url = URL(string: "\(trimmedBase)/emails") else {
                throw AppStoreError.invalidInput(uiText("無效的 Resend API 網址。"))
            }
            let fromHeader = config.senderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? senderEmail
                : "\(config.senderName.trimmingCharacters(in: .whitespacesAndNewlines)) <\(senderEmail)>"
            var payload: [String: Any] = [
                "from": fromHeader,
                "to": to,
                "subject": subject,
                "text": plainText,
                "html": html
            ]
            if !cc.isEmpty {
                payload["cc"] = cc
            }
            if let attachmentData {
                payload["attachments"] = [
                    [
                        "filename": attachmentName,
                        "content": attachmentData.base64EncodedString()
                    ]
                ]
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            request = req

        case .sendgrid:
            guard let url = URL(string: "\(trimmedBase)/mail/send") else {
                throw AppStoreError.invalidInput(uiText("無效的 SendGrid API 網址。"))
            }
            var personalization: [String: Any] = [
                "to": to.map { ["email": $0] }
            ]
            if !cc.isEmpty {
                personalization["cc"] = cc.map { ["email": $0] }
            }
            var fromDict: [String: String] = ["email": senderEmail]
            let cleanSenderName = config.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanSenderName.isEmpty {
                fromDict["name"] = cleanSenderName
            }
            var payload: [String: Any] = [
                "personalizations": [personalization],
                "from": fromDict,
                "subject": subject,
                "content": [
                    ["type": "text/plain", "value": plainText],
                    ["type": "text/html", "value": html]
                ]
            ]
            if let attachmentData {
                payload["attachments"] = [
                    [
                        "content": attachmentData.base64EncodedString(),
                        "type": "text/markdown",
                        "filename": attachmentName,
                        "disposition": "attachment"
                    ]
                ]
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            request = req
        }

        let (data, response) = try await httpTransport.send(request)
        guard (200...299).contains(response.statusCode) else {
            let rawMsg = HTTPUtilities.extractErrorMessage(from: data, statusCode: response.statusCode)
            let redacted = SecretRedactor.redact(rawMsg, knownSecrets: [apiKey])
            if response.statusCode == 401 || response.statusCode == 403 {
                throw AppStoreError.authenticationFailed(
                    provider: config.transactionalProvider.displayName,
                    statusCode: response.statusCode,
                    message: redacted
                )
            }
            throw AppStoreError.emailDeliveryFailed(uiText("{0} 回應 HTTP {1}：{2}", config.transactionalProvider.displayName, response.statusCode, redacted))
        }

        return DeliveryDestinationResult(
            destination: .email,
            status: .succeeded,
            summary: uiText("已透過 {0} 寄送會議紀要給 {1}。", config.transactionalProvider.displayName, (to + cc).joined(separator: "、"))
        )
    }

    private func sanitizeAttachmentStem(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[/:\\?*\"<>|\s]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        return cleaned.isEmpty ? "Meeting" : String(cleaned.prefix(48))
    }
}

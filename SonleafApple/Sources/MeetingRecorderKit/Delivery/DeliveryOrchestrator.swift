import MeetingRecorderCore
import CryptoKit
import Foundation

// MARK: - Multi-Destination Delivery Orchestrator

public final class DeliveryOrchestrator: @unchecked Sendable {
    private let emailService: EmailDeliveryService
    private let obsidianService: ObsidianDeliveryService
    private let notionService: NotionDeliveryService
    private let googleDriveService: GoogleDriveDeliveryService
    private let webhookService: WebhookDeliveryService

    public init(
        emailService: EmailDeliveryService = EmailDeliveryService(),
        obsidianService: ObsidianDeliveryService = ObsidianDeliveryService(),
        notionService: NotionDeliveryService = NotionDeliveryService(),
        googleDriveService: GoogleDriveDeliveryService = GoogleDriveDeliveryService(),
        webhookService: WebhookDeliveryService = WebhookDeliveryService()
    ) {
        self.emailService = emailService
        self.obsidianService = obsidianService
        self.notionService = notionService
        self.googleDriveService = googleDriveService
        self.webhookService = webhookService
    }

    public convenience init(
        httpTransport: any HTTPTransport,
        bookmarkResolver: any BookmarkResolving = DefaultBookmarkResolver(),
        smtpTransportFactory: @escaping @Sendable () -> any SMTPTransport = { NetworkSMTPTransport() },
        googleDriveAPIBaseURL: String = GoogleDriveDeliveryService.defaultAPIBaseURL
    ) {
        self.init(
            emailService: EmailDeliveryService(
                httpTransport: httpTransport,
                smtpTransportFactory: smtpTransportFactory
            ),
            obsidianService: ObsidianDeliveryService(bookmarkResolver: bookmarkResolver),
            notionService: NotionDeliveryService(httpTransport: httpTransport),
            googleDriveService: GoogleDriveDeliveryService(
                httpTransport: httpTransport,
                bookmarkResolver: bookmarkResolver,
                apiBaseURLString: googleDriveAPIBaseURL
            ),
            webhookService: WebhookDeliveryService(httpTransport: httpTransport)
        )
    }

    public func deliverAll(
        settings: DeliverySettings,
        context initialContext: DeliveryContext,
        keychain: any KeychainStoring,
        obsidianVaultURLOverride: URL? = nil,
        googleDriveFolderURLOverride: URL? = nil
    ) async -> DeliveryExecutionReport {
        var context = initialContext
        var resultsByKind: [DeliveryDestinationKind: DeliveryDestinationResult] = [:]

        // 1. If Google Drive REST API is enabled, run it first so `driveURL` can be embedded
        //    into Obsidian, Notion, Email, and Webhook (link-only media invariant).
        if settings.googleDrive.enabled && settings.googleDrive.mode == .restAPI {
            let driveResult = await googleDriveService.deliver(
                config: settings.googleDrive,
                context: context,
                keychain: keychain,
                folderURLOverride: googleDriveFolderURLOverride
            )
            resultsByKind[.googleDrive] = driveResult
            if let externalURL = driveResult.externalURL, !externalURL.isEmpty {
                context.driveURL = externalURL
                context.minutesMarkdown = MinutesMarkdownRenderer.renderWrittenChinese(
                    minutes: context.minutes,
                    englishMinutes: context.englishMinutes,
                    driveLink: externalURL,
                    obsidianPath: context.obsidianPath,
                    meetingApp: context.meetingApp,
                    sourceTag: context.sourceTag,
                    ownerAliases: settings.notion.ownerAliases.isEmpty
                        ? MinutesMarkdownRenderer.defaultOwnerAliases
                        : settings.notion.ownerAliases
                )
                if let mdURL = context.minutesMarkdownFileURL {
                    try? ObsidianDeliveryService.atomicWriteText(context.minutesMarkdown, to: mdURL)
                }
            }
        }

        // 2. Execute remaining destinations concurrently with strict per-destination error isolation.
        let remainingContext = context
        let emailSvc = self.emailService
        let obsidianSvc = self.obsidianService
        let notionSvc = self.notionService
        let driveSvc = self.googleDriveService
        let webhookSvc = self.webhookService

        let parallelResults = await withTaskGroup(of: DeliveryDestinationResult.self) { group in
            if resultsByKind[.googleDrive] == nil {
                group.addTask {
                    await driveSvc.deliver(
                        config: settings.googleDrive,
                        context: remainingContext,
                        keychain: keychain,
                        folderURLOverride: googleDriveFolderURLOverride
                    )
                }
            }

            group.addTask {
                await obsidianSvc.deliver(
                    config: settings.obsidian,
                    context: remainingContext,
                    vaultURLOverride: obsidianVaultURLOverride
                )
            }

            group.addTask {
                await notionSvc.deliver(
                    config: settings.notion,
                    context: remainingContext,
                    keychain: keychain
                )
            }

            group.addTask {
                await emailSvc.deliver(
                    config: settings.email,
                    context: remainingContext,
                    keychain: keychain
                )
            }

            group.addTask {
                await webhookSvc.deliver(
                    config: settings.webhook,
                    context: remainingContext,
                    keychain: keychain
                )
            }

            var collected: [DeliveryDestinationResult] = []
            for await result in group {
                collected.append(result)
            }
            return collected
        }

        for result in parallelResults {
            resultsByKind[result.destination] = result
        }

        let orderedResults = DeliveryDestinationKind.allCases.compactMap { resultsByKind[$0] }
        let allEnabledSucceeded = !orderedResults.contains { $0.status == .failed }

        return DeliveryExecutionReport(
            recordingFileName: context.recordingFileName,
            results: orderedResults,
            allEnabledSucceeded: allEnabledSucceeded
        )
    }
}

// MARK: - End-to-End Meeting Workflow Coordinator

public final class MeetingWorkflowCoordinator: @unchecked Sendable {
    private let transcriber: any AudioTranscribing
    private let minutesGenerator: any MinutesGenerating
    private let visualAnalyzer: any ScreenVisualAnalyzing
    private let deliveryOrchestrator: DeliveryOrchestrator

    public init(
        transcriber: any AudioTranscribing = CompositeAudioTranscriber(),
        minutesGenerator: any MinutesGenerating = CompositeMinutesGenerator(),
        visualAnalyzer: any ScreenVisualAnalyzing = CompositeScreenVisualAnalyzer(),
        deliveryOrchestrator: DeliveryOrchestrator = DeliveryOrchestrator()
    ) {
        self.transcriber = transcriber
        self.minutesGenerator = minutesGenerator
        self.visualAnalyzer = visualAnalyzer
        self.deliveryOrchestrator = deliveryOrchestrator
    }

    public func processRecording(
        audioFileURL: URL,
        title: String? = nil,
        date: String? = nil,
        time: String? = nil,
        meetingApp: String = "",
        sourceTag: String = "external",
        attendees: [String] = [],
        aiConfig: AIConfiguration,
        deliverySettings: DeliverySettings,
        keychain: any KeychainStoring,
        cacheDirectoryURL: URL? = nil,
        obsidianVaultURLOverride: URL? = nil,
        googleDriveFolderURLOverride: URL? = nil
    ) async throws -> MeetingWorkflowResult {
        do {
            let plan = try AIConfigurationStore.resolveExecutionPlan(config: aiConfig, keychain: keychain)
            let transcript = try await transcriber.transcribe(
                audioFileURL: audioFileURL,
                endpoint: plan.transcription,
                language: plan.preferredLanguage
            )

            let effectiveDate = DeliveryHKTDate.isValidISODate(date)
                ? date!.trimmingCharacters(in: .whitespacesAndNewlines)
                : DeliveryHKTDate.todayISODate()
            let normalizedTime = DeliveryHKTDate.normalizeTime(time)
            let fallbackTitle = audioFileURL.deletingPathExtension().lastPathComponent
            let effectiveTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? title!.trimmingCharacters(in: .whitespacesAndNewlines)
                : (fallbackTitle.isEmpty ? uiText("會議紀錄") : fallbackTitle)

            let ext = audioFileURL.pathExtension.isEmpty ? "m4a" : audioFileURL.pathExtension.lowercased()
            let durationFormatted = transcript.durationSeconds > 0
                ? AudioTranscriptionLimits.formatSecondsToHMS(transcript.durationSeconds)
                : nil

            let metadata = MinutesMetadata(
                title: effectiveTitle,
                date: effectiveDate,
                time: normalizedTime?.time,
                duration: durationFormatted,
                language: plan.forceWrittenTraditionalChinese ? "zh-TW" : transcript.language,
                attendees: attendees,
                sourceFile: audioFileURL.lastPathComponent,
                sourceFormat: ext,
                generatedAt: DeliveryTimestamp.currentISO8601()
            )

            let rawMinutes = try await minutesGenerator.generateMinutes(
                transcript: transcript,
                metadata: metadata,
                plan: plan
            )
            var minutes = plan.forceWrittenTraditionalChinese
                ? rawMinutes.normalizedForWrittenTraditionalChinese()
                : rawMinutes
            if let visualBrief = await visualAnalyzer.analyzeCompanionSlides(
                audioFileURL: audioFileURL,
                transcript: transcript,
                metadata: metadata,
                plan: plan
            ) {
                minutes.visualBrief = plan.forceWrittenTraditionalChinese
                    ? visualBrief.normalizedForWrittenTraditionalChinese()
                    : visualBrief
            }
            let needsEnglishMinutes = deliverySettings.notion.enabled
                || (deliverySettings.email.enabled && deliverySettings.email.recapLanguage != .chinese)
            let englishMinutes: MeetingMinutesDocument? = needsEnglishMinutes
                ? (try? await minutesGenerator.generateEnglishMinutes(from: minutes, plan: plan))
                : nil

            let (sha256, byteSize) = computeFileDigest(at: audioFileURL)

            let cacheDir = try resolveCacheDirectory(override: cacheDirectoryURL)
            let yyyymmdd = DeliveryHKTDate.yyyymmdd(fromISODate: effectiveDate)
            let safeStem = sanitizeCacheStem(effectiveTitle)
            let filePrefix = normalizedTime.map { "\(yyyymmdd)_\($0.hhmm)_\(safeStem)" } ?? "\(yyyymmdd)_\(safeStem)"

            let mdURL = cacheDir.appendingPathComponent("\(filePrefix).minutes.md", isDirectory: false)
            let jsonURL = cacheDir.appendingPathComponent("\(filePrefix).minutes.json", isDirectory: false)
            let enJsonURL: URL?
            if let englishMinutes {
                let candidateENURL = cacheDir.appendingPathComponent("\(filePrefix).minutes.en.json", isDirectory: false)
                let enEncoder = JSONEncoder()
                enEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let enData = try? enEncoder.encode(englishMinutes),
                   let enText = String(data: enData, encoding: .utf8) {
                    try? ObsidianDeliveryService.atomicWriteText(enText, to: candidateENURL)
                    enJsonURL = candidateENURL
                } else {
                    enJsonURL = nil
                }
            } else {
                enJsonURL = nil
            }
            if let vb = minutes.visualBrief {
                let briefURL = cacheDir.appendingPathComponent("\(filePrefix).visual-brief.md", isDirectory: false)
                let briefMD = MinutesMarkdownRenderer.renderVisualBriefMarkdown(
                    brief: vb,
                    title: minutes.metadata.title,
                    date: effectiveDate,
                    time: normalizedTime?.time
                )
                try? ObsidianDeliveryService.atomicWriteText(briefMD, to: briefURL)
            }

            let ownerAliases = deliverySettings.notion.ownerAliases.isEmpty
                ? MinutesMarkdownRenderer.defaultOwnerAliases
                : deliverySettings.notion.ownerAliases
            let minutesMarkdown = MinutesMarkdownRenderer.renderWrittenChinese(
                minutes: minutes,
                englishMinutes: englishMinutes,
                driveLink: nil,
                obsidianPath: nil,
                meetingApp: meetingApp,
                sourceTag: sourceTag,
                ownerAliases: ownerAliases
            )
            try ObsidianDeliveryService.atomicWriteText(minutesMarkdown, to: mdURL)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let jsonData = try encoder.encode(minutes)
            try ObsidianDeliveryService.atomicWriteText(
                String(data: jsonData, encoding: .utf8) ?? "{}",
                to: jsonURL
            )

            let context = DeliveryContext(
                audioFileURL: audioFileURL,
                recordingFileName: audioFileURL.lastPathComponent,
                title: minutes.metadata.title,
                date: effectiveDate,
                time: normalizedTime?.time,
                meetingApp: meetingApp,
                sourceTag: sourceTag,
                attendees: minutes.metadata.attendees,
                audioSHA256: sha256,
                audioByteSize: byteSize,
                transcript: transcript,
                minutes: minutes,
                englishMinutes: englishMinutes,
                minutesMarkdown: minutesMarkdown,
                minutesMarkdownFileURL: mdURL,
                minutesJSONFileURL: jsonURL
            )

            let report = await deliveryOrchestrator.deliverAll(
                settings: deliverySettings,
                context: context,
                keychain: keychain,
                obsidianVaultURLOverride: obsidianVaultURLOverride,
                googleDriveFolderURLOverride: googleDriveFolderURLOverride
            )

            return MeetingWorkflowResult(
                transcript: transcript,
                minutes: minutes,
                englishMinutes: englishMinutes,
                deliveryReport: report,
                minutesMarkdownURL: mdURL,
                minutesJSONURL: jsonURL,
                englishMinutesJSONURL: enJsonURL
            )
        } catch {
            let knownSecrets = collectKnownSecrets(from: keychain)
            throw redactAppStoreError(error, knownSecrets: knownSecrets)
        }
    }

    private func resolveCacheDirectory(override: URL?) throws -> URL {
        let dir: URL
        if let override {
            dir = override
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            dir = caches.appendingPathComponent("MeetingMinutesCache", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func computeFileDigest(at fileURL: URL) -> (String, Int64) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let handle = try? FileHandle(forReadingFrom: fileURL)
        else {
            return ("", 0)
        }
        defer { try? handle.close() }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, size)
    }

    private func sanitizeCacheStem(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[/:\\?*\"<>|\s]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        return cleaned.isEmpty ? "Meeting" : String(cleaned.prefix(64))
    }

    private func collectKnownSecrets(from keychain: any KeychainStoring) -> [String] {
        CredentialAccount.allCases.compactMap { account in
            try? keychain.loadSecret(for: account)
        }
    }

    private func redactAppStoreError(_ error: Error, knownSecrets: [String]) -> Error {
        guard let appError = error as? AppStoreError else {
            return AppStoreError.providerUnavailable(
                provider: uiText("工作流程"),
                message: SecretRedactor.redact(error.localizedDescription, knownSecrets: knownSecrets)
            )
        }
        switch appError {
        case .invalidInput(let msg):
            return AppStoreError.invalidInput(SecretRedactor.redact(msg, knownSecrets: knownSecrets))
        case .insecureBaseURL(let msg):
            return AppStoreError.insecureBaseURL(SecretRedactor.redact(msg, knownSecrets: knownSecrets))
        case .missingCredentials(let msg):
            return AppStoreError.missingCredentials(SecretRedactor.redact(msg, knownSecrets: knownSecrets))
        case .authenticationFailed(let provider, let code, let msg):
            return AppStoreError.authenticationFailed(
                provider: provider,
                statusCode: code,
                message: SecretRedactor.redact(msg, knownSecrets: knownSecrets)
            )
        case .rateLimited(let provider, let retry, let msg):
            return AppStoreError.rateLimited(
                provider: provider,
                retryAfterSeconds: retry,
                message: SecretRedactor.redact(msg, knownSecrets: knownSecrets)
            )
        case .providerUnavailable(let provider, let msg):
            return AppStoreError.providerUnavailable(
                provider: provider,
                message: SecretRedactor.redact(msg, knownSecrets: knownSecrets)
            )
        case .providerBadResponse(let provider, let msg):
            return AppStoreError.providerBadResponse(
                provider: provider,
                message: SecretRedactor.redact(msg, knownSecrets: knownSecrets)
            )
        case .inputTooLarge(let limit, let actual, let msg):
            return AppStoreError.inputTooLarge(
                limitBytes: limit,
                actualBytes: actual,
                message: SecretRedactor.redact(msg, knownSecrets: knownSecrets)
            )
        case .keychainError(let status, let msg):
            return AppStoreError.keychainError(
                status: status,
                message: SecretRedactor.redact(msg, knownSecrets: knownSecrets)
            )
        case .storagePermissionDenied(let msg):
            return AppStoreError.storagePermissionDenied(SecretRedactor.redact(msg, knownSecrets: knownSecrets))
        case .emailDeliveryFailed(let msg):
            return AppStoreError.emailDeliveryFailed(SecretRedactor.redact(msg, knownSecrets: knownSecrets))
        case .destinationDeliveryFailed(let dest, let msg):
            return AppStoreError.destinationDeliveryFailed(
                destination: dest,
                message: SecretRedactor.redact(msg, knownSecrets: knownSecrets)
            )
        }
    }
}

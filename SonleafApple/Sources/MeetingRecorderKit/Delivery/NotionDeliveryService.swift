import MeetingRecorderCore
import Foundation

public final class NotionDeliveryService: @unchecked Sendable {
    public static let notionVersion = "2022-06-28"
    public static let maxRichTextChars = 2000
    public static let maxBlocksPerRequest = 100

    private let httpTransport: any HTTPTransport

    public init(httpTransport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.httpTransport = httpTransport
    }

    public func deliver(
        config: NotionDeliveryConfig,
        context: DeliveryContext,
        keychain: any KeychainStoring
    ) async -> DeliveryDestinationResult {
        guard config.enabled else {
            return DeliveryDestinationResult(
                destination: .notion,
                status: .skipped,
                summary: uiText("未啟用 Notion 同步。")
            )
        }

        var tokenForRedaction = ""
        do {
            let rawBase = config.apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? NotionDeliveryConfig.defaultAPIBaseURL
                : config.apiBaseURL
            let baseURL = try URLSecurityValidator.validateHTTPSOrLoopback(rawBase)
            let trimmedBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

            guard let token = try keychain.loadSecret(for: .notionIntegrationToken)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty
            else {
                throw AppStoreError.missingCredentials(uiText("尚未於鑰匙圈儲存 Notion Integration Token，請先於設定中輸入。"))
            }
            tokenForRedaction = token

            let dbId = config.databaseId.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackPageId = config.fallbackParentPageId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !dbId.isEmpty || !fallbackPageId.isEmpty else {
                throw AppStoreError.invalidInput(uiText("請先設定 Notion 資料庫 ID（Database ID）或備援母頁面 ID（Page ID）。"))
            }

            let allBlocks = Self.buildNotionMeetingBlocks(context: context, ownerAliases: config.ownerAliases)
            let batches = Self.batchBlocks(allBlocks, batchSize: Self.maxBlocksPerRequest)
            let firstBatch = batches.first ?? []
            let restBatches = Array(batches.dropFirst())

            let useFallbackInitially = dbId.isEmpty
            var activePayload = Self.buildPagePayload(
                config: config,
                context: context,
                children: firstBatch,
                usePageParentFallback: useFallbackInitially
            )
            var usedParentFallback = useFallbackInitially

            // Idempotency guard: query database before creating a new page to prevent duplicates on retry
            if !dbId.isEmpty,
               let existing = try await findExistingMeetingPage(
                    trimmedBase: trimmedBase,
                    databaseId: dbId,
                    token: token,
                    context: context
               ) {
                if let properties = activePayload["properties"] as? [String: Any],
                   let encodedExisting = existing.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                   let patchURL = URL(string: "\(trimmedBase)/pages/\(encodedExisting)") {
                    let updated = try await sendNotionJSON(
                        url: patchURL,
                        method: "PATCH",
                        token: token,
                        body: ["properties": properties]
                    )
                    let updatedURL = (updated["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return DeliveryDestinationResult(
                        destination: .notion,
                        status: .succeeded,
                        summary: uiText("已更新既有 Notion 會議紀要（避免重複建立）。"),
                        externalURL: updatedURL ?? existing.url
                    )
                }
                return DeliveryDestinationResult(
                    destination: .notion,
                    status: .succeeded,
                    summary: uiText("Notion 已有此會議紀要（已自動略過重複建立）。"),
                    externalURL: existing.url
                )
            }

            guard let pagesURL = URL(string: "\(trimmedBase)/pages") else {
                throw AppStoreError.invalidInput(uiText("無效的 Notion Pages API 網址。"))
            }

            let createdPage: [String: Any]
            do {
                createdPage = try await sendNotionJSON(
                    url: pagesURL,
                    method: "POST",
                    token: token,
                    body: activePayload
                )
            } catch let error as AppStoreError {
                if case .providerBadResponse(_, let message) = error,
                   !usedParentFallback,
                   !fallbackPageId.isEmpty,
                   (message.contains("HTTP 400") || message.contains("HTTP 404")) {
                    usedParentFallback = true
                    activePayload = Self.buildPagePayload(
                        config: config,
                        context: context,
                        children: firstBatch,
                        usePageParentFallback: true
                    )
                    createdPage = try await sendNotionJSON(
                        url: pagesURL,
                        method: "POST",
                        token: token,
                        body: activePayload
                    )
                } else {
                    throw error
                }
            }

            let pageId = (createdPage["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let pageURL = (createdPage["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

            if let pageId, !pageId.isEmpty, !restBatches.isEmpty {
                let encodedId = pageId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pageId
                guard let appendURL = URL(string: "\(trimmedBase)/blocks/\(encodedId)/children") else {
                    throw AppStoreError.invalidInput(uiText("無效的 Notion Blocks API 網址。"))
                }
                for batch in restBatches {
                    _ = try await sendNotionJSON(
                        url: appendURL,
                        method: "PATCH",
                        token: token,
                        body: ["children": batch]
                    )
                }
            }

            let summary = usedParentFallback
                ? uiText("已透過備援母頁面同步會議紀要至 Notion（共 {0} 個區塊）。", allBlocks.count)
                : uiText("已同步會議紀要至 Notion 資料庫（共 {0} 個區塊）。", allBlocks.count)

            return DeliveryDestinationResult(
                destination: .notion,
                status: .succeeded,
                summary: summary,
                externalURL: pageURL
            )
        } catch {
            let redacted = SecretRedactor.redact(
                error.localizedDescription,
                knownSecrets: tokenForRedaction.isEmpty ? [] : [tokenForRedaction]
            )
            return DeliveryDestinationResult(
                destination: .notion,
                status: .failed,
                summary: uiText("Notion 同步失敗。"),
                errorMessage: redacted
            )
        }
    }

    // MARK: - Payload & Block Builders

    public static func chunkRichText(
        _ text: String,
        maxLen: Int = maxRichTextChars,
        normalizeChinese: Bool = true
    ) -> [[String: Any]] {
        let base = normalizeChinese ? TraditionalChineseNormalizer.normalize(text) : text
        let normalized = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return [["type": "text", "text": ["content": ""]]]
        }

        let limit = max(1, min(maxRichTextChars, maxLen))
        var chunks: [[String: Any]] = []
        var current = ""
        var currentUTF16Count = 0

        for char in normalized {
            let charStr = String(char)
            let charUTF16 = charStr.utf16.count
            if !current.isEmpty && (current.count + 1 > limit || currentUTF16Count + charUTF16 > limit) {
                chunks.append(["type": "text", "text": ["content": current]])
                current = charStr
                currentUTF16Count = charUTF16
            } else {
                current.append(char)
                currentUTF16Count += charUTF16
            }
        }
        if !current.isEmpty {
            chunks.append(["type": "text", "text": ["content": current]])
        }
        return chunks
    }

    public static func batchBlocks(_ blocks: [[String: Any]], batchSize: Int = maxBlocksPerRequest) -> [[[String: Any]]] {
        let effectiveSize = max(1, min(maxBlocksPerRequest, batchSize))
        guard !blocks.isEmpty else { return [] }
        var batches: [[[String: Any]]] = []
        var idx = 0
        while idx < blocks.count {
            let end = min(idx + effectiveSize, blocks.count)
            batches.append(Array(blocks[idx..<end]))
            idx = end
        }
        return batches
    }

    public static func buildPagePayload(
        config: NotionDeliveryConfig,
        context: DeliveryContext,
        children: [[String: Any]],
        usePageParentFallback: Bool = false
    ) -> [String: Any] {
        let cleanTitle = TraditionalChineseNormalizer.normalize(context.title).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = cleanTitle.isEmpty ? "會議紀要" : cleanTitle
        let aliases = config.ownerAliases.isEmpty ? MinutesMarkdownRenderer.defaultOwnerAliases : config.ownerAliases
        let normalizedMinutes = context.minutes.normalizedForWrittenTraditionalChinese()
        let followUps = MinutesMarkdownRenderer.partitionFollowUps(minutes: normalizedMinutes, ownerAliases: aliases)
        let recallCues = MinutesMarkdownRenderer.buildMemoryRecallCues(minutes: normalizedMinutes)
        let sourceLabel = MinutesMarkdownRenderer.resolveMeetingSourceLabel(
            meetingApp: context.meetingApp,
            sourceTag: context.sourceTag,
            isTranscriptRun: context.isTranscriptRun
        )

        if usePageParentFallback {
            return [
                "parent": [
                    "page_id": config.fallbackParentPageId.trimmingCharacters(in: .whitespacesAndNewlines)
                ],
                "properties": [
                    "title": [
                        "title": chunkRichText(effectiveTitle)
                    ]
                ],
                "children": children
            ]
        }

        let normalizedTime = DeliveryHKTDate.normalizeTime(context.time)
        let dateStartValue = normalizedTime.map { "\(context.date)T\($0.time):00+08:00" } ?? context.date

        let summaries = buildPropertySummaries(
            minutes: normalizedMinutes,
            englishMinutes: context.englishMinutes,
            followUps: followUps,
            recallCues: recallCues
        )

        var properties: [String: Any] = [
            "會議名稱": [
                "title": chunkRichText(effectiveTitle)
            ],
            "會議日期": [
                "date": [
                    "start": dateStartValue
                ]
            ],
            "跟進狀態": [
                "status": [
                    "name": followUps.followUpStatus
                ]
            ],
            "會議說了什麼": [
                "rich_text": chunkRichText(summaries.whatWasSaid)
            ],
            "我的 Follow-up": [
                "rich_text": chunkRichText(summaries.myFollowUps)
            ],
            "提醒他人 Follow-up": [
                "rich_text": chunkRichText(summaries.othersFollowUps)
            ],
            "快速記憶回顧": [
                "rich_text": chunkRichText(summaries.memoryRecall)
            ],
            "關鍵決議": [
                "rich_text": chunkRichText(summaries.decisions)
            ],
            "與會人員": [
                "rich_text": chunkRichText(summaries.attendees)
            ],
            "會議軟體／來源": [
                "select": [
                    "name": sourceLabel
                ]
            ],
            "同步狀態": [
                "select": [
                    "name": "已同步"
                ]
            ]
        ]

        if let nextDate = followUps.nextFollowUpDate, DeliveryHKTDate.isValidISODate(nextDate) {
            properties["下次追蹤日"] = [
                "date": [
                    "start": nextDate
                ]
            ]
        }

        if let driveURL = context.driveURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           isValidHTTPSURL(driveURL) {
            properties["錄音雲端連結"] = [
                "url": driveURL
            ]
        }

        return [
            "parent": [
                "database_id": config.databaseId.trimmingCharacters(in: .whitespacesAndNewlines)
            ],
            "icon": [
                "type": "external",
                "external": [
                    "url": "https://www.notion.so/icons/drafts_gray.svg"
                ]
            ],
            "properties": properties,
            "children": children
        ]
    }

    public static func buildNotionMeetingBlocks(
        context: DeliveryContext,
        ownerAliases: [String] = MinutesMarkdownRenderer.defaultOwnerAliases
    ) -> [[String: Any]] {
        let normalizedMinutes = context.minutes.normalizedForWrittenTraditionalChinese()
        let aliases = ownerAliases.isEmpty ? MinutesMarkdownRenderer.defaultOwnerAliases : ownerAliases
        let followUps = MinutesMarkdownRenderer.partitionFollowUps(minutes: normalizedMinutes, ownerAliases: aliases)
        let recallCues = MinutesMarkdownRenderer.buildMemoryRecallCues(minutes: normalizedMinutes)
        let sourceLabel = MinutesMarkdownRenderer.resolveMeetingSourceLabel(
            meetingApp: context.meetingApp,
            sourceTag: context.sourceTag,
            isTranscriptRun: context.isTranscriptRun
        )
        let normalizedTime = DeliveryHKTDate.normalizeTime(context.time)

        let driveLinkInfo: String
        if let driveURL = context.driveURL?.trimmingCharacters(in: .whitespacesAndNewlines), !driveURL.isEmpty {
            driveLinkInfo = "Google Drive 雲端連結：\(driveURL)"
        } else if let driveLocalPath = context.driveLocalPath?.trimmingCharacters(in: .whitespacesAndNewlines), !driveLocalPath.isEmpty {
            driveLinkInfo = "Google Drive 本機路徑：\(driveLocalPath)"
        } else {
            driveLinkInfo = "來源檔案：\(context.recordingFileName)"
        }

        let obsidianLine = (context.obsidianPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? "\nObsidian 逐字稿：\(context.obsidianPath!)"
            : ""
        let screenLine: String
        if let vb = normalizedMinutes.visualBrief {
            if let vURL = vb.screenVideoUrl, !vURL.isEmpty {
                screenLine = "\n會議錄屏連結（僅保留連結）：\(vURL)"
            } else if let vPath = vb.screenVideoPath, !vPath.isEmpty {
                screenLine = "\n會議錄屏位置（僅保留連結，不複製影片檔）：\(vPath)"
            } else {
                screenLine = ""
            }
        } else {
            screenLine = ""
        }
        let attendeesInfo = context.attendees.isEmpty ? "未指定" : context.attendees.joined(separator: "、")
        let timeInfo = normalizedTime.map { "｜會議時間：\($0.time)（HKT）" } ?? ""
        let durationInfo = (normalizedMinutes.metadata.duration?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? "｜時長：\(normalizedMinutes.metadata.duration!)"
            : ""
        let memoryLine = recallCues.isEmpty ? "" : "\n記憶線索：\(recallCues.prefix(4).joined(separator: "；"))"
        let hasEnglishBrief = context.englishMinutes != nil
        let bilingualBannerLine = hasEnglishBrief
            ? "\n雙語版本（同卡整合）：🇹🇼 中文會議紀要（繁體書面語） ｜ 🇬🇧 English Meeting Brief"
            : ""

        var blocks: [[String: Any]] = []
        blocks.append(
            makeCalloutBlock(
                "10 秒快速記憶回顧\n會議日期：\(context.date)\(timeInfo)\(durationInfo)｜來源：\(sourceLabel)｜與會人員：\(attendeesInfo)\(memoryLine)\n錄音檔位置（僅保留連結，不複製音訊檔）：\(driveLinkInfo)\(screenLine)\(obsidianLine)\(bilingualBannerLine)",
                emoji: "🧠"
            )
        )

        if hasEnglishBrief {
            blocks.append(makeDividerBlock())
            blocks.append(makeHeadingBlock(level: 1, text: "🇹🇼 中文會議紀要（繁體書面語）"))
        }

        // 1. What was said
        blocks.append(makeHeadingBlock(level: 2, text: "💬 會議說了什麼（核心摘要與討論重點）"))
        let execSummary = normalizedMinutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if execSummary.isEmpty {
            blocks.append(makeParagraphBlock("（無摘要內容）"))
        } else {
            for rtChunk in chunkRichText(execSummary) {
                blocks.append([
                    "object": "block",
                    "type": "paragraph",
                    "paragraph": ["rich_text": [rtChunk]]
                ])
            }
        }

        blocks.append(makeHeadingBlock(level: 3, text: "重要決議"))
        if normalizedMinutes.decisions.isEmpty {
            blocks.append(makeParagraphBlock("無記錄重要決議。"))
        } else {
            for dec in normalizedMinutes.decisions {
                var details: [String] = []
                if let owner = dec.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    details.append("負責人：\(owner)")
                }
                if let rationale = dec.rationale?.trimmingCharacters(in: .whitespacesAndNewlines), !rationale.isEmpty {
                    details.append("依據：\(rationale)")
                }
                let suffix = details.isEmpty ? "" : "（\(details.joined(separator: "；"))）"
                let prefix = dec.id.isEmpty ? "" : "\(dec.id)："
                blocks.append(makeBulletedBlock("\(prefix)\(dec.decision)\(suffix)"))
            }
        }

        blocks.append(makeHeadingBlock(level: 3, text: "討論議題與發言重點"))
        if normalizedMinutes.topics.isEmpty {
            blocks.append(makeParagraphBlock("無記錄討論議題。"))
        } else {
            for topic in normalizedMinutes.topics {
                let speakersPart = topic.speakers.isEmpty ? "" : "（發言：\(topic.speakers.joined(separator: "、"))）"
                let titlePart = topic.title.isEmpty ? "討論項目" : topic.title
                let summaryPart = topic.summary.isEmpty ? "" : " \(topic.summary)"
                blocks.append(makeParagraphBlock("【\(titlePart)】\(speakersPart)\(summaryPart)"))
                for kp in topic.keyPoints where !kp.isEmpty {
                    blocks.append(makeBulletedBlock(kp))
                }
            }
        }

        if let vb = normalizedMinutes.visualBrief {
            blocks.append(makeHeadingBlock(level: 2, text: "🖥️ 對方展示畫面分析 Brief"))
            let header = "擷取目標：\(vb.captureTarget)｜關鍵畫面：共擷取 \(vb.capturedSlidesCount) 張（已分析 \(vb.analyzedSlidesCount) 張）"
            blocks.append(makeCalloutBlock(vb.overview.isEmpty ? header : "\(header)\n\(vb.overview)", emoji: "🖥️"))
            if !vb.screenOnlyDetails.isEmpty {
                blocks.append(makeHeadingBlock(level: 3, text: "👀 畫面上有但口頭未詳述的關鍵細節"))
                for detail in vb.screenOnlyDetails where !detail.isEmpty {
                    blocks.append(makeBulletedBlock(detail))
                }
            }
            if !vb.slideHighlights.isEmpty {
                blocks.append(makeHeadingBlock(level: 3, text: "分頁／時段畫面重點"))
                for slide in vb.slideHighlights {
                    let ts = slide.timestamp.isEmpty ? "" : "[\(slide.timestamp)] "
                    var parts = ["\(ts)\(slide.slideTitle)"]
                    if !slide.visualContent.isEmpty { parts.append(slide.visualContent) }
                    if !slide.keyFiguresOrText.isEmpty { parts.append("關鍵數據：\(slide.keyFiguresOrText.joined(separator: "；"))") }
                    if let ctx = slide.speakerContext, !ctx.isEmpty { parts.append("口頭對照：\(ctx)") }
                    blocks.append(makeBulletedBlock(parts.joined(separator: "｜")))
                }
            }
            if !vb.visualActionImplications.isEmpty {
                blocks.append(makeHeadingBlock(level: 3, text: "由展示畫面延伸的後續確認建議"))
                for item in vb.visualActionImplications where !item.isEmpty {
                    blocks.append(makeBulletedBlock(item))
                }
            }
        }

        // 2. My Follow-ups
        blocks.append(makeHeadingBlock(level: 2, text: "✅ 我的 Follow-up（待辦事項）"))
        if followUps.myFollowUps.isEmpty && followUps.myOpenQuestions.isEmpty {
            blocks.append(makeParagraphBlock("本次會議無直接指派給本人的待辦事項。"))
        } else {
            for item in followUps.myFollowUps {
                let isDone = item.status.lowercased() == "done"
                let idPrefix = item.id.isEmpty ? "" : "[\(item.id)] "
                blocks.append(makeToDoBlock("\(idPrefix)\(item.task)\(MinutesMarkdownRenderer.formatActionDetailsSuffix(item))", checked: isDone))
            }
            for q in followUps.myOpenQuestions {
                let impact = (q.impact?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? "（影響：\(q.impact!)）" : ""
                blocks.append(makeToDoBlock("【待本人回覆確認】\(q.question)\(impact)", checked: false))
            }
        }

        // 3. Others' Follow-ups (person-grouped)
        blocks.append(makeHeadingBlock(level: 2, text: "🔔 提醒他人 Follow-up（需追蹤進度清單）"))
        if followUps.groupedOthers.isEmpty {
            blocks.append(makeParagraphBlock("本次會議無需提醒或追蹤進度的他人待辦事項。"))
        } else {
            for group in followUps.groupedOthers {
                let heading = group.isUnassigned
                    ? "❓ \(group.owner)（需確認接手人選）"
                    : "👤 \(group.owner)"
                blocks.append(makeHeadingBlock(level: 3, text: heading))
                for item in group.actionItems {
                    let isDone = item.status.lowercased() == "done"
                    let tag = group.isUnassigned ? "【待確認負責人】" : "【提醒 \(group.owner)】"
                    let idPrefix = item.id.isEmpty ? "" : "[\(item.id)] "
                    blocks.append(makeToDoBlock("\(tag) \(idPrefix)\(item.task)\(MinutesMarkdownRenderer.formatActionDetailsSuffix(item))", checked: isDone))
                }
                for q in group.openQuestions {
                    let impact = (q.impact?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? "（影響：\(q.impact!)）" : ""
                    blocks.append(makeToDoBlock("【待 \(group.owner) 回覆】\(q.question)\(impact)", checked: false))
                }
            }
        }

        // 4. Memory recall clues, open questions, risks, next steps
        blocks.append(makeHeadingBlock(level: 2, text: "🧩 記憶回顧線索、風險與下一步"))
        blocks.append(makeHeadingBlock(level: 3, text: "記憶觸發點"))
        if recallCues.isEmpty {
            blocks.append(makeParagraphBlock("無額外記憶線索。"))
        } else {
            for cue in recallCues {
                blocks.append(makeBulletedBlock(cue))
            }
        }

        blocks.append(makeHeadingBlock(level: 3, text: "待釐清問題"))
        if normalizedMinutes.openQuestions.isEmpty {
            blocks.append(makeParagraphBlock("無記錄待釐清問題。"))
        } else {
            for q in normalizedMinutes.openQuestions {
                var details: [String] = []
                if let owner = q.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    details.append("負責人：\(owner)")
                }
                if let impact = q.impact?.trimmingCharacters(in: .whitespacesAndNewlines), !impact.isEmpty {
                    details.append("影響：\(impact)")
                }
                let suffix = details.isEmpty ? "" : "（\(details.joined(separator: "；"))）"
                blocks.append(makeBulletedBlock("\(q.question)\(suffix)"))
            }
        }

        blocks.append(makeHeadingBlock(level: 3, text: "風險與阻礙"))
        if normalizedMinutes.risks.isEmpty {
            blocks.append(makeParagraphBlock("無記錄風險與阻礙。"))
        } else {
            for risk in normalizedMinutes.risks {
                let sev = MinutesMarkdownRenderer.translateSeverity(risk.severity)
                let mitigation = (risk.mitigation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? risk.mitigation!
                    : "待評估"
                blocks.append(makeBulletedBlock("\(risk.risk)（嚴重程度：\(sev)｜緩解措施：\(mitigation)）"))
            }
        }

        blocks.append(makeHeadingBlock(level: 3, text: "下一步"))
        if normalizedMinutes.nextSteps.isEmpty {
            blocks.append(makeParagraphBlock("無記錄後續步驟。"))
        } else {
            for step in normalizedMinutes.nextSteps where !step.isEmpty {
                blocks.append(makeNumberedBlock(step))
            }
        }

        if let englishMinutes = context.englishMinutes {
            blocks.append(makeDividerBlock())
            blocks.append(contentsOf: buildEnglishNotionMeetingBlocks(
                context: context,
                englishMinutes: englishMinutes,
                ownerAliases: aliases
            ))
        }

        return blocks
    }

    public static func buildEnglishNotionMeetingBlocks(
        context: DeliveryContext,
        englishMinutes: MeetingMinutesDocument,
        ownerAliases: [String] = MinutesMarkdownRenderer.defaultOwnerAliases
    ) -> [[String: Any]] {
        let aliases = ownerAliases.isEmpty ? MinutesMarkdownRenderer.defaultOwnerAliases : ownerAliases
        let followUps = MinutesMarkdownRenderer.partitionFollowUps(
            minutes: englishMinutes,
            ownerAliases: aliases,
            unassignedLabel: "Owner TBD"
        )
        let recallCues = MinutesMarkdownRenderer.buildEnglishMemoryRecallCues(minutes: englishMinutes)
        let sourceLabel = MinutesMarkdownRenderer.resolveEnglishMeetingSourceLabel(
            meetingApp: context.meetingApp,
            sourceTag: context.sourceTag,
            isTranscriptRun: context.isTranscriptRun
        )
        let normalizedTime = DeliveryHKTDate.normalizeTime(context.time)
        let attendeesInfo = context.attendees.isEmpty ? "Not specified" : context.attendees.joined(separator: ", ")
        let timeInfo = normalizedTime.map { " | Time: \($0.time) (HKT)" } ?? ""
        let durationInfo = (englishMinutes.metadata.duration?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? " | Duration: \(englishMinutes.metadata.duration!)"
            : ""
        let memoryLine = recallCues.isEmpty ? "" : "\nKey Recall Cues: \(recallCues.prefix(4).joined(separator: "; "))"

        var blocks: [[String: Any]] = []
        blocks.append(makeHeadingBlock(level: 1, text: "🇬🇧 English Meeting Brief", normalizeChinese: false))
        blocks.append(
            makeCalloutBlock(
                "10-Second Quick Recall\nDate: \(context.date)\(timeInfo)\(durationInfo) | Source: \(sourceLabel) | Attendees: \(attendeesInfo)\(memoryLine)",
                emoji: "📌",
                normalizeChinese: false
            )
        )

        blocks.append(makeHeadingBlock(level: 2, text: "💬 Executive Summary & Discussion", normalizeChinese: false))
        let execSummary = englishMinutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if execSummary.isEmpty {
            blocks.append(makeParagraphBlock("(No executive summary recorded)", normalizeChinese: false))
        } else {
            for rtChunk in chunkRichText(execSummary, normalizeChinese: false) {
                blocks.append([
                    "object": "block",
                    "type": "paragraph",
                    "paragraph": ["rich_text": [rtChunk]]
                ])
            }
        }

        blocks.append(makeHeadingBlock(level: 3, text: "Key Decisions", normalizeChinese: false))
        if englishMinutes.decisions.isEmpty {
            blocks.append(makeParagraphBlock("No key decisions recorded.", normalizeChinese: false))
        } else {
            for dec in englishMinutes.decisions {
                var details: [String] = []
                if let owner = dec.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    details.append("Owner: \(owner)")
                }
                if let rationale = dec.rationale?.trimmingCharacters(in: .whitespacesAndNewlines), !rationale.isEmpty {
                    details.append("Rationale: \(rationale)")
                }
                let suffix = details.isEmpty ? "" : " (\(details.joined(separator: "; ")))"
                let prefix = dec.id.isEmpty ? "" : "\(dec.id): "
                blocks.append(makeBulletedBlock("\(prefix)\(dec.decision)\(suffix)", normalizeChinese: false))
            }
        }

        blocks.append(makeHeadingBlock(level: 3, text: "Topics & Discussion Highlights", normalizeChinese: false))
        if englishMinutes.topics.isEmpty {
            blocks.append(makeParagraphBlock("No discussion topics recorded.", normalizeChinese: false))
        } else {
            for topic in englishMinutes.topics {
                let speakersPart = topic.speakers.isEmpty ? "" : " (Speakers: \(topic.speakers.joined(separator: ", ")))"
                let titlePart = topic.title.isEmpty ? "Discussion Topic" : topic.title
                let summaryPart = topic.summary.isEmpty ? "" : " \(topic.summary)"
                blocks.append(makeParagraphBlock("[\(titlePart)]\(speakersPart)\(summaryPart)", normalizeChinese: false))
                for kp in topic.keyPoints where !kp.isEmpty {
                    blocks.append(makeBulletedBlock(kp, normalizeChinese: false))
                }
            }
        }

        blocks.append(makeHeadingBlock(level: 2, text: "✅ My Follow-ups", normalizeChinese: false))
        if followUps.myFollowUps.isEmpty && followUps.myOpenQuestions.isEmpty {
            blocks.append(makeParagraphBlock("No action items directly assigned to me in this meeting.", normalizeChinese: false))
        } else {
            for item in followUps.myFollowUps {
                let isDone = item.status.lowercased() == "done"
                let idPrefix = item.id.isEmpty ? "" : "[\(item.id)] "
                blocks.append(makeToDoBlock("\(idPrefix)\(item.task)\(MinutesMarkdownRenderer.formatEnglishActionDetailsSuffix(item))", checked: isDone, normalizeChinese: false))
            }
            for q in followUps.myOpenQuestions {
                let impact = (q.impact?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? " (Impact: \(q.impact!))" : ""
                blocks.append(makeToDoBlock("[Response Needed from Me] \(q.question)\(impact)", checked: false, normalizeChinese: false))
            }
        }

        blocks.append(makeHeadingBlock(level: 2, text: "🔔 Follow-ups for Others (To Remind / Chase)", normalizeChinese: false))
        if followUps.groupedOthers.isEmpty {
            blocks.append(makeParagraphBlock("No external follow-ups requiring reminders or tracking.", normalizeChinese: false))
        } else {
            for group in followUps.groupedOthers {
                let heading = group.isUnassigned ? "❓ \(group.owner) (Confirm assignee)" : "👤 \(group.owner)"
                blocks.append(makeHeadingBlock(level: 3, text: heading, normalizeChinese: false))
                for item in group.actionItems {
                    let isDone = item.status.lowercased() == "done"
                    let tag = group.isUnassigned ? "[Owner TBD]" : "[Remind \(group.owner)]"
                    let idPrefix = item.id.isEmpty ? "" : "[\(item.id)] "
                    blocks.append(makeToDoBlock("\(tag) \(idPrefix)\(item.task)\(MinutesMarkdownRenderer.formatEnglishActionDetailsSuffix(item))", checked: isDone, normalizeChinese: false))
                }
                for q in group.openQuestions {
                    let impact = (q.impact?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? " (Impact: \(q.impact!))" : ""
                    blocks.append(makeToDoBlock("[Awaiting \(group.owner)] \(q.question)\(impact)", checked: false, normalizeChinese: false))
                }
            }
        }

        blocks.append(makeHeadingBlock(level: 2, text: "🧩 Recall Cues, Open Questions, Risks & Next Steps", normalizeChinese: false))
        blocks.append(makeHeadingBlock(level: 3, text: "Memory Recall Cues", normalizeChinese: false))
        if recallCues.isEmpty {
            blocks.append(makeParagraphBlock("No additional recall cues.", normalizeChinese: false))
        } else {
            for cue in recallCues {
                blocks.append(makeBulletedBlock(cue, normalizeChinese: false))
            }
        }

        blocks.append(makeHeadingBlock(level: 3, text: "Open Questions", normalizeChinese: false))
        if englishMinutes.openQuestions.isEmpty {
            blocks.append(makeParagraphBlock("No open questions recorded.", normalizeChinese: false))
        } else {
            for q in englishMinutes.openQuestions {
                var details: [String] = []
                if let owner = q.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                    details.append("Owner: \(owner)")
                }
                if let impact = q.impact?.trimmingCharacters(in: .whitespacesAndNewlines), !impact.isEmpty {
                    details.append("Impact: \(impact)")
                }
                let suffix = details.isEmpty ? "" : " (\(details.joined(separator: "; ")))"
                blocks.append(makeBulletedBlock("\(q.question)\(suffix)", normalizeChinese: false))
            }
        }

        blocks.append(makeHeadingBlock(level: 3, text: "Risks & Blockers", normalizeChinese: false))
        if englishMinutes.risks.isEmpty {
            blocks.append(makeParagraphBlock("No risks or blockers recorded.", normalizeChinese: false))
        } else {
            for risk in englishMinutes.risks {
                let sev = MinutesMarkdownRenderer.formatEnglishSeverity(risk.severity)
                let mitigation = (risk.mitigation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? risk.mitigation!
                    : "TBD"
                blocks.append(makeBulletedBlock("\(risk.risk) (Severity: \(sev) | Mitigation: \(mitigation))", normalizeChinese: false))
            }
        }

        blocks.append(makeHeadingBlock(level: 3, text: "Next Steps", normalizeChinese: false))
        if englishMinutes.nextSteps.isEmpty {
            blocks.append(makeParagraphBlock("No next steps recorded.", normalizeChinese: false))
        } else {
            for step in englishMinutes.nextSteps where !step.isEmpty {
                blocks.append(makeNumberedBlock(step, normalizeChinese: false))
            }
        }

        return blocks
    }

    // MARK: - Deduplication Helpers

    public static func normalizeTitleForMatch(_ title: String) -> String {
        let normalized = TraditionalChineseNormalizer.normalize(title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let stripped = normalized.replacingOccurrences(
            of: "[\\s_\\-–—－./\\\\()（）【】\\[\\]「」『』:：,，、]+",
            with: "",
            options: .regularExpression
        )
        return stripped
    }

    private static func parseNotionISO8601(_ raw: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: raw) {
            return d
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func isMatchingPage(_ page: [String: Any], context: DeliveryContext) -> Bool {
        if (page["archived"] as? Bool) == true || (page["in_trash"] as? Bool) == true {
            return false
        }
        guard let props = page["properties"] as? [String: Any] else {
            return false
        }

        if let targetURL = context.driveURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           isValidHTTPSURL(targetURL),
           let urlProp = props["錄音雲端連結"] as? [String: Any],
           let existingURL = (urlProp["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           existingURL == targetURL {
            return true
        }

        guard let dateProp = props["會議日期"] as? [String: Any],
              let dateObj = dateProp["date"] as? [String: Any],
              let existingStart = (dateObj["start"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !existingStart.isEmpty else {
            return false
        }

        var existingTitle = ""
        if let titleProp = props["會議名稱"] as? [String: Any],
           let items = titleProp["title"] as? [[String: Any]] {
            existingTitle = items.compactMap { ($0["plain_text"] as? String) ?? (($0["text"] as? [String: Any])?["content"] as? String) }.joined()
        }
        let targetKey = normalizeTitleForMatch(context.title.isEmpty ? "會議紀要" : context.title)
        let existingKey = normalizeTitleForMatch(existingTitle)
        guard !targetKey.isEmpty, !existingKey.isEmpty, targetKey == existingKey else {
            return false
        }

        if let normalizedTime = DeliveryHKTDate.normalizeTime(context.time) {
            guard existingStart.contains("T"),
                  let targetDate = parseNotionISO8601("\(context.date)T\(normalizedTime.time):00+08:00"),
                  let existingDate = parseNotionISO8601(existingStart) else {
                return false
            }
            return abs(existingDate.timeIntervalSince(targetDate)) <= 60.0
        }

        return !existingStart.contains("T") && existingStart.hasPrefix(context.date)
    }

    private func findExistingMeetingPage(
        trimmedBase: String,
        databaseId: String,
        token: String,
        context: DeliveryContext
    ) async throws -> (id: String, url: String?)? {
        let cleanDate = context.date.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanDate.isEmpty else { return nil }

        let encodedDb = databaseId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? databaseId
        guard let queryURL = URL(string: "\(trimmedBase)/databases/\(encodedDb)/query") else {
            return nil
        }

        let dayFilter: [String: Any] = [
            "and": [
                ["property": "會議日期", "date": ["on_or_after": "\(cleanDate)T00:00:00+08:00"]],
                ["property": "會議日期", "date": ["on_or_before": "\(cleanDate)T23:59:59+08:00"]]
            ]
        ]

        let filter: [String: Any]
        if let driveURL = context.driveURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           Self.isValidHTTPSURL(driveURL) {
            filter = [
                "or": [
                    ["property": "錄音雲端連結", "url": ["equals": driveURL]],
                    dayFilter
                ]
            ]
        } else {
            filter = dayFilter
        }

        let body: [String: Any] = [
            "filter": filter,
            "page_size": 50,
            "sorts": [["timestamp": "created_time", "direction": "ascending"]]
        ]

        let json: [String: Any]
        do {
            json = try await sendNotionJSON(url: queryURL, method: "POST", token: token, body: body)
        } catch let error as AppStoreError {
            if case .providerBadResponse(_, let message) = error,
               (message.contains("HTTP 400") || message.contains("HTTP 404")) {
                return nil
            }
            throw error
        }

        let results = (json["results"] as? [[String: Any]]) ?? []
        for page in results where Self.isMatchingPage(page, context: context) {
            if let id = (page["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
                let url = (page["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (id: id, url: url)
            }
        }
        return nil
    }

    // MARK: - Private Helpers

    private func sendNotionJSON(
        url: URL,
        method: String,
        token: String,
        body: [String: Any]
    ) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.notionVersion, forHTTPHeaderField: "Notion-Version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await httpTransport.send(request)
        try throwIfErrorResponse(response, data: data, provider: "Notion", knownSecret: token)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return json
    }

    private struct PropertySummaries {
        let whatWasSaid: String
        let myFollowUps: String
        let othersFollowUps: String
        let memoryRecall: String
        let decisions: String
        let attendees: String
    }

    private static func buildPropertySummaries(
        minutes: MeetingMinutesDocument,
        englishMinutes: MeetingMinutesDocument? = nil,
        followUps: FollowUpPartition,
        recallCues: [String]
    ) -> PropertySummaries {
        let exec = minutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let topicTitles = minutes.topics.map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var whatWasSaidRaw: String
        if !exec.isEmpty {
            whatWasSaidRaw = topicTitles.isEmpty ? exec : "\(exec)\n涵蓋議題：\(topicTitles.joined(separator: "、"))"
        } else {
            whatWasSaidRaw = topicTitles.isEmpty ? "（無摘要內容）" : "討論議題：\(topicTitles.joined(separator: "、"))"
        }
        if let enExec = englishMinutes?.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines),
           !enExec.isEmpty,
           whatWasSaidRaw.count < 1500 {
            whatWasSaidRaw += "\n\n[EN] \(enExec)"
        }

        var myLines: [String] = []
        for item in followUps.myFollowUps {
            let doneMark = item.status.lowercased() == "done" ? "[已完成] " : ""
            myLines.append("• \(doneMark)\(item.task)\(MinutesMarkdownRenderer.formatActionDetailsSuffix(item))")
        }
        for q in followUps.myOpenQuestions {
            let impact = (q.impact?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? "（影響：\(q.impact!)）" : ""
            myLines.append("• 【待回覆問題】\(q.question)\(impact)")
        }
        let myFollowUpsText = myLines.isEmpty ? "（本次會議無指派給本人的待辦）" : myLines.joined(separator: "\n")

        var othersLines: [String] = []
        for item in followUps.othersFollowUps {
            let doneMark = item.status.lowercased() == "done" ? "[已完成] " : ""
            othersLines.append("• [\(item.owner)] \(doneMark)\(item.task)\(MinutesMarkdownRenderer.formatActionDetailsSuffix(item))")
        }
        for q in followUps.othersOpenQuestions {
            let impact = (q.impact?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? "（影響：\(q.impact!)）" : ""
            let owner = q.owner ?? "他人"
            othersLines.append("• [\(owner)] 【待回覆問題】\(q.question)\(impact)")
        }
        let othersFollowUpsText = othersLines.isEmpty ? "（本次會議無需追蹤進度的他人待辦）" : othersLines.joined(separator: "\n")

        let memoryRecallText = recallCues.isEmpty ? "（請展開內文檢視討論脈絡）" : "🧠 \(recallCues.joined(separator: "｜"))"

        let decisionsText = minutes.decisions.isEmpty
            ? "（無重要決議）"
            : minutes.decisions.map { dec in
                let rationale = (dec.rationale?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? "（\(dec.rationale!)）" : ""
                let idPrefix = dec.id.isEmpty ? "" : "\(dec.id)："
                return "\(idPrefix)\(dec.decision)\(rationale)"
            }.joined(separator: "\n")

        let attendeesText = minutes.metadata.attendees.isEmpty
            ? "未指定"
            : minutes.metadata.attendees.joined(separator: "、")

        return PropertySummaries(
            whatWasSaid: truncateSummary(whatWasSaidRaw),
            myFollowUps: truncateSummary(myFollowUpsText),
            othersFollowUps: truncateSummary(othersFollowUpsText),
            memoryRecall: truncateSummary(memoryRecallText),
            decisions: truncateSummary(decisionsText),
            attendees: truncateSummary(attendeesText)
        )
    }

    private static func truncateSummary(_ text: String, maxChars: Int = 1900) -> String {
        let normalized = TraditionalChineseNormalizer.normalize(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count > maxChars else { return normalized }
        return String(normalized.prefix(max(1, maxChars - 1))) + "…"
    }

    private static func isValidHTTPSURL(_ value: String) -> Bool {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else {
            return false
        }
        return scheme == "https" && !(url.host ?? "").isEmpty
    }

    private static func makeDividerBlock() -> [String: Any] {
        [
            "object": "block",
            "type": "divider",
            "divider": [String: Any]()
        ]
    }

    private static func makeHeadingBlock(level: Int, text: String, normalizeChinese: Bool = true) -> [String: Any] {
        let key = level == 1 ? "heading_1" : (level == 3 ? "heading_3" : "heading_2")
        return [
            "object": "block",
            "type": key,
            key: ["rich_text": chunkRichText(text, normalizeChinese: normalizeChinese)]
        ]
    }

    private static func makeParagraphBlock(_ text: String, normalizeChinese: Bool = true) -> [String: Any] {
        [
            "object": "block",
            "type": "paragraph",
            "paragraph": ["rich_text": chunkRichText(text, normalizeChinese: normalizeChinese)]
        ]
    }

    private static func makeBulletedBlock(_ text: String, normalizeChinese: Bool = true) -> [String: Any] {
        [
            "object": "block",
            "type": "bulleted_list_item",
            "bulleted_list_item": ["rich_text": chunkRichText(text, normalizeChinese: normalizeChinese)]
        ]
    }

    private static func makeNumberedBlock(_ text: String, normalizeChinese: Bool = true) -> [String: Any] {
        [
            "object": "block",
            "type": "numbered_list_item",
            "numbered_list_item": ["rich_text": chunkRichText(text, normalizeChinese: normalizeChinese)]
        ]
    }

    private static func makeToDoBlock(_ text: String, checked: Bool, normalizeChinese: Bool = true) -> [String: Any] {
        [
            "object": "block",
            "type": "to_do",
            "to_do": [
                "rich_text": chunkRichText(text, normalizeChinese: normalizeChinese),
                "checked": checked
            ]
        ]
    }

    private static func makeCalloutBlock(_ text: String, emoji: String, normalizeChinese: Bool = true) -> [String: Any] {
        [
            "object": "block",
            "type": "callout",
            "callout": [
                "icon": ["type": "emoji", "emoji": emoji],
                "rich_text": chunkRichText(text, normalizeChinese: normalizeChinese)
            ]
        ]
    }
}

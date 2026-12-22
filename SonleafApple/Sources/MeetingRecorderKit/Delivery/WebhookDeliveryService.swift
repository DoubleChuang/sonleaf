import MeetingRecorderCore
import Foundation

public final class WebhookDeliveryService: @unchecked Sendable {
    private let httpTransport: any HTTPTransport

    public init(httpTransport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.httpTransport = httpTransport
    }

    public func deliver(
        config: WebhookDeliveryConfig,
        context: DeliveryContext,
        keychain: any KeychainStoring
    ) async -> DeliveryDestinationResult {
        guard config.enabled else {
            return DeliveryDestinationResult(
                destination: .webhook,
                status: .skipped,
                summary: uiText("未啟用 Webhook 傳送。")
            )
        }

        var tokenForRedaction = ""
        do {
            let endpointURL = try URLSecurityValidator.validateHTTPSOrLoopback(config.endpointURL)
            let token = (try? keychain.loadSecret(for: .webhookBearerToken))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            tokenForRedaction = token

            let payload = Self.buildPayload(format: config.payloadFormat, context: context)
            let bodyData = try JSONSerialization.data(withJSONObject: payload)

            var request = URLRequest(url: endpointURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            request.httpBody = bodyData

            let (data, response) = try await httpTransport.send(request)
            try throwIfErrorResponse(response, data: data, provider: "Webhook", knownSecret: token)

            return DeliveryDestinationResult(
                destination: .webhook,
                status: .succeeded,
                summary: uiText("已將會議紀要推送至 Webhook（{0}）。", config.payloadFormat.displayName)
            )
        } catch {
            let redacted = SecretRedactor.redact(
                error.localizedDescription,
                knownSecrets: [config.endpointURL, tokenForRedaction]
            )
            return DeliveryDestinationResult(
                destination: .webhook,
                status: .failed,
                summary: uiText("Webhook 傳送失敗。"),
                errorMessage: redacted
            )
        }
    }

    public static func buildPayload(
        format: WebhookPayloadFormat,
        context: DeliveryContext
    ) -> [String: Any] {
        let normalizedMinutes = context.minutes.normalizedForWrittenTraditionalChinese()
        let title = TraditionalChineseNormalizer.normalize(context.title)
        let summary = normalizedMinutes.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let followUps = MinutesMarkdownRenderer.partitionFollowUps(minutes: normalizedMinutes)
        let attendeesText = context.attendees.isEmpty ? "未指定" : context.attendees.joined(separator: "、")
        let driveLink = context.driveURL?.trimmingCharacters(in: .whitespacesAndNewlines)

        switch format {
        case .genericJSON:
            let decisionsArray: [[String: Any]] = normalizedMinutes.decisions.map { d in
                [
                    "id": d.id,
                    "decision": d.decision,
                    "owner": d.owner ?? "",
                    "rationale": d.rationale ?? ""
                ]
            }
            let actionsArray: [[String: Any]] = normalizedMinutes.actionItems.map { item in
                [
                    "id": item.id,
                    "task": item.task,
                    "owner": item.owner,
                    "dueDate": item.dueDate ?? "",
                    "priority": item.priority,
                    "status": item.status
                ]
            }
            var payload: [String: Any] = [
                "event": "meeting.minutes.ready",
                "title": title,
                "date": context.date,
                "time": context.time ?? "",
                "followUpStatus": followUps.followUpStatus,
                "attendees": context.attendees,
                "executiveSummary": summary,
                "decisions": decisionsArray,
                "actionItems": actionsArray,
                "nextSteps": normalizedMinutes.nextSteps,
                "markdown": context.minutesMarkdown
            ]
            if let driveLink, !driveLink.isEmpty {
                payload["driveUrl"] = driveLink
            }
            if let obsidianPath = context.obsidianPath, !obsidianPath.isEmpty {
                payload["obsidianPath"] = obsidianPath
            }
            return payload

        case .slackBlock:
            var headerLines = [
                "*\(title)*",
                "日期：\(context.date)\(context.time.map { " \($0) (HKT)" } ?? "") ｜ 跟進狀態：\(followUps.followUpStatus)",
                "與會人員：\(attendeesText)"
            ]
            if let driveLink, !driveLink.isEmpty {
                headerLines.append("錄音檔連結：<\(driveLink)|開啟 Google Drive 錄音>")
            }

            var blocks: [[String: Any]] = [
                [
                    "type": "header",
                    "text": [
                        "type": "plain_text",
                        "text": String("會議紀要：\(title)".prefix(150))
                    ]
                ],
                [
                    "type": "section",
                    "text": [
                        "type": "mrkdwn",
                        "text": headerLines.joined(separator: "\n")
                    ]
                ],
                [
                    "type": "section",
                    "text": [
                        "type": "mrkdwn",
                        "text": "*核心摘要*\n\(String(summary.prefix(2800)))"
                    ]
                ]
            ]

            let actionLines = normalizedMinutes.actionItems.prefix(10).map { item in
                "• [\(item.owner)] \(item.task)\(MinutesMarkdownRenderer.formatActionDetailsSuffix(item))"
            }
            if !actionLines.isEmpty {
                blocks.append([
                    "type": "section",
                    "text": [
                        "type": "mrkdwn",
                        "text": "*待辦事項*\n\(actionLines.joined(separator: "\n"))"
                    ]
                ])
            }

            return [
                "text": "會議紀要：\(title)（\(context.date)）",
                "blocks": blocks
            ]

        case .discordEmbed:
            var fields: [[String: Any]] = [
                ["name": "會議日期", "value": context.date, "inline": true],
                ["name": "跟進狀態", "value": followUps.followUpStatus, "inline": true],
                ["name": "與會人員", "value": String(attendeesText.prefix(1024)), "inline": false]
            ]
            if !normalizedMinutes.decisions.isEmpty {
                let decText = normalizedMinutes.decisions.prefix(6)
                    .map { "• \($0.id)：\($0.decision)" }
                    .joined(separator: "\n")
                fields.append(["name": "重要決議", "value": String(decText.prefix(1024)), "inline": false])
            }
            if !normalizedMinutes.actionItems.isEmpty {
                let actText = normalizedMinutes.actionItems.prefix(8)
                    .map { "• [\($0.owner)] \($0.task)" }
                    .joined(separator: "\n")
                fields.append(["name": "待辦事項", "value": String(actText.prefix(1024)), "inline": false])
            }
            if let driveLink, !driveLink.isEmpty {
                fields.append(["name": "錄音檔連結", "value": driveLink, "inline": false])
            }

            let embed: [String: Any] = [
                "title": String("會議紀要：\(title)".prefix(256)),
                "description": String(summary.prefix(4000)),
                "color": 3_447_003,
                "fields": fields
            ]
            return [
                "content": "已完成《\(title)》會議紀要整理。",
                "embeds": [embed]
            ]
        }
    }
}

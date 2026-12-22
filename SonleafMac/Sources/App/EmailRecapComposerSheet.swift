import MeetingRecorderCore
import Foundation
import AppKit
import SwiftUI
import WebKit
import MacRecorderCore
import MeetingRecorderKit

private enum RecapPreviewMode: String, CaseIterable, Identifiable {
    case formatted = "視覺排版預覽"
    case plainText = "純文字預覽"

    var id: String { rawValue }
}

struct EmailRecapSheetTarget: Identifiable {
    let id = UUID()
    let item: ArchivedRecordingItem
    let initialLanguage: EmailRecapLanguage?
}

// A sheet owns one immutable minutes snapshot. Header fields, attachments,
// preview format and recorder ticks never affect the two message bodies.
struct RecapPreview: Sendable {
    struct Key: Equatable, Sendable {
        let language: EmailRecapLanguage
        let includeLinks: Bool
        let hasTranslation: Bool
    }

    let key: Key
    let htmlBody: String
    let plainTextBody: String

    static func render(key: Key, minutes: ResolvedEmailMinutesData, english: MeetingMinutesDocument?,
                       sourceTag: String) async throws -> RecapPreview {
        try Task.checkCancellation()
        let drive = key.includeLinks ? minutes.driveURL : nil
        let notion = key.includeLinks ? minutes.notionPageURL : nil
        let html = EmailMIMEBuilder.renderHTMLBody(
            minutes: minutes.chineseMinutes, englishMinutes: english, language: key.language,
            driveURL: drive, notionURL: notion, sourceTag: sourceTag
        )
        try Task.checkCancellation()
        let plain = EmailMIMEBuilder.renderPlainTextBody(
            minutes: minutes.chineseMinutes, englishMinutes: english, language: key.language,
            driveURL: drive, notionURL: notion, sourceTag: sourceTag
        )
        try Task.checkCancellation()
        return RecapPreview(key: key, htmlBody: html, plainTextBody: plain)
    }
}

@MainActor
private final class EmailRecapComposerState: ObservableObject {
    @Published var selectedLanguage: EmailRecapLanguage = .chinese
    @Published var recipientsText: String = ""
    @Published var ccText: String = ""
    @Published var subjectText: String = ""
    @Published var hasCustomSubject: Bool = false
    @Published var attachMarkdown: Bool = true
    @Published var includeLinks: Bool = true
    @Published var previewMode: RecapPreviewMode = .formatted

    @Published var preview: RecapPreview?
    @Published var isLoading = true
    @Published var resolvedData: ResolvedEmailMinutesData? = nil
    @Published var cachedEnglishMinutes: MeetingMinutesDocument? = nil
    @Published var isTranslatingEnglish: Bool = false
    @Published var isSendingDirect: Bool = false
    @Published var statusBanner: String? = nil
    @Published var errorBanner: String? = nil
}

struct EmailRecapComposerSheet: View {
    let item: ArchivedRecordingItem
    let initialLanguage: EmailRecapLanguage?
    let viewModel: RecorderViewModel
    @ObservedObject var workflow: MacWorkflowController
    @Environment(\.dismiss) private var dismiss

    @StateObject private var state = EmailRecapComposerState()

    private var effectiveEnglishMinutes: MeetingMinutesDocument? {
        state.cachedEnglishMinutes ?? state.resolvedData?.englishMinutes
    }

    private var needsEnglishTranslation: Bool {
        state.selectedLanguage != .chinese && effectiveEnglishMinutes == nil
    }

    private var hasAnyExternalLink: Bool {
        let drive = state.resolvedData?.driveURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let notion = state.resolvedData?.notionPageURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !drive.isEmpty || !notion.isEmpty
    }

    private var previewKey: RecapPreview.Key {
        .init(language: state.selectedLanguage, includeLinks: state.includeLinks,
              hasTranslation: effectiveEnglishMinutes != nil)
    }

    private var currentPreview: RecapPreview? {
        state.preview?.key == previewKey ? state.preview : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "envelope.badge.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(uiText("發送會議 Recap 郵件"))
                        .font(.title3.weight(.semibold))
                    Text("\(item.title) · \(item.formattedDateTime)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(uiText("關閉")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            if state.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.resolvedData == nil {
                VStack(spacing: 14) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text(uiText("此錄音尚未產出結構化會議紀要"))
                        .font(.headline)
                    Text(state.errorBanner ?? uiText("請先在主畫面點擊「重新整理」產出會議紀要，即可一鍵生成中／英／雙語 Recap 郵件。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                    HStack(spacing: 10) {
                        Button(uiText("立即重新整理產出紀要")) {
                            dismiss()
                            Task { await viewModel.reprocessRecording(item) }
                        }
                        .buttonStyle(.borderedProminent)
                        Button(uiText("關閉")) {
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                VStack(spacing: 12) {
                    // 1. Hero Language Selector Card
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(uiText("選擇郵件 Recap 語言"), systemImage: "globe")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if effectiveEnglishMinutes != nil {
                                Label(uiText("中英文紀要皆已就緒"), systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else {
                                Label(uiText("已有中文紀要（英文可即時翻譯）"), systemImage: "sparkles")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Picker(uiText("Recap 語言"), selection: $state.selectedLanguage) {
                            ForEach(EmailRecapLanguage.allCases) { lang in
                                Text(lang.shortLabel).tag(lang)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .onChange(of: state.selectedLanguage) { _, newLang in
                            if !state.hasCustomSubject {
                                refreshAutoSubject(for: newLang)
                            }
                            state.errorBanner = nil
                        }

                        HStack(spacing: 12) {
                            Text(uiText("內容涵蓋：會議核心重點（Bullet Points）、Follow-up 行動清單（負責人／期限／優先級）、重要決議與依據、待確認事項、風險與各議題詳情。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if workflow.deliverySettings.email.recapLanguage != state.selectedLanguage {
                                Button(uiText("設為預設語言")) {
                                    workflow.saveDefaultEmailRecapLanguage(state.selectedLanguage)
                                    state.statusBanner = uiText("已將預設郵件 Recap 語言設為「{0}」。", state.selectedLanguage.shortLabel)
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            } else {
                                Text(uiText("目前為預設語言"))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }

                        if needsEnglishTranslation {
                            HStack(spacing: 10) {
                                Image(systemName: "character.book.closed.fill")
                                    .foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(uiText("此筆錄音尚未建立英文版紀要（.minutes.en.json）"))
                                        .font(.caption.weight(.semibold))
                                    Text(uiText("點擊右側按鈕立即翻譯並快取英文 Recap，之後重開即可秒速載入。"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    Task { await translateEnglishNow() }
                                } label: {
                                    if state.isTranslatingEnglish {
                                        HStack(spacing: 6) {
                                            ProgressView().controlSize(.small)
                                            Text(uiText("翻譯中…"))
                                        }
                                    } else {
                                        Label(uiText("立即產出英文 Recap"), systemImage: "sparkles")
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(state.isTranslatingEnglish)
                            }
                            .padding(10)
                            .background(Color.orange.opacity(0.10))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    .padding(12)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                    // 2. Recipients & Subject Fields
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Text(uiText("收件人 (To)"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 72, alignment: .trailing)
                            TextField(
                                uiText("可留空（於郵件 App 再輸入）或填寫多筆信箱，以逗號分隔"),
                                text: $state.recipientsText
                            )
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)

                            Text(uiText("副本 (CC)"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 60, alignment: .trailing)
                            TextField(uiText("選填"), text: $state.ccText)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .frame(maxWidth: 185)
                        }

                        HStack(spacing: 10) {
                            Text(uiText("郵件主旨"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 72, alignment: .trailing)
                            TextField(uiText("郵件主旨"), text: Binding(
                                get: { state.subjectText },
                                set: { newVal in
                                    state.subjectText = newVal
                                    state.hasCustomSubject = true
                                }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)

                            if state.hasCustomSubject {
                                Button(uiText("恢復預設")) {
                                    state.hasCustomSubject = false
                                    refreshAutoSubject(for: state.selectedLanguage)
                                }
                                .controlSize(.mini)
                                .buttonStyle(.bordered)
                            }
                        }

                        HStack(spacing: 18) {
                            Spacer().frame(width: 72)
                            Toggle(uiText("附加完整紀要 (.md)"), isOn: $state.attachMarkdown)
                                .toggleStyle(.checkbox)
                                .controlSize(.small)
                            if hasAnyExternalLink {
                                Toggle(uiText("納入雲端錄音／Notion 連結"), isOn: $state.includeLinks)
                                    .toggleStyle(.checkbox)
                                    .controlSize(.small)
                            }
                            Spacer()
                            Picker(uiText("預覽格式"), selection: $state.previewMode) {
                                ForEach(RecapPreviewMode.allCases) { mode in
                                    Text(uiText(mode.rawValue)).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                            .frame(width: 190)
                        }
                    }

                    // 3. Live Executive Preview
                    Group {
                        if let payload = currentPreview {
                            if state.previewMode == .formatted {
                                RichHTMLRecapPreviewView(html: payload.htmlBody) {
                                    if payload.key == previewKey { state.previewMode = .plainText }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1)
                                )
                            } else {
                                ScrollView {
                                    Text(payload.plainTextBody)
                                        .font(.system(.callout, design: .monospaced))
                                        .lineSpacing(4)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(14)
                                }
                                .background(Color(nsColor: .textBackgroundColor))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1)
                                )
                            }
                        } else {
                            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(minHeight: 240, maxHeight: .infinity)
                    .task(id: previewKey) { [key = previewKey] in
                        guard let data = state.resolvedData, state.preview?.key != key else { return }
                        guard let rendered = try? await RecapPreview.render(
                            key: key, minutes: data, english: effectiveEnglishMinutes, sourceTag: item.sourceTag
                        ), !Task.isCancelled, key == previewKey else { return }
                        state.preview = rendered
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

                if let statusBanner = state.statusBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(statusBanner)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 7)
                    .background(Color.green.opacity(0.08))
                }

                if let errorBanner = state.errorBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(errorBanner)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 7)
                    .background(Color.red.opacity(0.08))
                }

                Divider()

                // Action Footer
                HStack(spacing: 10) {
                    Menu {
                        Button(uiText("複製富文字（貼至 Gmail／Outlook 保留排版）")) {
                            copyRecapToPasteboard(richHTML: true)
                        }
                        Button(uiText("複製純文字版本")) {
                            copyRecapToPasteboard(richHTML: false)
                        }
                    } label: {
                        Label(uiText("複製內容"), systemImage: "doc.on.doc")
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()

                    Spacer()

                    if workflow.canSendDirectEmail {
                        Button {
                            openInAppleMail()
                        } label: {
                            Label(uiText("在「郵件」App 開啟草稿"), systemImage: "envelope.open")
                        }
                        .buttonStyle(.bordered)
                        .disabled(state.isTranslatingEnglish || state.isSendingDirect)

                        Button {
                            Task { await sendDirectlyViaConfiguredChannel() }
                        } label: {
                            if state.isSendingDirect {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text(uiText("寄送中…"))
                                }
                            } else {
                                let channel = workflow.deliverySettings.email.method == .directSMTP
                                    ? "SMTP"
                                    : workflow.deliverySettings.email.transactionalProvider.displayName
                                Label(uiText("直接透過 {0} 寄出", channel), systemImage: "paperplane.fill")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(state.isTranslatingEnglish || state.isSendingDirect)
                    } else {
                        Button {
                            openInAppleMail()
                        } label: {
                            Label(uiText("在「郵件」App 開啟草稿"), systemImage: "paperplane.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(state.isTranslatingEnglish)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .disabled(currentPreview == nil)
            }
        }
        .frame(width: 780, height: 690)
        .task { await loadInitialData() }
    }

    private func loadInitialData() async {
        guard state.resolvedData == nil else { return }
        state.isLoading = true
        defer { state.isLoading = false }
        let emailCfg = workflow.deliverySettings.email
        state.selectedLanguage = initialLanguage ?? emailCfg.recapLanguage
        state.attachMarkdown = emailCfg.attachMarkdownFile
        if !emailCfg.recipientEmails.isEmpty {
            state.recipientsText = emailCfg.recipientEmails.joined(separator: ", ")
        } else if !emailCfg.senderEmail.isEmpty {
            state.recipientsText = emailCfg.senderEmail
        }
        state.ccText = emailCfg.ccEmails.joined(separator: ", ")

        do {
            let resolved = try await workflow.loadRecapPreview(for: item)
            guard !Task.isCancelled else { return }
            state.resolvedData = resolved
            state.hasCustomSubject = false
            refreshAutoSubject(for: state.selectedLanguage)
        } catch {
            guard !Task.isCancelled else { return }
            state.resolvedData = nil
            state.errorBanner = error.localizedDescription
        }
    }

    private func refreshAutoSubject(for language: EmailRecapLanguage) {
        guard let resolved = state.resolvedData else { return }
        state.subjectText = EmailMIMEBuilder.renderSubject(
            template: workflow.deliverySettings.email.subjectTemplate,
            title: resolved.chineseMinutes.metadata.title,
            englishTitle: effectiveEnglishMinutes?.metadata.title,
            date: resolved.chineseMinutes.metadata.date.isEmpty ? item.dateString : resolved.chineseMinutes.metadata.date,
            language: language
        )
    }

    private func translateEnglishNow() async {
        guard !state.isTranslatingEnglish else { return }
        state.errorBanner = nil
        state.statusBanner = nil
        state.isTranslatingEnglish = true
        defer { state.isTranslatingEnglish = false }

        do {
            let english = try await workflow.generateEnglishMinutesOnDemand(for: item)
            state.cachedEnglishMinutes = english
            if !state.hasCustomSubject {
                refreshAutoSubject(for: state.selectedLanguage)
            }
            state.statusBanner = uiText("已產出並快取英文版會議 Recap，可直接預覽與寄出。")
            viewModel.refreshLibrary()
        } catch {
            state.errorBanner = uiText("英文翻譯未完成：{0}", error.localizedDescription)
        }
    }

    private func parseRecipientsForSend(allowEmpty: Bool) throws -> (to: [String], cc: [String]) {
        let rawTo = state.recipientsText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawCC = state.ccText.trimmingCharacters(in: .whitespacesAndNewlines)
        let to = rawTo.isEmpty ? [] : try EmailAddressValidator.parseAddressList(rawTo)
        let cc = rawCC.isEmpty ? [] : try EmailAddressValidator.parseAddressList(rawCC)
        if !allowEmpty && to.isEmpty {
            throw AppStoreError.invalidInput(uiText("直接寄出前請填寫至少一位收件人電子郵件地址。"))
        }
        return (to, cc)
    }

    private func openInAppleMail() {
        state.errorBanner = nil
        state.statusBanner = nil
        do {
            let parsed = try parseRecipientsForSend(allowEmpty: true)
            let payload = try workflow.buildMailComposePayload(
                for: item,
                language: state.selectedLanguage,
                recipientsOverride: parsed.to,
                ccOverride: parsed.cc,
                subjectOverride: state.subjectText,
                attachMarkdown: state.attachMarkdown,
                includeLinks: state.includeLinks,
                allowEmptyRecipients: true,
                englishMinutesOverride: effectiveEnglishMinutes
            )
            let outcome = workflow.presentMailComposePayload(payload)
            if outcome.opened {
                let msg = uiText("已開啟「{0}」郵件草稿：{1}", state.selectedLanguage.shortLabel, outcome.message)
                viewModel.lastPipelineSummary = msg
                viewModel.statusMessage = msg
                dismiss()
            } else {
                state.errorBanner = outcome.message
            }
        } catch {
            state.errorBanner = error.localizedDescription
        }
    }

    private func sendDirectlyViaConfiguredChannel() async {
        guard !state.isSendingDirect else { return }
        state.errorBanner = nil
        state.statusBanner = nil
        state.isSendingDirect = true
        defer { state.isSendingDirect = false }

        do {
            let parsed = try parseRecipientsForSend(allowEmpty: false)
            let result = try await workflow.sendDirectEmail(
                for: item,
                language: state.selectedLanguage,
                recipients: parsed.to,
                cc: parsed.cc,
                subject: state.subjectText,
                attachMarkdown: state.attachMarkdown,
                includeLinks: state.includeLinks,
                englishMinutesOverride: effectiveEnglishMinutes
            )
            if result.status == .succeeded {
                let msg = uiText("已寄出「{0}」：{1}", state.selectedLanguage.shortLabel, result.summary)
                viewModel.lastPipelineSummary = msg
                viewModel.statusMessage = msg
                dismiss()
            } else {
                state.errorBanner = result.errorMessage ?? result.summary
            }
        } catch {
            state.errorBanner = error.localizedDescription
        }
    }

    private func copyRecapToPasteboard(richHTML: Bool) {
        guard let payload = currentPreview else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        if richHTML {
            pb.setString(payload.htmlBody, forType: .html)
            if let htmlData = payload.htmlBody.data(using: .utf8),
               let attr = try? NSAttributedString(
                data: htmlData,
                options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue
                ],
                documentAttributes: nil
               ),
               let rtfData = try? attr.data(
                from: NSRange(location: 0, length: attr.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
               ) {
                pb.setData(rtfData, forType: .rtf)
            }
            pb.setString(payload.plainTextBody, forType: .string)
            state.statusBanner = uiText("已複製「{0}」富文字內容，可直接貼至 Gmail、Outlook 或 Apple 郵件。", state.selectedLanguage.shortLabel)
        } else {
            pb.setString("\(state.subjectText)\n\n\(payload.plainTextBody)", forType: .string)
            state.statusBanner = uiText("已複製「{0}」純文字內容（含主旨）。", state.selectedLanguage.shortLabel)
        }
    }
}

// Display the existing email HTML directly. The preview cannot execute scripts,
// fetch remote content, follow links or persist browsing data.
struct RichHTMLRecapPreviewView: NSViewRepresentable {
    let html: String
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onFailure = onFailure
        guard coordinator.lastHTML != html else { return }
        coordinator.lastHTML = html
        let policy = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">"#
        guard let head = html.range(of: "<head>") else {
            Task { @MainActor in coordinator.onFailure?() }
            return
        }
        var document = html
        document.insert(contentsOf: policy, at: head.upperBound)
        coordinator.navigation = view.loadHTMLString(document, baseURL: nil)
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.navigationDelegate = nil
        view.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastHTML: String?
        var navigation: WKNavigation?
        var onFailure: (() -> Void)?

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let local = action.navigationType == .other && action.targetFrame?.isMainFrame == true
                && action.request.url?.absoluteString == "about:blank"
            decisionHandler(local ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if navigation === self.navigation { onFailure?() }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if navigation === self.navigation { onFailure?() }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            onFailure?()
        }
    }
}

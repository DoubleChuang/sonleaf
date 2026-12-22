import Foundation
import MeetingRecorderCore
import MeetingRecorderKit
import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

#if canImport(MessageUI)
import MessageUI
#endif

public enum MailComposeFallbackMode: Equatable, Sendable {
    case nativeMailComposer
    case mailtoURL(URL)
    case activityShareSheet
}

public enum MailComposeAvailability {
    @MainActor
    public static var canSendMail: Bool {
        #if canImport(MessageUI)
        return MFMailComposeViewController.canSendMail()
        #else
        return false
        #endif
    }

    @MainActor
    public static func resolvePresentationMode(
        for payload: MailComposePayload,
        canSendMailOverride: Bool? = nil,
        canOpenMailtoOverride: Bool? = nil
    ) -> MailComposeFallbackMode {
        let canNative = canSendMailOverride ?? canSendMail
        if canNative {
            return .nativeMailComposer
        }

        if let mailto = payload.mailtoURL() {
            let canOpenMailto: Bool
            if let canOpenMailtoOverride {
                canOpenMailto = canOpenMailtoOverride
            } else {
                #if canImport(UIKit)
                canOpenMailto = UIApplication.shared.canOpenURL(mailto)
                #else
                canOpenMailto = false
                #endif
            }
            if canOpenMailto {
                return .mailtoURL(mailto)
            }
        }

        return .activityShareSheet
    }

    public static func shareActivityItems(for payload: MailComposePayload) -> [Any] {
        var items: [Any] = [
            "\(payload.subject)\n\n\(payload.plainTextBody)"
        ]
        if let attachmentURL = payload.attachmentURL,
           FileManager.default.fileExists(atPath: attachmentURL.path) {
            items.append(attachmentURL)
        }
        return items
    }
}

#if canImport(MessageUI) && canImport(UIKit)
public struct NativeMailComposeView: UIViewControllerRepresentable {
    public let payload: MailComposePayload
    public let onFinished: (MFMailComposeResult?, Error?) -> Void

    public init(
        payload: MailComposePayload,
        onFinished: @escaping (MFMailComposeResult?, Error?) -> Void
    ) {
        self.payload = payload
        self.onFinished = onFinished
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onFinished: onFinished)
    }

    public func makeUIViewController(context: Context) -> UIViewController {
        // Safety guard: NEVER instantiate MFMailComposeViewController when canSendMail() is false.
        guard MFMailComposeViewController.canSendMail() else {
            return UIActivityViewController(
                activityItems: MailComposeAvailability.shareActivityItems(for: payload),
                applicationActivities: nil
            )
        }

        let composer = MFMailComposeViewController()
        composer.mailComposeDelegate = context.coordinator
        composer.setToRecipients(payload.to)
        if !payload.cc.isEmpty {
            composer.setCcRecipients(payload.cc)
        }
        composer.setSubject(payload.subject)
        composer.setMessageBody(payload.htmlBody, isHTML: true)

        if let attachmentURL = payload.attachmentURL,
           let data = try? Data(contentsOf: attachmentURL) {
            composer.addAttachmentData(
                data,
                mimeType: "text/markdown",
                fileName: attachmentURL.lastPathComponent
            )
        }
        return composer
    }

    public func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}

    @MainActor
    public final class Coordinator: NSObject, @preconcurrency MFMailComposeViewControllerDelegate {
        private let onFinished: (MFMailComposeResult?, Error?) -> Void

        init(onFinished: @escaping (MFMailComposeResult?, Error?) -> Void) {
            self.onFinished = onFinished
        }

        public func mailComposeController(
            _ controller: MFMailComposeViewController,
            didFinishWith result: MFMailComposeResult,
            error: Error?
        ) {
            controller.dismiss(animated: true)
            onFinished(result, error)
        }
    }
}
#endif

/// Presents Apple Mail composer when `MFMailComposeViewController.canSendMail()` is true,
/// or gracefully falls back to `mailto:` / `UIActivityViewController` Share Sheet so devices
/// without a configured Apple Mail account never crash.
public struct MailComposeSheet: View {
    public let payload: MailComposePayload
    public let onStatusUpdate: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showingShareSheet = false

    public init(
        payload: MailComposePayload,
        onStatusUpdate: @escaping (String) -> Void
    ) {
        self.payload = payload
        self.onStatusUpdate = onStatusUpdate
    }

    public var body: some View {
        #if canImport(MessageUI) && canImport(UIKit)
        if MailComposeAvailability.canSendMail {
            NativeMailComposeView(payload: payload) { result, error in
                if let error {
                    onStatusUpdate(uiText("郵件傳送未完成：{0}", error.localizedDescription))
                } else if let result {
                    switch result {
                    case .sent:
                        onStatusUpdate(uiText("已透過 Apple 郵件寄出會議紀要。"))
                    case .saved:
                        onStatusUpdate(uiText("已儲存至 Apple 郵件草稿匣。"))
                    case .cancelled:
                        onStatusUpdate(uiText("已取消郵件編輯。"))
                    case .failed:
                        onStatusUpdate(uiText("Apple 郵件寄送失敗，請檢查網路與寄件帳號設定。"))
                    @unknown default:
                        break
                    }
                }
                dismiss()
            }
        } else {
            fallbackSheet
        }
        #else
        fallbackSheet
        #endif
    }

    private var fallbackSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Label(uiText("尚未於系統設定 Apple 郵件帳號"), systemImage: "envelope.badge.shield.half.filled")
                    .font(.headline)

                Text(uiText("系統偵測到本裝置尚未啟用內建「郵件」帳號，為避免閃退，您可改用以下方式寄出會議紀要："))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 6) {
                    Text(uiText("主旨：{0}", payload.subject))
                        .font(.subheadline.weight(.semibold))
                    Text(uiText("收件人：{0}", payload.to.joined(separator: "、")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !payload.cc.isEmpty {
                        Text(uiText("副本：{0}", payload.cc.joined(separator: "、")))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                if let mailtoURL = payload.mailtoURL() {
                    Button {
                        #if canImport(UIKit)
                        UIApplication.shared.open(mailtoURL) { opened in
                            if opened {
                                onStatusUpdate(uiText("已透過外部郵件應用程式開啟會議紀要草稿。"))
                                dismiss()
                            } else {
                                showingShareSheet = true
                            }
                        }
                        #endif
                    } label: {
                        Label(uiText("開啟外部郵件 App（mailto）"), systemImage: "paperplane.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button {
                    showingShareSheet = true
                } label: {
                    Label(uiText("使用系統分享選單傳送（Gmail / Outlook / 檔案）"), systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Spacer()
            }
            .padding()
            .navigationTitle(uiText("郵件傳送替代方案"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(uiText("關閉")) {
                        dismiss()
                    }
                }
            }
            #if canImport(UIKit)
            .sheet(isPresented: $showingShareSheet) {
                ShareSheetView(activityItems: MailComposeAvailability.shareActivityItems(for: payload))
            }
            #endif
        }
    }
}

/// Interactive pre-send Meeting Recap email composer for iOS: lets the user choose
/// Chinese / English / Bilingual Recap, translate English on demand, preview bullet points
/// & follow-ups, edit recipients/subject, copy, open Apple Mail, or send via SMTP/API.
public struct IOSEmailRecapComposerSheet: View {
    public let item: RecordingItem
    @ObservedObject public var viewModel: RecorderViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedLanguage: EmailRecapLanguage = .chinese
    @State private var recipientsText: String = ""
    @State private var ccText: String = ""
    @State private var subjectText: String = ""
    @State private var hasCustomSubject: Bool = false
    @State private var attachMarkdown: Bool = true
    @State private var cachedEnglish: MeetingMinutesDocument? = nil
    @State private var isTranslatingEnglish: Bool = false
    @State private var isSendingDirect: Bool = false
    @State private var localStatus: String? = nil
    @State private var localError: String? = nil
    @State private var mailPayloadToPresent: MailComposePayload? = nil

    public init(item: RecordingItem, viewModel: RecorderViewModel) {
        self.item = item
        self.viewModel = viewModel
    }

    private var workflowResult: MeetingWorkflowResult? {
        viewModel.workflowResultsByFilePath[item.filePath]
    }

    private var effectiveEnglish: MeetingMinutesDocument? {
        cachedEnglish ?? workflowResult?.englishMinutes
    }

    private var needsEnglishTranslation: Bool {
        workflowResult != nil && selectedLanguage != .chinese && effectiveEnglish == nil
    }

    private var previewPayload: MailComposePayload {
        viewModel.buildMailComposePayload(
            for: item,
            language: selectedLanguage,
            recipientsOverride: [],
            ccOverride: [],
            subjectOverride: subjectText.isEmpty ? nil : subjectText,
            attachMarkdown: attachMarkdown,
            englishMinutesOverride: effectiveEnglish
        )
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section(uiText("選擇郵件 Recap 語言")) {
                    Picker(uiText("Recap 語言"), selection: $selectedLanguage) {
                        ForEach(EmailRecapLanguage.allCases) { lang in
                            Text(lang.shortLabel).tag(lang)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: selectedLanguage) { _, newLang in
                        if !hasCustomSubject {
                            refreshAutoSubject(for: newLang)
                        }
                        localError = nil
                    }

                    Text(uiText("包含會議核心重點（Bullet Points）、Follow-up 行動清單、重要決議與依據、待確認問題、風險與各議題討論詳情。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if viewModel.deliverySettings.email.recapLanguage != selectedLanguage {
                        Button(uiText("將「{0}」設為預設語言", selectedLanguage.shortLabel)) {
                            viewModel.saveDefaultEmailRecapLanguage(selectedLanguage)
                            localStatus = uiText("已更新預設郵件 Recap 語言為「{0}」。", selectedLanguage.shortLabel)
                        }
                        .font(.footnote)
                    }

                    if needsEnglishTranslation {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(uiText("此筆錄音尚未建立英文版 Recap，可立即進行 AI 翻譯："))
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Button {
                                Task { await translateEnglishNow() }
                            } label: {
                                if isTranslatingEnglish {
                                    HStack(spacing: 8) {
                                        ProgressView().controlSize(.small)
                                        Text(uiText("正在產出英文 Recap…"))
                                    }
                                } else {
                                    Label(uiText("立即產出英文 Recap"), systemImage: "sparkles")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isTranslatingEnglish)
                        }
                    }
                }

                Section(uiText("收件人與主旨")) {
                    TextField(uiText("收件人（可留空於郵件 App 填寫，多位逗號分隔）"), text: $recipientsText)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        #endif
                    TextField(uiText("副本 CC（選填）"), text: $ccText)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        #endif
                    TextField(uiText("郵件主旨"), text: Binding(
                        get: { subjectText },
                        set: { newVal in
                            subjectText = newVal
                            hasCustomSubject = true
                        }
                    ))
                    Toggle(uiText("附加完整紀要 (.md)"), isOn: $attachMarkdown)
                }

                if let localStatus {
                    Section {
                        Label(localStatus, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }
                }

                if let localError {
                    Section {
                        Label(localError, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section(uiText("郵件 Recap 預覽（{0}）", selectedLanguage.shortLabel)) {
                    Text(previewPayload.plainTextBody)
                        .font(.footnote)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Section {
                    Button {
                        openMailComposer()
                    } label: {
                        Label(uiText("開啟「郵件」草稿寄出"), systemImage: "envelope.open.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isTranslatingEnglish || isSendingDirect)

                    if viewModel.canSendDirectEmail && workflowResult != nil {
                        Button {
                            Task { await sendDirectly() }
                        } label: {
                            if isSendingDirect {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text(uiText("寄送中…"))
                                }
                                .frame(maxWidth: .infinity)
                            } else {
                                Label(uiText("直接透過已設定 SMTP／API 寄出"), systemImage: "paperplane.fill")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(isTranslatingEnglish || isSendingDirect)
                    }

                    #if canImport(UIKit)
                    Button {
                        UIPasteboard.general.string = "\(previewPayload.subject)\n\n\(previewPayload.plainTextBody)"
                        localStatus = uiText("已複製「{0}」Recap 內容至剪貼簿。", selectedLanguage.shortLabel)
                    } label: {
                        Label(uiText("複製 Recap 內容"), systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    #endif
                }
            }
            .navigationTitle(uiText("發送會議 Recap"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(uiText("關閉")) {
                        dismiss()
                    }
                }
            }
            .onAppear {
                selectedLanguage = viewModel.deliverySettings.email.recapLanguage
                attachMarkdown = viewModel.deliverySettings.email.attachMarkdownFile
                recipientsText = viewModel.deliverySettings.email.recipientEmails.joined(separator: ", ")
                ccText = viewModel.deliverySettings.email.ccEmails.joined(separator: ", ")
                cachedEnglish = workflowResult?.englishMinutes
                hasCustomSubject = false
                refreshAutoSubject(for: selectedLanguage)
            }
            .sheet(item: Binding(
                get: { mailPayloadToPresent.map { IOSMailPayloadWrapper(payload: $0) } },
                set: { mailPayloadToPresent = $0?.payload }
            )) { wrapper in
                MailComposeSheet(payload: wrapper.payload) { status in
                    viewModel.statusMessage = status
                    localStatus = status
                }
            }
        }
    }

    private func refreshAutoSubject(for language: EmailRecapLanguage) {
        let basePayload = viewModel.buildMailComposePayload(
            for: item,
            language: language,
            recipientsOverride: [],
            ccOverride: [],
            subjectOverride: nil,
            attachMarkdown: attachMarkdown,
            englishMinutesOverride: effectiveEnglish
        )
        subjectText = basePayload.subject
    }

    private func translateEnglishNow() async {
        guard !isTranslatingEnglish else { return }
        localError = nil
        localStatus = nil
        isTranslatingEnglish = true
        defer { isTranslatingEnglish = false }

        do {
            let english = try await viewModel.generateEnglishMinutesOnDemand(for: item)
            cachedEnglish = english
            if !hasCustomSubject {
                refreshAutoSubject(for: selectedLanguage)
            }
            localStatus = uiText("已完成英文版會議 Recap 翻譯。")
        } catch {
            localError = error.localizedDescription
        }
    }

    private func openMailComposer() {
        localError = nil
        do {
            let rawTo = recipientsText.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawCC = ccText.trimmingCharacters(in: .whitespacesAndNewlines)
            let to = rawTo.isEmpty ? [] : try EmailAddressValidator.parseAddressList(rawTo)
            let cc = rawCC.isEmpty ? [] : try EmailAddressValidator.parseAddressList(rawCC)
            mailPayloadToPresent = viewModel.buildMailComposePayload(
                for: item,
                language: selectedLanguage,
                recipientsOverride: to,
                ccOverride: cc,
                subjectOverride: subjectText,
                attachMarkdown: attachMarkdown,
                englishMinutesOverride: effectiveEnglish
            )
        } catch {
            localError = error.localizedDescription
        }
    }

    private func sendDirectly() async {
        guard !isSendingDirect else { return }
        localError = nil
        localStatus = nil
        isSendingDirect = true
        defer { isSendingDirect = false }

        do {
            let rawTo = recipientsText.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawCC = ccText.trimmingCharacters(in: .whitespacesAndNewlines)
            let to = rawTo.isEmpty ? [] : try EmailAddressValidator.parseAddressList(rawTo)
            guard !to.isEmpty else {
                localError = uiText("直接寄送前請至少填寫一位收件人電子郵件地址。")
                return
            }
            let cc = rawCC.isEmpty ? [] : try EmailAddressValidator.parseAddressList(rawCC)
            let result = try await viewModel.sendDirectEmail(
                for: item,
                language: selectedLanguage,
                recipients: to,
                cc: cc,
                subject: subjectText,
                attachMarkdown: attachMarkdown,
                englishMinutesOverride: effectiveEnglish
            )
            if result.status == .succeeded {
                viewModel.statusMessage = uiText("已寄出「{0}」：{1}", selectedLanguage.shortLabel, result.summary)
                dismiss()
            } else {
                localError = result.errorMessage ?? result.summary
            }
        } catch {
            localError = error.localizedDescription
        }
    }
}

private struct IOSMailPayloadWrapper: Identifiable {
    let id = UUID()
    let payload: MailComposePayload
}

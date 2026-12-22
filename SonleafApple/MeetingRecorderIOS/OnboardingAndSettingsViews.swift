import MeetingRecorderCore
import MeetingRecorderKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

public struct EndUserOnboardingSheet: View {
    @ObservedObject var viewModel: RecorderViewModel
    @Environment(\.dismiss) private var dismiss
    var openStudio: () -> Void = {}
    @State private var configure = false
    @StateObject private var draft = AISettingsDraft()

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if configure {
                        AISettingsPanel(draft: draft, automatic: $viewModel.autoProcessMinutesOnStop) { viewModel.reloadAI() }
                    } else {
                        InterfaceLanguagePicker().frame(maxWidth: .infinity, alignment: .trailing)
                        Image("SonleafMark").resizable().frame(width: 76, height: 76)
                            .clipShape(RoundedRectangle(cornerRadius: 18)).accessibilityHidden(true)
                        Text(uiText("聲箋 Sonleaf")).font(.largeTitle.bold())
                        Text(uiText("先錄下會議，稍後再整理重點。")).font(.title3)
                        Label(uiText("錄音不需要金鑰。開始前請取得與會者同意。"), systemImage: "mic")
                        Label(uiText("儲存位置　{0}", viewModel.storageConfig.interfaceName), systemImage: "folder")
                        Label(uiText("需要逐字稿或紀要時，可在設定連接自己的 AI 服務。"), systemImage: "text.bubble")
                        Button(uiText("進入錄音工作台")) {
                            viewModel.hasCompletedOnboarding = true
                            dismiss()
                            openStudio()
                        }.buttonStyle(.borderedProminent).controlSize(.large)
                        Button(uiText("設定 AI 與模型")) { configure = true }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
            }
            .toolbar {
                if configure {
                    ToolbarItem(placement: .cancellationAction) { Button(uiText("返回")) { configure = false }.disabled(draft.dirty) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(draft.dirty ? uiText("儲存並完成") : uiText("完成")) {
                        if draft.dirty && !draft.save() { return }
                        viewModel.reloadAI()
                        viewModel.hasCompletedOnboarding = true
                        dismiss()
                    }
                }
            }
        }
        .tint(.teal)
        .interactiveDismissDisabled(draft.dirty)
        .onAppear { viewModel.prepareAIEditor(draft) }
    }
}

public struct EndUserSettingsView: View {
    @ObservedObject private var viewModel: RecorderViewModel
    @StateObject private var draft = AISettingsDraft()
    @State private var showingOnboardingWizard = false
    @State private var activeFolderPicker: SettingsFolderPickerTarget?

    // Secret inputs (never bound to UserDefaults)
    @State private var smtpPasswordInput: String = ""
    @State private var emailAPIKeyInput: String = ""
    @State private var notionTokenInput: String = ""
    @State private var driveTokenInput: String = ""
    @State private var webhookTokenInput: String = ""

    // Email comma/newline text buffers
    @State private var recipientEmailsText: String = ""
    @State private var ccEmailsText: String = ""
    @State private var ownerAliasesText: String = ""
    @State private var isRestrictionsExpanded: Bool = false

    private enum SettingsFolderPickerTarget: Identifiable {
        case storage(AudioStoragePreset)
        case googleDriveDelivery
        case obsidianVault
        case legacyDriveExport

        var id: String {
            switch self {
            case .storage(let preset): return "storage_\(preset.rawValue)"
            case .googleDriveDelivery: return "gdrive"
            case .obsidianVault: return "obsidian"
            case .legacyDriveExport: return "legacy_drive"
            }
        }
    }

    public init(viewModel: RecorderViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    InterfaceLanguagePicker()
                } footer: {
                    Text(uiText("只更改介面語言，不會更改逐字稿或紀要語言。"))
                }
                Section(uiText("錄音")) {
                    NavigationLink { systemForm.navigationTitle(uiText("錄音與權限")) } label: {
                        Label(uiText("錄音與權限"), systemImage: "mic")
                    }
                    NavigationLink { storageForm.navigationTitle(uiText("儲存位置")) } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(uiText("儲存位置"))
                                Text(viewModel.storageConfig.interfaceName).font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "folder") }
                    }
                }
                Section(uiText("逐字稿與紀要")) {
                    NavigationLink { aiKeysForm.navigationTitle(uiText("AI 與模型")) } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(uiText("AI 與模型"))
                                Text(draft.dirty ? uiText("尚未儲存變更") : viewModel.isAIConfigured ? uiText("已設定") : uiText("選填，可先錄音"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "waveform.and.mic") }
                    }
                }
                Section(uiText("分享")) {
                    NavigationLink { emailForm.navigationTitle(uiText("電子郵件")) } label: {
                        Label(uiText("電子郵件"), systemImage: "envelope")
                    }
                    NavigationLink { destinationsForm.navigationTitle(uiText("同步平台")) } label: {
                        Label(uiText("同步平台"), systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
            .navigationTitle(uiText("設定"))
            .tint(.teal)
            .onAppear {
                viewModel.prepareAIEditor(draft)
                syncTextBuffersFromModel()
            }
            .onChange(of: showingOnboardingWizard) { _, isPresented in
                if !isPresented {
                    if !draft.dirty { draft.reset() }
                    syncTextBuffersFromModel()
                }
            }
            .sheet(isPresented: $showingOnboardingWizard) {
                EndUserOnboardingSheet(viewModel: viewModel)
            }
            #if canImport(UIKit)
            .sheet(item: $activeFolderPicker) { target in
                DocumentFolderPicker { result in
                    switch target {
                    case .storage(let preset):
                        viewModel.handlePickedStorageFolder(result, preset: preset)
                    case .googleDriveDelivery:
                        viewModel.handlePickedGoogleDriveSyncFolder(result)
                    case .obsidianVault:
                        viewModel.handlePickedObsidianVaultFolder(result)
                    case .legacyDriveExport:
                        viewModel.handlePickedDriveFolder(result)
                    }
                }
            }
            #endif
        }
    }

    private func syncTextBuffersFromModel() {
        recipientEmailsText = viewModel.deliverySettings.email.recipientEmails.joined(separator: ", ")
        ccEmailsText = viewModel.deliverySettings.email.ccEmails.joined(separator: ", ")
        ownerAliasesText = viewModel.deliverySettings.notion.ownerAliases.joined(separator: ", ")
    }

    // MARK: - Section 1: AI Keys & Models

    private var aiKeysForm: some View {
        ScrollView {
            AISettingsPanel(draft: draft, automatic: $viewModel.autoProcessMinutesOnStop) { viewModel.reloadAI() }
                .padding()
        }.navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Section 2: Audio Storage

    private var storageForm: some View {
        Form {
            Section(uiText("目前儲存位置")) {
                LabeledContent(uiText("使用中模式"), value: viewModel.storageConfig.activePreset.displayName)
                LabeledContent(uiText("目標資料夾"), value: viewModel.storageConfig.interfaceName)
                Toggle(uiText("依香港日期自動分類子資料夾 (YYYY-MM/YYYY-MM-DD)"), isOn: Binding(
                    get: { viewModel.storageConfig.archiveByDateSubfolders },
                    set: { viewModel.setArchiveByDateSubfolders($0) }
                ))
            }

            Section(uiText("切換錄音檔案儲存位置")) {
                Button {
                    viewModel.selectAppDocumentsStorage()
                } label: {
                    Label(uiText("App 檔案空間（預設）"), systemImage: "internaldrive")
                }

                Button {
                    activeFolderPicker = .storage(.iCloudDrive)
                } label: {
                    Label(uiText("選擇 iCloud Drive 資料夾"), systemImage: "icloud")
                }

                Button {
                    activeFolderPicker = .storage(.googleDriveSync)
                } label: {
                    Label(uiText("選擇 Google Drive 同步資料夾"), systemImage: "externaldrive.badge.icloud")
                }

                Button {
                    activeFolderPicker = .storage(.customFolder)
                } label: {
                    Label(uiText("選擇自訂本機／檔案 App 資料夾"), systemImage: "folder.badge.plus")
                }
            }

            Section(uiText("舊版 ReplayKit 自動匯出資料夾（選用）")) {
                Toggle(uiText("ReplayKit 返回前景時自動匯出"), isOn: $viewModel.autoExportEnabled)
                if let legacyFolder = viewModel.linkedFolderDisplayName {
                    LabeledContent(uiText("已連結資料夾"), value: legacyFolder)
                    Button(uiText("解除舊版資料夾連結"), role: .destructive) {
                        viewModel.unlinkDriveFolder()
                    }
                } else {
                    Button(uiText("連結 ReplayKit 專用匯出資料夾")) {
                        activeFolderPicker = .legacyDriveExport
                    }
                }
            }
        }
    }

    // MARK: - Section 3: Email Delivery

    private var emailForm: some View {
        Form {
            Section(uiText("寄件與收件人")) {
                Toggle(uiText("啟用電子郵件傳送會議紀要"), isOn: $viewModel.deliverySettings.email.enabled)
                TextField(uiText("寄件人顯示名稱"), text: $viewModel.deliverySettings.email.senderName)
                TextField(uiText("寄件人電子郵件"), text: $viewModel.deliverySettings.email.senderEmail)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.emailAddress)
                TextField(uiText("收件人電子郵件（逗號或換行分隔）"), text: $recipientEmailsText, axis: .vertical)
                    .lineLimit(2...4)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.emailAddress)
                TextField(uiText("副本 CC（選填，逗號分隔）"), text: $ccEmailsText)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.emailAddress)
                TextField(uiText("主旨範本"), text: $viewModel.deliverySettings.email.subjectTemplate)
                Picker(uiText("預設郵件 Recap 語言"), selection: $viewModel.deliverySettings.email.recapLanguage) {
                    ForEach(EmailRecapLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                Toggle(uiText("隨信附加 Markdown (.md) 紀要檔"), isOn: $viewModel.deliverySettings.email.attachMarkdownFile)
            }

            Section(uiText("寄送方式")) {
                Picker(uiText("傳送方式"), selection: $viewModel.deliverySettings.email.method) {
                    ForEach(EmailDeliveryMethod.allCases) { method in
                        Text(method.displayName).tag(method)
                    }
                }

                if viewModel.deliverySettings.email.method == .directSMTP {
                    Picker(uiText("SMTP 服務預設"), selection: Binding(
                        get: { viewModel.deliverySettings.email.smtpPreset },
                        set: { viewModel.applySMTPPreset($0) }
                    )) {
                        ForEach(SMTPProviderPreset.allCases) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }

                    TextField(uiText("SMTP 主機"), text: $viewModel.deliverySettings.email.smtpHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField(uiText("SMTP 連接埠 (587 / 465)"), value: $viewModel.deliverySettings.email.smtpPort, format: .number)
                        .keyboardType(.numberPad)
                    TextField(uiText("SMTP 登入帳號（留空同寄件人）"), text: $viewModel.deliverySettings.email.smtpUsername)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle(uiText("啟用 TLS / STARTTLS 安全連線"), isOn: $viewModel.deliverySettings.email.smtpUseTLS)
                    SecureField(uiText("SMTP 應用程式密碼（鑰匙圈加密）"), text: $smtpPasswordInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let masked = viewModel.maskedSecretPreview(for: .emailSmtpPassword) {
                        HStack {
                            Text(uiText("已儲存密碼：{0}", masked)).font(.caption).foregroundStyle(.green)
                            Spacer()
                            Button(uiText("清除"), role: .destructive) {
                                viewModel.deleteSecret(for: .emailSmtpPassword)
                            }.font(.caption)
                        }
                    }
                } else if viewModel.deliverySettings.email.method == .transactionalAPI {
                    Picker(uiText("郵件 API 服務"), selection: Binding(
                        get: { viewModel.deliverySettings.email.transactionalProvider },
                        set: { viewModel.applyEmailAPIProvider($0) }
                    )) {
                        ForEach(EmailAPIProvider.allCases) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }
                    TextField(uiText("API 端點網址"), text: $viewModel.deliverySettings.email.transactionalBaseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField(uiText("郵件服務 API 金鑰（鑰匙圈加密）"), text: $emailAPIKeyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let masked = viewModel.maskedSecretPreview(for: .emailProviderApiKey) {
                        HStack {
                            Text(uiText("已儲存金鑰：{0}", masked)).font(.caption).foregroundStyle(.green)
                            Spacer()
                            Button(uiText("清除"), role: .destructive) {
                                viewModel.deleteSecret(for: .emailProviderApiKey)
                            }.font(.caption)
                        }
                    }
                } else {
                    Text(uiText("生成會議紀要後，將自動開啟 iOS 內建「郵件」草稿或提供外部郵件／系統分享替代方案，無須輸入 SMTP 密碼。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button(uiText("儲存電子郵件設定")) {
                    if !smtpPasswordInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if viewModel.saveSecret(smtpPasswordInput, for: .emailSmtpPassword) {
                            smtpPasswordInput = ""
                        }
                    }
                    if !emailAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if viewModel.saveSecret(emailAPIKeyInput, for: .emailProviderApiKey) {
                            emailAPIKeyInput = ""
                        }
                    }
                    _ = viewModel.updateEmailRecipients(toText: recipientEmailsText, ccText: ccEmailsText)
                }
            }
        }
    }

    // MARK: - Section 4: Multi-App Delivery

    private var destinationsForm: some View {
        Form {
            Section(uiText("Google Drive 雲端同步")) {
                Toggle(uiText("啟用 Google Drive 傳送"), isOn: $viewModel.deliverySettings.googleDrive.enabled)
                if viewModel.deliverySettings.googleDrive.enabled {
                    Picker(uiText("傳送模式"), selection: $viewModel.deliverySettings.googleDrive.mode) {
                        ForEach(GoogleDriveDeliveryMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    if viewModel.deliverySettings.googleDrive.mode == .localSyncedFolder {
                        LabeledContent(uiText("目標資料夾"), value: viewModel.deliverySettings.googleDrive.folderDisplayName)
                        Button(uiText("選擇 Google Drive 資料夾（檔案 App）")) {
                            activeFolderPicker = .googleDriveDelivery
                        }
                    } else {
                        TextField(uiText("目標雲端資料夾 ID（選填）"), text: Binding(
                            get: { viewModel.deliverySettings.googleDrive.driveFolderId ?? "" },
                            set: { viewModel.deliverySettings.googleDrive.driveFolderId = $0.isEmpty ? nil : $0 }
                        ))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        SecureField("Google Drive OAuth Access Token", text: $driveTokenInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if let masked = viewModel.maskedSecretPreview(for: .googleDriveAccessToken) {
                            Text(uiText("已儲存權杖：{0}", masked)).font(.caption).foregroundStyle(.green)
                        }
                    }
                    Toggle(uiText("上傳錄音檔案"), isOn: $viewModel.deliverySettings.googleDrive.uploadAudioFile)
                    Toggle(uiText("上傳會議紀要 Markdown 與 JSON"), isOn: $viewModel.deliverySettings.googleDrive.uploadMinutesMarkdown)
                }
            }

            Section(uiText("Obsidian / Markdown 筆記庫")) {
                Toggle(uiText("啟用 Obsidian 同步"), isOn: $viewModel.deliverySettings.obsidian.enabled)
                if viewModel.deliverySettings.obsidian.enabled {
                    LabeledContent(uiText("筆記庫名稱"), value: viewModel.deliverySettings.obsidian.vaultDisplayName)
                    Button(uiText("選擇 Obsidian 筆記庫資料夾")) {
                        activeFolderPicker = .obsidianVault
                    }
                    TextField(uiText("逐字稿子資料夾名稱"), text: $viewModel.deliverySettings.obsidian.transcriptsSubfolder)
                    Toggle(uiText("同步寫入會議紀要摘要檔"), isOn: $viewModel.deliverySettings.obsidian.saveMinutesSummaryFile)
                }
            }

            Section(uiText("Notion 資料庫同步")) {
                Toggle(uiText("啟用 Notion 同步"), isOn: $viewModel.deliverySettings.notion.enabled)
                if viewModel.deliverySettings.notion.enabled {
                    TextField(uiText("Notion 資料庫 ID (Database ID)"), text: $viewModel.deliverySettings.notion.databaseId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField(uiText("備援母頁面 ID (選填 Page ID)"), text: $viewModel.deliverySettings.notion.fallbackParentPageId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField(uiText("本人別名（逗號分隔，用於區分我的待辦）"), text: $ownerAliasesText)
                    SecureField(uiText("Notion Integration Token（鑰匙圈加密）"), text: $notionTokenInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let masked = viewModel.maskedSecretPreview(for: .notionIntegrationToken) {
                        HStack {
                            Text(uiText("已儲存權杖：{0}", masked)).font(.caption).foregroundStyle(.green)
                            Spacer()
                            Button(uiText("清除"), role: .destructive) {
                                viewModel.deleteSecret(for: .notionIntegrationToken)
                            }.font(.caption)
                        }
                    }
                }
            }

            Section(uiText("Webhook 自動化整合 (Slack / Discord / Zapier)")) {
                Toggle(uiText("啟用 Webhook 傳送"), isOn: $viewModel.deliverySettings.webhook.enabled)
                if viewModel.deliverySettings.webhook.enabled {
                    Picker(uiText("格式"), selection: $viewModel.deliverySettings.webhook.payloadFormat) {
                        ForEach(WebhookPayloadFormat.allCases) { format in
                            Text(format.displayName).tag(format)
                        }
                    }
                    SecureField(uiText("Webhook HTTPS 網址"), text: $viewModel.deliverySettings.webhook.endpointURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField(uiText("Bearer 驗證權杖（選填）"), text: $webhookTokenInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let masked = viewModel.maskedSecretPreview(for: .webhookBearerToken) {
                        Text(uiText("已儲存權杖：{0}", masked)).font(.caption).foregroundStyle(.green)
                    }
                }
            }

            Section {
                Button(uiText("儲存所有同步平台設定")) {
                    if !driveTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if viewModel.saveSecret(driveTokenInput, for: .googleDriveAccessToken) { driveTokenInput = "" }
                    }
                    if !notionTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if viewModel.saveSecret(notionTokenInput, for: .notionIntegrationToken) { notionTokenInput = "" }
                    }
                    if !webhookTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if viewModel.saveSecret(webhookTokenInput, for: .webhookBearerToken) { webhookTokenInput = "" }
                    }
                    let parsedAliases = ownerAliasesText
                        .components(separatedBy: CharacterSet(charactersIn: ",，\n"))
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    if !parsedAliases.isEmpty {
                        viewModel.deliverySettings.notion.ownerAliases = parsedAliases
                    }
                    viewModel.saveDeliverySettings()
                }
            }
        }
    }

    // MARK: - Section 5: ReplayKit & System Compliance

    private var systemForm: some View {
        Form {
            Section(uiText("聲箋 Sonleaf")) {
                Button {
                    showingOnboardingWizard = true
                } label: {
                    Label(uiText("查看使用指南"), systemImage: "wand.and.stars")
                }.disabled(draft.dirty)
            }

            Section(uiText("ReplayKit 內部音訊設定")) {
                Toggle(uiText("廣播內錄時同步錄製麥克風"), isOn: $viewModel.includeMicInReplayKit)
                ForEach(ReplayKitGuidance.steps, id: \.self) { step in
                    Text(step)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(uiText("iOS／iPadOS 系統錄音權限與限制說明")) {
                DisclosureGroup(uiText("檢視詳細系統規範"), isExpanded: $isRestrictionsExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(uiText("• 傳統電話 (PSTN)：Apple iOS 系統全面禁止第三方 App 截取電信通話音訊，來電時麥克風錄音也會被系統中斷。"))
                        Text(uiText("• VoIP 會議軟體（Teams／Zoom／微信／騰訊會議）：ReplayKit 廣播可擷取支援 App 的媒體音訊，但若對方 App 啟用 CallKit 或語音通話模式，系統可能限制內部音訊輸出。"))
                        Text(uiText("• 語音辨識隱私：使用「Apple 內建語音」時，系統會優先採用裝置端離線辨識；若該語言（例如部分繁體中文語系）未提供離線模型，則會經由 Apple 語音辨識伺服器加密處理。"))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

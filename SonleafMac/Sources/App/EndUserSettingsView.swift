import MeetingRecorderCore
import Foundation
import AppKit
import SwiftUI
import MacRecorderCore
import MeetingRecorderKit

enum EndUserSettingsTab: String, CaseIterable, Identifiable {
    case aiKeys = "AI 與模型"
    case storage = "儲存位置"
    case delivery = "分享與同步"
    case recording = "錄音與權限"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .aiKeys: return "waveform.and.mic"
        case .storage: return "externaldrive.fill"
        case .delivery: return "paperplane.fill"
        case .recording: return "mic.fill"
        }
    }
}

@MainActor
private final class EndUserSettingsUIState: ObservableObject {
    @Published var selectedTab: EndUserSettingsTab = .aiKeys
    @Published var statusBanner: String?
    @Published var errorBanner: String?
}

struct EndUserSettingsView: View {
    @ObservedObject var viewModel: RecorderViewModel
    @ObservedObject var workflow: MacWorkflowController
    var initialTab: EndUserSettingsTab = .aiKeys
    @StateObject private var draft = AISettingsDraft()
    @StateObject private var delivery = DeliveryConfigurationEditorState()
    @State private var confirmClose = false
    @State private var confirmDelivery = false
    @State private var pendingSetup = false
    var onOpenOnboarding: () -> Void
    @Environment(\.dismiss) private var dismiss

    @StateObject private var ui = EndUserSettingsUIState()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 7) {
                        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 32, height: 32)
                        Text("Sonleaf").font(.title3.bold())
                    }.padding(.bottom, 20)
                    ForEach([EndUserSettingsTab.recording, .aiKeys, .storage, .delivery]) { tab in
                        Button {
                            ui.selectedTab = tab
                            ui.statusBanner = nil
                            ui.errorBanner = nil
                        } label: {
                            HStack {
                                Label(uiText(tab.rawValue), systemImage: tab.symbolName)
                                Spacer()
                                if tab == .aiKeys && draft.dirty {
                                    Image(systemName: "circle.fill").font(.system(size: 7)).accessibilityLabel(uiText("尚未儲存"))
                                }
                            }.padding(10)
                                .foregroundStyle(ui.selectedTab == tab ? Color.white : Color.primary)
                                .background(ui.selectedTab == tab ? Color.teal : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        Image(systemName: "globe").foregroundStyle(.secondary).accessibilityHidden(true)
                        InterfaceLanguagePicker().labelsHidden().frame(maxWidth: .infinity)
                    }.padding(.bottom, 6)
                    Button(uiText("使用指南"), systemImage: "questionmark.circle") {
                        pendingSetup = true
                        requestClose()
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                }.padding(16).frame(width: 218).background(.quaternary.opacity(0.4))
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    Text(uiText(ui.selectedTab.rawValue)).font(.title2.bold()).padding(20)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            switch ui.selectedTab {
                            case .aiKeys:
                                AISettingsPanel(draft: draft, automatic: $workflow.automaticProcessing) { workflow.reloadAllConfigs() }
                            case .storage:
                                AudioStorageEditorView(viewModel: viewModel, workflow: workflow,
                                    statusBanner: $ui.statusBanner, errorBanner: $ui.errorBanner)
                            case .delivery:
                                DeliveryConfigurationEditorView(workflow: workflow,
                                    statusBanner: $ui.statusBanner, errorBanner: $ui.errorBanner, state: delivery)
                            case .recording: recordingAndPermissionsSection
                            }
                        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
                    }.id(ui.selectedTab)
                }
            }
            Divider()
            HStack {
                if let error = ui.errorBanner { Text(interfaceNotice(error)).foregroundStyle(.red) }
                else if let status = ui.statusBanner { Text(interfaceNotice(status)).foregroundStyle(.green) }
                else if delivery.dirty { Text(uiText("分享設定尚未儲存")).foregroundStyle(.secondary) }
                else if draft.dirty { Text(uiText("AI 設定尚未儲存")).foregroundStyle(.secondary) }
                Spacer()
                Button(uiText("完成")) { pendingSetup = false; requestClose() }.keyboardShortcut(.cancelAction)
            }.padding(14)
        }
        .frame(width: 834, height: 620)
        .onAppear {
            ui.selectedTab = initialTab
            draft.prepare(store: workflow.aiConfigStore, keychain: workflow.keychain)
        }
        .interactiveDismissDisabled(draft.dirty || delivery.dirty)
        .alert(uiText("分享與同步設定尚未儲存"), isPresented: $confirmDelivery) {
            Button(uiText("返回分享設定")) { ui.selectedTab = .delivery }
            Button(uiText("放棄分享變更"), role: .destructive) {
                delivery.initialized = false
                delivery.clearInputs()
                if draft.dirty { confirmClose = true } else { close() }
            }
        }
        .alert(uiText("儲存 AI 設定？"), isPresented: $confirmClose) {
            Button(uiText("儲存")) {
                if draft.save() { workflow.reloadAllConfigs(); close() }
                else { ui.selectedTab = .aiKeys; ui.errorBanner = draft.failure }
            }
            Button(uiText("放棄變更"), role: .destructive) { close() }
            Button(uiText("繼續編輯"), role: .cancel) {}
        }
    }

    private func requestClose() {
        if delivery.dirty { confirmDelivery = true }
        else if draft.dirty { confirmClose = true }
        else { close() }
    }

    private func close() {
        dismiss()
        if pendingSetup { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { onOpenOnboarding() } }
    }

    private var recordingAndPermissionsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox(uiText("錄音音源與音訊裝置")) {
                VStack(alignment: .leading, spacing: 12) {
                    Picker(uiText("預設錄音音源"), selection: Binding(
                        get: { viewModel.sourceState.activeSource },
                        set: { viewModel.switchSource($0) }
                    )) {
                        Text(uiText("系統音訊")).tag(AudioSourceMode.internalSystem)
                        Text(uiText("麥克風")).tag(AudioSourceMode.externalMic)
                        Text(uiText("電腦 + 麥克風雙錄")).tag(AudioSourceMode.combined)
                    }
                    .disabled(viewModel.isRecording)

                    Picker(uiText("系統音訊擷取方式"), selection: Binding(
                        get: { viewModel.sourceState.selectedLoopbackDeviceUID ?? "__sck__" },
                        set: { viewModel.selectLoopbackDevice(uid: $0 == "__sck__" ? nil : $0) }
                    )) {
                        Text(uiText("系統預設")).tag("__sck__")
                        ForEach(viewModel.loopbackDevices) { dev in
                            Text(uiText("虛擬迴路：{0}", dev.name)).tag(dev.uid)
                        }
                    }
                    .disabled(viewModel.isRecording)

                    Picker(uiText("外部麥克風裝置"), selection: Binding(
                        get: { viewModel.sourceState.selectedInputDeviceUID ?? "__default__" },
                        set: { viewModel.selectInputDevice(uid: $0 == "__default__" ? nil : $0) }
                    )) {
                        Text(uiText("系統預設麥克風")).tag("__default__")
                        ForEach(viewModel.inputDevices) { dev in
                            Text(dev.name).tag(dev.uid)
                        }
                    }
                    .disabled(viewModel.isRecording)

                    HStack {
                        Text(uiText("音訊編碼格式"))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(uiText("AAC 48 kbps (.m4a) · 48 kHz（1 小時約 21.6 MB）"))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
            }

            GroupBox(uiText("會議錄屏與展示畫面分析（選用功能）")) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker(uiText("預設錄屏擷取範圍"), selection: Binding(
                        get: { viewModel.screenCaptureTargetMode },
                        set: { viewModel.setScreenCaptureTargetMode($0) }
                    )) {
                        ForEach(ScreenCaptureTargetMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .disabled(viewModel.isRecording)

                    Text(viewModel.screenCaptureTargetMode.privacyHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle(uiText("每場會議錄完後自動關閉錄屏開關（防誤錄）"), isOn: Binding(
                        get: { viewModel.autoResetScreenCaptureAfterRecording },
                        set: { viewModel.setAutoResetScreenCapture($0) }
                    ))

                    HStack {
                        Text(uiText("錄屏保存格式"))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(uiText("2 fps H.264 (.mp4) ＋ 自動換頁關鍵截圖（僅存雲端／本機資料夾，筆記內僅放連結）"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                .padding(8)
            }

            GroupBox(uiText("啟動與系統整合")) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(uiText("登入 Mac 時自動常駐右上角選單列"), isOn: Binding(
                        get: { viewModel.isLoginLaunchAgentEnabled },
                        set: { viewModel.setLoginLaunchAgent(enabled: $0) }
                    ))
                    Text(uiText("使用 Apple 原生「登入項目」管理，安全符合 App Store 沙盒規範。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
            }

            GroupBox(uiText("macOS 系統錄音權限")) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Image(systemName: viewModel.permissions.screenCaptureAuthorized ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(viewModel.permissions.screenCaptureAuthorized ? .green : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(uiText("螢幕與系統音訊錄製"))
                                .font(.subheadline.weight(.semibold))
                            Text(viewModel.permissions.screenCaptureStatusLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(viewModel.permissions.screenCaptureAuthorized ? uiText("開啟設定") : uiText("設定權限")) {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                                viewModel.startGuidedPermissionSetup(focus: .screenCapture, autoStartRecording: false)
                            }
                        }
                        .disabled(draft.dirty || delivery.dirty)
                        .buttonStyle(.bordered)
                    }

                    Divider()

                    HStack {
                        Image(systemName: viewModel.permissions.microphoneAuthorized ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(viewModel.permissions.microphoneAuthorized ? .green : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(uiText("麥克風權限"))
                                .font(.subheadline.weight(.semibold))
                            Text(viewModel.permissions.microphoneStatusLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(viewModel.permissions.microphoneAuthorized ? uiText("開啟設定") : uiText("授權麥克風")) {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                                viewModel.startGuidedPermissionSetup(focus: .microphone, autoStartRecording: false)
                            }
                        }
                        .disabled(draft.dirty || delivery.dirty)
                        .buttonStyle(.bordered)
                    }
                }
                .padding(8)
            }
        }
    }
}

// MARK: - Step 2 / Tab 2: User-Selectable Audio Storage Locations

struct AudioStorageEditorView: View {
    @ObservedObject var viewModel: RecorderViewModel
    @ObservedObject var workflow: MacWorkflowController
    @Binding var statusBanner: String?
    @Binding var errorBanner: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox(uiText("選擇錄音檔案儲存位置")) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(AudioStoragePreset.allCases) { preset in
                        let isSelected = workflow.storageConfig.activePreset == preset
                        HStack(spacing: 12) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                .font(.title3)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.displayName)
                                    .font(.subheadline.weight(.semibold))
                                Text(preset.summaryDescription)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()

                            if preset == .appDocuments {
                                Button(isSelected ? uiText("使用中") : uiText("切換至此")) {
                                    switchToAppDocuments()
                                }
                                .buttonStyle(.bordered)
                                .disabled(isSelected)
                            } else {
                                Button(isSelected ? uiText("更換資料夾…") : uiText("選擇資料夾…")) {
                                    pickFolderForPreset(preset)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(10)
                        .background(isSelected ? Color.accentColor.opacity(0.08) : Color(nsColor: .windowBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .padding(8)
            }

            GroupBox(uiText("目前歸檔位置與資料夾結構")) {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent(uiText("目前啟用位置")) {
                        Text(workflow.storageConfig.interfaceName)
                            .font(.subheadline.weight(.semibold))
                    }

                    Toggle(uiText("依香港日期建立子資料夾（YYYY-MM/YYYY-MM-DD）"), isOn: Binding(
                        get: { workflow.storageConfig.archiveByDateSubfolders },
                        set: { newValue in
                            do {
                                try workflow.setArchiveByDateSubfolders(newValue)
                                statusBanner = uiText("已更新錄音歸檔資料夾規則。")
                            } catch {
                                errorBanner = error.localizedDescription
                            }
                        }
                    ))

                    HStack {
                        Text(uiText("當外部雲端或自訂資料夾暫時無法寫入時，系統會自動備援儲存至 App 檔案空間，確保錄音資料不遺失。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(uiText("在 Finder 開啟")) {
                            workflow.openActiveStorageFolderInFinder()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(8)
            }
        }
    }

    private func switchToAppDocuments() {
        errorBanner = nil
        statusBanner = nil
        do {
            try workflow.switchAudioStorage(preset: .appDocuments)
            viewModel.refreshLibrary()
            statusBanner = uiText("已切換錄音儲存位置至「App 檔案空間（預設）」。")
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func pickFolderForPreset(_ preset: AudioStoragePreset) {
        errorBanner = nil
        statusBanner = nil
        let panel = NSOpenPanel()
        panel.title = uiText("選擇「{0}」資料夾", preset.displayName)
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = uiText("選取並授權存取")

        if panel.runModal() == .OK, let url = panel.url {
            do {
                try workflow.switchAudioStorage(preset: preset, folderURL: url, displayName: url.lastPathComponent)
                viewModel.refreshLibrary()
                statusBanner = uiText("已授權並切換錄音儲存資料夾：{0}", url.lastPathComponent)
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }
}

// MARK: - Step 3 / Tab 3: Email & Multi-App Delivery

@MainActor
fileprivate final class DeliveryConfigurationEditorState: ObservableObject {
    var initialized = false
    var original = DeliverySettings()
    var dirty: Bool {
        initialized && (draft != original || recipientsInput != original.email.recipientEmails.joined(separator: ", ")
            || ccInput != original.email.ccEmails.joined(separator: ", ")
            || [smtpPasswordInput, emailAPIKeyInput, notionTokenInput, driveTokenInput, webhookTokenInput].contains { !$0.isEmpty })
    }
    func clearInputs() {
        draft = original
        recipientsInput = original.email.recipientEmails.joined(separator: ", ")
        ccInput = original.email.ccEmails.joined(separator: ", ")
        smtpPasswordInput = ""
        emailAPIKeyInput = ""
        notionTokenInput = ""
        driveTokenInput = ""
        webhookTokenInput = ""
    }
    @Published var draft: DeliverySettings = DeliverySettings()
    @Published var recipientsInput: String = ""
    @Published var ccInput: String = ""
    @Published var smtpPasswordInput: String = ""
    @Published var emailAPIKeyInput: String = ""
    @Published var notionTokenInput: String = ""
    @Published var driveTokenInput: String = ""
    @Published var webhookTokenInput: String = ""
}

struct DeliveryConfigurationEditorView: View {
    @ObservedObject var workflow: MacWorkflowController
    @Binding var statusBanner: String?
    @Binding var errorBanner: String?

    @ObservedObject fileprivate var state: DeliveryConfigurationEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 1. Email Delivery
            GroupBox(uiText("電子郵件傳送會議紀要")) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(uiText("錄音完成後自動寄送／準備電子郵件"), isOn: $state.draft.email.enabled)

                    if state.draft.email.enabled {
                        Picker(uiText("寄送方式"), selection: $state.draft.email.method) {
                            ForEach(EmailDeliveryMethod.allCases) { method in
                                Text(method.displayName).tag(method)
                            }
                        }

                        Picker(uiText("預設郵件 Recap 語言"), selection: $state.draft.email.recapLanguage) {
                            ForEach(EmailRecapLanguage.allCases) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }

                        LabeledContent(uiText("寄件人顯示名稱")) {
                            TextField(uiText("例如：王小明"), text: $state.draft.email.senderName)
                                .textFieldStyle(.roundedBorder)
                        }

                        LabeledContent(uiText("寄件人電子郵件")) {
                            TextField("you@example.com", text: $state.draft.email.senderEmail)
                                .textFieldStyle(.roundedBorder)
                        }

                        LabeledContent(uiText("指定收件人（逗號分隔）")) {
                            TextField("teammate@example.com, lead@example.com", text: $state.recipientsInput)
                                .textFieldStyle(.roundedBorder)
                        }

                        LabeledContent(uiText("副本收件人 (CC，選填)")) {
                            TextField("cc@example.com", text: $state.ccInput)
                                .textFieldStyle(.roundedBorder)
                        }

                        LabeledContent(uiText("郵件主旨範本")) {
                            TextField(uiText("會議紀要：{{title}} ({{date}})"), text: $state.draft.email.subjectTemplate)
                                .textFieldStyle(.roundedBorder)
                        }

                        Toggle(uiText("附加 .md 會議紀要檔案"), isOn: $state.draft.email.attachMarkdownFile)

                        if state.draft.email.method == .directSMTP {
                            Divider()
                            Picker(uiText("SMTP 郵件業者預設"), selection: $state.draft.email.smtpPreset) {
                                ForEach(SMTPProviderPreset.allCases) { preset in
                                    Text(preset.displayName).tag(preset)
                                }
                            }
                            .onChange(of: state.draft.email.smtpPreset) { _, preset in
                                if preset != .custom {
                                    state.draft.email.smtpHost = preset.defaultHost
                                    state.draft.email.smtpPort = preset.defaultPort
                                    state.draft.email.smtpUseTLS = preset.defaultUseTLS
                                }
                            }

                            HStack {
                                TextField(uiText("SMTP 主機"), text: $state.draft.email.smtpHost)
                                    .textFieldStyle(.roundedBorder)
                                TextField(uiText("連接埠"), value: $state.draft.email.smtpPort, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 80)
                                Toggle(uiText("TLS 加密"), isOn: $state.draft.email.smtpUseTLS)
                            }

                            LabeledContent(uiText("SMTP 登入帳號")) {
                                TextField(uiText("留空則預設同寄件人信箱"), text: $state.draft.email.smtpUsername)
                                    .textFieldStyle(.roundedBorder)
                            }

                            secretRow(
                                label: uiText("SMTP 密碼／應用程式密碼"),
                                account: .emailSmtpPassword,
                                text: $state.smtpPasswordInput,
                                placeholder: uiText("安全儲存於 Apple 鑰匙圈")
                            )
                        } else if state.draft.email.method == .transactionalAPI {
                            Divider()
                            Picker(uiText("郵件 API 服務商"), selection: $state.draft.email.transactionalProvider) {
                                ForEach(EmailAPIProvider.allCases) { provider in
                                    Text(provider.displayName).tag(provider)
                                }
                            }
                            .onChange(of: state.draft.email.transactionalProvider) { _, provider in
                                state.draft.email.transactionalBaseURL = provider.defaultBaseURL
                            }

                            LabeledContent(uiText("API 端點網址")) {
                                TextField("https://...", text: $state.draft.email.transactionalBaseURL)
                                    .textFieldStyle(.roundedBorder)
                            }

                            secretRow(
                                label: uiText("郵件 API 金鑰"),
                                account: .emailProviderApiKey,
                                text: $state.emailAPIKeyInput,
                                placeholder: uiText("貼上 Resend / SendGrid API Key")
                            )
                        }
                    }
                }
                .padding(8)
            }

            // 2. Google Drive Delivery
            GroupBox(uiText("Google Drive 雲端同步")) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(uiText("同步備份至 Google Drive"), isOn: $state.draft.googleDrive.enabled)
                    if state.draft.googleDrive.enabled {
                        Picker(uiText("同步方式"), selection: $state.draft.googleDrive.mode) {
                            ForEach(GoogleDriveDeliveryMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        if state.draft.googleDrive.mode == .localSyncedFolder {
                            HStack {
                                Text(uiText("已選資料夾：{0}", state.draft.googleDrive.folderDisplayName))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button(uiText("選擇 Google Drive 資料夾…")) {
                                    pickGoogleDriveFolder()
                                }
                                .controlSize(.small)
                            }
                        } else {
                            LabeledContent(uiText("Drive 資料夾 ID（選填）")) {
                                TextField(uiText("留空則上傳至雲端硬碟根目錄"), text: Binding(
                                    get: { state.draft.googleDrive.driveFolderId ?? "" },
                                    set: { state.draft.googleDrive.driveFolderId = $0.isEmpty ? nil : $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                            }
                            secretRow(
                                label: "Google Drive OAuth Access Token",
                                account: .googleDriveAccessToken,
                                text: $state.driveTokenInput,
                                placeholder: uiText("貼上 Google Drive 存取權杖")
                            )
                        }
                        Toggle(uiText("同步錄音檔案"), isOn: $state.draft.googleDrive.uploadAudioFile)
                        Toggle(uiText("同步會議紀要 Markdown"), isOn: $state.draft.googleDrive.uploadMinutesMarkdown)
                    }
                }
                .padding(8)
            }

            // 3. Obsidian Delivery
            GroupBox(uiText("Obsidian / Markdown 資料夾")) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(uiText("同步儲存逐字稿至 Obsidian 筆記庫"), isOn: $state.draft.obsidian.enabled)
                    if state.draft.obsidian.enabled {
                        HStack {
                            Text(uiText("筆記庫資料夾：{0}", state.draft.obsidian.vaultDisplayName))
                                .font(.caption)
                                .foregroundStyle(state.draft.obsidian.vaultBookmarkData != nil ? .green : .orange)
                            Spacer()
                            Button(uiText("選擇 Obsidian Vault 資料夾…")) {
                                pickObsidianFolder()
                            }
                            .controlSize(.small)
                        }
                        LabeledContent(uiText("子資料夾名稱")) {
                            TextField(uiText("本機逐字稿"), text: $state.draft.obsidian.transcriptsSubfolder)
                                .textFieldStyle(.roundedBorder)
                        }
                        Toggle(uiText("同時寫入會議紀要 Markdown 檔案"), isOn: $state.draft.obsidian.saveMinutesSummaryFile)
                    }
                }
                .padding(8)
            }

            // 4. Notion Delivery
            GroupBox(uiText("Notion 會議紀要資料庫")) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(uiText("同步建立 Notion 會議紀要頁面"), isOn: $state.draft.notion.enabled)
                    if state.draft.notion.enabled {
                        LabeledContent("Notion Database ID") {
                            TextField(uiText("32 碼資料庫 ID"), text: $state.draft.notion.databaseId)
                                .textFieldStyle(.roundedBorder)
                        }
                        LabeledContent(uiText("備援母頁面 Page ID（選填）")) {
                            TextField(uiText("資料庫欄位不相容時自動改建子頁面"), text: $state.draft.notion.fallbackParentPageId)
                                .textFieldStyle(.roundedBorder)
                        }
                        secretRow(
                            label: "Notion Integration Token",
                            account: .notionIntegrationToken,
                            text: $state.notionTokenInput,
                            placeholder: uiText("貼上 secret_... 或 ntn_... Token")
                        )
                    }
                }
                .padding(8)
            }

            // 5. Webhook Delivery
            GroupBox(uiText("Webhook 自動化通知（Slack / Discord / Zapier / n8n）")) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(uiText("啟用 Webhook 傳送"), isOn: $state.draft.webhook.enabled)
                    if state.draft.webhook.enabled {
                        Picker(uiText("訊息格式"), selection: $state.draft.webhook.payloadFormat) {
                            ForEach(WebhookPayloadFormat.allCases) { format in
                                Text(format.displayName).tag(format)
                            }
                        }
                        LabeledContent(uiText("Webhook HTTPS 網址")) {
                            SecureField("https://...", text: $state.draft.webhook.endpointURL)
                                .textFieldStyle(.roundedBorder)
                        }
                        secretRow(
                            label: uiText("Bearer 權杖（選填）"),
                            account: .webhookBearerToken,
                            text: $state.webhookTokenInput,
                            placeholder: uiText("若端點需要驗證可填寫")
                        )
                    }
                }
                .padding(8)
            }

            HStack {
                Button(uiText("儲存傳送與郵件設定")) {
                    saveDeliverySettings()
                }
                .buttonStyle(.borderedProminent)
                Spacer()
            }
        }
        .onAppear {
            loadDraft()
        }
    }

    private func secretRow(
        label: String,
        account: CredentialAccount,
        text: Binding<String>,
        placeholder: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption.weight(.semibold))
                Spacer()
                if let masked = workflow.maskedSecret(for: account) {
                    Text(uiText("已儲存（{0}）", masked))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.green)
                }
            }
            SecureField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func loadDraft() {
        guard !state.initialized else { return }
        state.initialized = true
        state.original = workflow.deliverySettings
        state.draft = workflow.deliverySettings
        state.recipientsInput = state.draft.email.recipientEmails.joined(separator: ", ")
        state.ccInput = state.draft.email.ccEmails.joined(separator: ", ")
    }

    private func pickObsidianFolder() {
        let panel = NSOpenPanel()
        panel.title = uiText("選擇 Obsidian 筆記庫資料夾")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try workflow.setObsidianVaultFolder(url)
                state.draft = workflow.deliverySettings
                statusBanner = uiText("已授權 Obsidian 資料夾：{0}", url.lastPathComponent)
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    private func pickGoogleDriveFolder() {
        let panel = NSOpenPanel()
        panel.title = uiText("選擇 Google Drive 同步資料夾")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try workflow.setGoogleDriveDeliveryFolder(url)
                state.draft = workflow.deliverySettings
                statusBanner = uiText("已授權 Google Drive 資料夾：{0}", url.lastPathComponent)
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    private func saveDeliverySettings() {
        errorBanner = nil
        statusBanner = nil
        do {
            if !state.recipientsInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                state.draft.email.recipientEmails = try EmailAddressValidator.parseAddressList(state.recipientsInput)
            } else {
                state.draft.email.recipientEmails = []
            }
            if !state.ccInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                state.draft.email.ccEmails = try EmailAddressValidator.parseAddressList(state.ccInput)
            } else {
                state.draft.email.ccEmails = []
            }

            let trimmedSender = state.draft.email.senderEmail.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSender.isEmpty {
                state.draft.email.senderEmail = try EmailAddressValidator.validate(trimmedSender)
            }

            if state.draft.webhook.enabled && !state.draft.webhook.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard (try? URLSecurityValidator.validateHTTPSOrLoopback(state.draft.webhook.endpointURL)) != nil else { throw AppStoreError.invalidInput(uiText("請檢查 Webhook 網址。")) }
            }

            if !state.smtpPasswordInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try workflow.saveSecret(state.smtpPasswordInput, for: .emailSmtpPassword)
                state.smtpPasswordInput = ""
            }
            if !state.emailAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try workflow.saveSecret(state.emailAPIKeyInput, for: .emailProviderApiKey)
                state.emailAPIKeyInput = ""
            }
            if !state.notionTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try workflow.saveSecret(state.notionTokenInput, for: .notionIntegrationToken)
                state.notionTokenInput = ""
            }
            if !state.driveTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try workflow.saveSecret(state.driveTokenInput, for: .googleDriveAccessToken)
                state.driveTokenInput = ""
            }
            if !state.webhookTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try workflow.saveSecret(state.webhookTokenInput, for: .webhookBearerToken)
                state.webhookTokenInput = ""
            }

            try workflow.saveDeliverySettings(state.draft)
            state.original = state.draft
            state.clearInputs()
            statusBanner = uiText("已儲存電子郵件與多應用傳送設定。")
        } catch {
            errorBanner = error.localizedDescription
        }
    }
}

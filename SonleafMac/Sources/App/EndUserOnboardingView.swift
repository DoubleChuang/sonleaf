import MeetingRecorderCore
import Foundation
import AppKit
import SwiftUI
import MacRecorderCore
import MeetingRecorderKit

struct EndUserOnboardingView: View {
    @ObservedObject var viewModel: RecorderViewModel
    @ObservedObject var workflow: MacWorkflowController
    var onDismiss: () -> Void
    @State private var configure = false
    @StateObject private var draft = AISettingsDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 5) {
                    Text(uiText("聲箋 Sonleaf")).font(.title.bold())
                    Text(uiText("先錄下會議，稍後再整理重點。")).foregroundStyle(.secondary)
                }
                Spacer()
                InterfaceLanguagePicker().fixedSize()
            }
            if configure {
                ScrollView {
                    AISettingsPanel(draft: draft, automatic: $workflow.automaticProcessing) { workflow.reloadAllConfigs() }
                        .padding(.trailing, 8)
                }
            } else {
                permissionsQuickCheckCard
                Label(uiText("儲存位置　{0}", workflow.storageConfig.interfaceName), systemImage: "folder")
                Text(uiText("錄音不需要 API 金鑰。在「設定」可更改儲存位置、連接 AI 或設定分享。請事先取得與會者同意。"))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if configure {
                    Button(uiText("返回")) { configure = false }
                } else {
                    Button(uiText("設定 AI 與模型")) { configure = true }
                }
                Spacer()
                Button(draft.dirty ? uiText("儲存並完成") : uiText("進入錄音工作台")) {
                    if draft.dirty && !draft.save() { configure = true; return }
                    workflow.reloadAllConfigs()
                    workflow.markOnboardingCompleted(true)
                    onDismiss()
                }.buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width: 700, height: configure ? 620 : nil)
            .interactiveDismissDisabled(draft.dirty)
            .onAppear { draft.prepare(store: workflow.aiConfigStore, keychain: workflow.keychain) }
    }

    private var permissionsQuickCheckCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(uiText("系統錄音權限檢查"))
                .font(.headline)
            Text(uiText("如需錄製電腦內部音訊或麥克風，請確認已開啟對應系統權限。"))
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                permissionBadge(
                    title: uiText("麥克風"),
                    granted: viewModel.permissions.microphoneAuthorized,
                    label: viewModel.permissions.microphoneStatusLabel
                ) {
                    Task {
                        _ = await TCCPermissionSnapshot.requestMicrophoneWithSmartFallback(openSettingsOnFallback: true)
                        viewModel.refreshEnvironment()
                    }
                }

                permissionBadge(
                    title: uiText("螢幕與系統音訊"),
                    granted: viewModel.permissions.screenCaptureAuthorized,
                    label: viewModel.permissions.screenCaptureStatusLabel
                ) {
                    viewModel.startGuidedPermissionSetup(focus: .screenCapture, autoStartRecording: false)
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func permissionBadge(
        title: String,
        granted: Bool,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(granted ? uiText("已就緒") : uiText("前往授權"), action: action)
                .controlSize(.small)
                .buttonStyle(.bordered)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

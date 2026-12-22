import MeetingRecorderCore
import SwiftUI

struct WatchContentView: View {
    @ObservedObject var recorder: WatchAudioRecorder
    @ObservedObject var sessionManager: WatchSessionManager
    @State private var selectedPage: Int = 0

    var body: some View {
        TabView(selection: $selectedPage) {
            watchRecorderTab
                .tag(0)

            phoneRemoteTab
                .tag(1)

            VStack(spacing: 8) {
                Label(uiText("介面語言"), systemImage: "globe").font(.caption)
                ForEach(InterfaceLanguage.allCases) { language in
                    Button {
                        InterfacePreferences.shared.select(language)
                    } label: {
                        HStack {
                            Text(verbatim: language.nativeName)
                            Spacer()
                            if language == InterfacePreferences.shared.language {
                                Image(systemName: "checkmark").foregroundStyle(.mint)
                            }
                        }
                    }
                    .controlSize(.small)
                    .accessibilityAddTraits(language == InterfacePreferences.shared.language ? .isSelected : [])
                }
            }.padding(.horizontal, 5)
            .tag(2)
        }
        .tabViewStyle(.verticalPage)
        .onAppear {
            sessionManager.refreshPendingCount()
        }
    }

    // MARK: - Page 1: Apple Watch Standalone Recorder

    private var watchRecorderTab: some View {
        VStack(spacing: 7) {
            HStack(spacing: 4) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                Text(headerTitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(recorder.isRecording ? (recorder.isPausedByInterruption ? .orange : .red) : .secondary)
            }

            Text(formatDuration(recorder.elapsedSeconds))
                .font(.system(.title3, design: .monospaced).weight(.semibold))
                .foregroundStyle(recorder.isRecording ? .primary : .secondary)

            Button {
                Task { await recorder.toggleRecording() }
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.red.opacity(recorder.isRecording ? 0.45 : 0.25), lineWidth: 3)
                        .frame(width: 70, height: 70)
                        .scaleEffect(recorder.isRecording ? CGFloat(1.0 + Double(recorder.audioLevel) * 0.16) : 1.0)
                        .animation(.easeOut(duration: 0.15), value: recorder.audioLevel)

                    if recorder.isRecording {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.red)
                            .frame(width: 26, height: 26)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 52, height: 52)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recorder.isRecording ? uiText("停止手錶錄音") : uiText("開始手錶錄音"))

            if let error = recorder.errorMessage {
                Text(interfaceNotice(error))
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            } else if recorder.isRecording && recorder.sealedSegmentCount > 0 {
                Text(uiText("已安全落盤 {0} 段 · 背景同步中", recorder.sealedSegmentCount))
                    .font(.system(size: 10))
                    .foregroundStyle(.green)
                    .lineLimit(1)
            } else if let notice = recorder.statusNotice, !notice.isEmpty {
                Text(interfaceNotice(notice))
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            } else if sessionManager.pendingLocalFileCount > 0 {
                Button {
                    sessionManager.retryPendingTransfers()
                } label: {
                    Label(
                        sessionManager.activeTransferCount > 0
                            ? uiText("同步中 ({0})", sessionManager.pendingLocalFileCount)
                            : uiText("重傳 ({0})", sessionManager.pendingLocalFileCount),
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                    .font(.caption2)
                }
                .buttonStyle(.bordered)
                .tint(.blue)
                .controlSize(.mini)
            } else {
                Text(interfaceNotice(sessionManager.statusMessage))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 6)
    }

    private var statusDotColor: Color {
        if recorder.isRecording {
            return recorder.isPausedByInterruption ? .orange : .red
        }
        return sessionManager.isPhoneReachable ? .green : .orange
    }

    private var headerTitle: String {
        if recorder.isRecording {
            return recorder.isPausedByInterruption ? uiText("中斷待續錄") : uiText("手錶錄音中")
        }
        return uiText("手錶錄音")
    }

    // MARK: - Page 2: Remote Control iPhone Recorder

    private var phoneRemoteTab: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "iphone")
                    .font(.caption2)
                Text(uiText("遙控 iPhone"))
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(sessionManager.isPhoneReachable ? .blue : .secondary)

            if sessionManager.phoneStatus.isRecording {
                Text(formatDuration(sessionManager.phoneStatus.elapsedSeconds))
                    .font(.system(.title3, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.red)
            } else {
                Text(sessionManager.isPhoneReachable ? uiText("iPhone 待命") : uiText("iPhone 未在前景"))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Button {
                let cmd: WatchRemoteCommand = sessionManager.phoneStatus.isRecording
                    ? .stopPhoneRecording
                    : .startPhoneRecording
                sessionManager.sendRemoteCommand(cmd)
            } label: {
                Label(
                    sessionManager.phoneStatus.isRecording ? uiText("停止 iPhone 錄音") : uiText("開始 iPhone 錄音"),
                    systemImage: sessionManager.phoneStatus.isRecording ? "stop.fill" : "record.circle"
                )
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(sessionManager.phoneStatus.isRecording ? .red : .blue)
            .disabled(sessionManager.isSendingCommand || !sessionManager.isPhoneReachable)

            Button {
                sessionManager.sendRemoteCommand(.requestStatus)
            } label: {
                Label(uiText("更新狀態"), systemImage: "arrow.clockwise")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6)
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}

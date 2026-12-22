import MeetingRecorderCore
import Foundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MacRecorderCore
import MeetingRecorderKit

enum SidebarLibraryFilter: Hashable, Identifiable {
    case all
    case today
    case internalSystem
    case externalMic
    case combined
    case iphone
    case dateFolder(String)
    case recentlyDeleted

    var id: String {
        switch self {
        case .all: return "all"
        case .today: return "today"
        case .internalSystem: return "internal"
        case .externalMic: return "external"
        case .combined: return "both"
        case .iphone: return "iphone"
        case .dateFolder(let day): return "day:\(day)"
        case .recentlyDeleted: return "recently_deleted"
        }
    }

    var title: String {
        switch self {
        case .all: return uiText("所有錄音")
        case .today: return uiText("今天")
        case .internalSystem: return uiText("電腦內部音訊")
        case .externalMic: return uiText("外部麥克風")
        case .combined: return uiText("電腦 + 麥克風")
        case .iphone: return uiText("iPhone 同步錄音")
        case .dateFolder(let day): return day
        case .recentlyDeleted: return uiText("最近刪除")
        }
    }

    var icon: String {
        switch self {
        case .all: return "waveform"
        case .today: return "sun.max"
        case .internalSystem: return "desktopcomputer"
        case .externalMic: return "mic"
        case .combined: return "person.wave.2"
        case .iphone: return "iphone"
        case .dateFolder: return "folder"
        case .recentlyDeleted: return "trash"
        }
    }
}

enum DetailReaderTab: String, CaseIterable, Identifiable {
    case transcript = "逐字稿 (Obsidian)"
    case minutes = "會議紀要"
    case visualBrief = "畫面 Brief"
    case info = "歸檔資訊"

    var id: String { rawValue }
}

struct LoadedSlideThumbnail: Identifiable {
    let id: String
    let fileURL: URL
    let timestampLabel: String
    let image: NSImage?
}

@MainActor
final class MainWorkspaceUIState: ObservableObject {
    @Published var selectedFilter: SidebarLibraryFilter = .all
    @Published var selectedRecordingID: String?
    @Published var selectedTrashedID: String?
    @Published var searchText: String = ""
    @Published var showStudioMode: Bool = false
    @Published var showLiveDraft = false
    @Published var readerTab: DetailReaderTab = .transcript
    @Published var loadedTranscriptText: String = ""
    @Published var loadedMinutesText: String = ""
    @Published var loadedVisualBriefText: String = ""
    @Published var loadedSlides: [LoadedSlideThumbnail] = []
    @Published var settingsTab: EndUserSettingsTab = .aiKeys
    @Published var isShowingSettingsSheet: Bool = false
    @Published var emailRecapTarget: EmailRecapSheetTarget? = nil
    @Published var pendingPermanentDeleteItem: TrashedRecordingItem? = nil
    @Published var isConfirmingEmptyTrash: Bool = false
}

struct MainWorkspaceView: View {
    @ObservedObject var viewModel: RecorderViewModel
    @StateObject private var player = MacAudioPlayerController()
    @StateObject private var ui = MainWorkspaceUIState()

    private func presentRequestedDraft() {
        guard let draft = viewModel.liveDraft,
              viewModel.requestedDraftID == draft.id || viewModel.isRecording else { return }
        ui.selectedRecordingID = nil
        ui.showStudioMode = true
        ui.showLiveDraft = true
        viewModel.requestedDraftID = nil
    }

    private var todayHkt: String {
        RecordingOutputNaming.hktIsoDateString(from: Date())
    }

    private var uniqueDates: [String] {
        Array(Set(viewModel.recordings.map(\.dateString))).sorted(by: >)
    }

    private var filteredRecordings: [ArchivedRecordingItem] {
        let base: [ArchivedRecordingItem]
        switch ui.selectedFilter {
        case .all:
            base = viewModel.recordings
        case .today:
            base = viewModel.recordings.filter { $0.dateString == todayHkt }
        case .internalSystem:
            base = viewModel.recordings.filter { $0.sourceTag == "internal" }
        case .externalMic:
            base = viewModel.recordings.filter { $0.sourceTag == "external" }
        case .combined:
            base = viewModel.recordings.filter { $0.sourceTag == "both" }
        case .iphone:
            base = viewModel.recordings.filter { $0.isIPhoneSource }
        case .dateFolder(let day):
            base = viewModel.recordings.filter { $0.dateString == day }
        case .recentlyDeleted:
            base = []
        }

        let q = ui.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.title.lowercased().contains(q)
            || $0.dateString.contains(q)
            || $0.fileName.lowercased().contains(q)
            || $0.sourceBadgeLabel.lowercased().contains(q)
        }
    }

    private var filteredTrashedRecordings: [TrashedRecordingItem] {
        let q = ui.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return viewModel.trashedRecordings }
        return viewModel.trashedRecordings.filter {
            $0.title.lowercased().contains(q)
            || $0.dateString.contains(q)
            || $0.fileName.lowercased().contains(q)
            || $0.sourceBadgeLabel.lowercased().contains(q)
        }
    }

    private var selectedRecording: ArchivedRecordingItem? {
        guard let id = ui.selectedRecordingID else { return nil }
        return viewModel.recordings.first(where: { $0.id == id })
    }

    private var selectedTrashedRecording: TrashedRecordingItem? {
        guard let id = ui.selectedTrashedID else { return nil }
        return viewModel.trashedRecordings.first(where: { $0.id == id })
    }

    var body: some View {
        ZStack {
            NavigationSplitView {
                sidebarView
                    .navigationSplitViewColumnWidth(min: 225, ideal: 250, max: 290)
            } content: {
                recordingsListView
                    .navigationSplitViewColumnWidth(min: 270, ideal: 315, max: 400)
            } detail: {
                detailPaneView
                    .frame(minWidth: 500)
            }
            .navigationTitle(uiText("Sonleaf 聲箋"))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Picker(uiText("音源"), selection: Binding(
                    get: { viewModel.sourceState.activeSource },
                    set: { viewModel.switchSource($0) }
                )) {
                    Label(uiText("內部"), systemImage: "desktopcomputer").tag(AudioSourceMode.internalSystem)
                    Label(uiText("麥克風"), systemImage: "mic").tag(AudioSourceMode.externalMic)
                    Label(uiText("雙錄"), systemImage: "person.wave.2").tag(AudioSourceMode.combined)
                }
                .pickerStyle(.segmented)
                .frame(width: 190)
                .disabled(viewModel.isRecording)
                .help(uiText("切換錄音音源：電腦內部聲音 / 外部麥克風 / 雙軌混音"))

                Button {
                    ui.showLiveDraft = false
                    ui.showStudioMode = true
                    ui.selectedRecordingID = nil
                    viewModel.requestTopicFocus()
                } label: {
                    Label(uiText("錄音工作台"), systemImage: "record.circle")
                }
                .help(uiText("切換至即時錄音工作台"))

                Button {
                    openImportAudioPanel()
                } label: {
                    Label(uiText("匯入音檔"), systemImage: "square.and.arrow.down")
                }
                .help(uiText("匯入既有音檔（.m4a / .mp4 / .mp3 / .wav）產出逐字稿與 Notion 紀要"))

                Button {
                    ui.settingsTab = .storage
                    ui.isShowingSettingsSheet = true
                } label: {
                    Label(uiText("雲端同步"), systemImage: "icloud")
                }
                .help(uiText("設定 iCloud Drive 或 Google Drive 資料夾以跨裝置共享錄音"))

                Button {
                    viewModel.refreshEnvironment()
                    viewModel.refreshLibrary()
                } label: {
                    Label(uiText("重新整理"), systemImage: "arrow.clockwise")
                }
                .help(uiText("重新掃描裝置與會議錄音清單"))

                Button {
                    viewModel.isShowingOnboardingSheet = true
                } label: {
                    Label(uiText("使用指南"), systemImage: "wand.and.stars")
                }
                .help(uiText("查看錄音權限與首次設定"))

                Button {
                    ui.settingsTab = .aiKeys
                    ui.isShowingSettingsSheet = true
                } label: {
                    Label(uiText("設定"), systemImage: "gearshape")
                }
                .help(uiText("開啟 AI 金鑰、儲存位置、郵件與錄音權限設定"))
            }
        }
        .sheet(isPresented: $ui.isShowingSettingsSheet) {
            EndUserSettingsView(
                viewModel: viewModel,
                workflow: viewModel.workflow,
                initialTab: ui.settingsTab,
                onOpenOnboarding: {
                    viewModel.isShowingOnboardingSheet = true
                }
            )
        }
        .sheet(isPresented: $viewModel.isShowingOnboardingSheet) {
            EndUserOnboardingView(
                viewModel: viewModel,
                workflow: viewModel.workflow,
                onDismiss: {
                    viewModel.isShowingOnboardingSheet = false
                }
            )
        }
        .sheet(item: $ui.emailRecapTarget) { target in
            EmailRecapComposerSheet(
                item: target.item,
                initialLanguage: target.initialLanguage,
                viewModel: viewModel,
                workflow: viewModel.workflow
            )
        }
        .onReceive(viewModel.$recordings) { items in
            if let item = items.first(where: { $0.id == ui.selectedRecordingID }) {
                loadReadingContents(for: item)
            }
        }
        .onChange(of: ui.selectedRecordingID) { _, newID in
            if let item = viewModel.recordings.first(where: { $0.id == newID }) {
                ui.showStudioMode = false
                player.load(url: item.fileURL)
                loadReadingContents(for: item)
            }
        }
        .onChange(of: ui.selectedTrashedID) { _, newID in
            if let trashed = viewModel.trashedRecordings.first(where: { $0.id == newID }),
               let audioURL = viewModel.workflow.trashedAudioURL(for: trashed) {
                ui.showStudioMode = false
                player.load(url: audioURL)
            } else if ui.selectedFilter == .recentlyDeleted {
                player.stop()
            }
        }
        .onChange(of: ui.selectedFilter) { _, newFilter in
            if newFilter == .recentlyDeleted {
                ui.showStudioMode = false
                ui.selectedRecordingID = nil
                if ui.selectedTrashedID == nil || !viewModel.trashedRecordings.contains(where: { $0.id == ui.selectedTrashedID }) {
                    ui.selectedTrashedID = viewModel.trashedRecordings.first?.id
                }
            } else {
                ui.selectedTrashedID = nil
                if ui.selectedRecordingID == nil, let first = filteredRecordings.first, !viewModel.isRecording {
                    ui.selectedRecordingID = first.id
                }
            }
        }
        .alert(
            uiText("確定要永久刪除這筆錄音嗎？"),
            isPresented: Binding(
                get: { ui.pendingPermanentDeleteItem != nil },
                set: { if !$0 { ui.pendingPermanentDeleteItem = nil } }
            ),
            presenting: ui.pendingPermanentDeleteItem
        ) { target in
            Button(uiText("取消"), role: .cancel) {
                ui.pendingPermanentDeleteItem = nil
            }
            Button(uiText("永久刪除"), role: .destructive) {
                if ui.selectedTrashedID == target.id {
                    player.stop()
                    ui.selectedTrashedID = nil
                }
                viewModel.permanentlyDelete(target)
                ui.pendingPermanentDeleteItem = nil
            }
        } message: { target in
            Text(uiText("「{0}」將從垃圾桶中永久移除且無法復原。", target.title))
        }
        .alert(uiText("確定要清空垃圾桶嗎？"), isPresented: $ui.isConfirmingEmptyTrash) {
            Button(uiText("取消"), role: .cancel) {}
            Button(uiText("全部永久刪除"), role: .destructive) {
                player.stop()
                ui.selectedTrashedID = nil
                viewModel.emptyTrash()
            }
        } message: {
            Text(uiText("將永久刪除垃圾桶中的所有 {0} 筆錄音，此操作無法復原。", viewModel.trashedRecordings.count))
        }
        .onChange(of: viewModel.isRecording) { _, recording in
            if recording {
                ui.showStudioMode = true
                ui.showLiveDraft = viewModel.liveDraft != nil
                ui.selectedRecordingID = nil
                player.stop()
            }
        }
        .onChange(of: viewModel.lastSavedURL) { _, savedURL in
            if !ui.showStudioMode,
               let savedURL,
               let match = viewModel.recordings.first(where: { $0.fileURL.standardizedFileURL == savedURL.standardizedFileURL }) {
                ui.selectedRecordingID = match.id
                loadReadingContents(for: match)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .meetingRecorderOpenSettingsSheet)) { _ in
            ui.settingsTab = .aiKeys
            ui.isShowingSettingsSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .meetingRecorderOpenImportPanel)) { _ in
            openImportAudioPanel()
        }
        .onChange(of: viewModel.requestedDraftID) { _, _ in presentRequestedDraft() }
        .onReceive(NotificationCenter.default.publisher(for: .meetingRecorderShowStudio)) { _ in
            ui.showLiveDraft = false
            ui.showStudioMode = true
            ui.selectedRecordingID = nil
            viewModel.requestTopicFocus()
        }
        .onAppear {
            player.storageManager = viewModel.workflow.audioStorageManager
            viewModel.refreshLibrary()
            presentRequestedDraft()
            if !ui.showStudioMode, ui.selectedRecordingID == nil, let first = viewModel.recordings.first, !viewModel.isRecording {
                ui.selectedRecordingID = first.id
                loadReadingContents(for: first)
            }
        }

            // Non-modal First-Install Welcome overlay (NEVER an AppKit modal attachedSheet)
            // so macOS System Settings' "Quit & Reopen" (kAEQuitApplication) is never blocked.
            if viewModel.isShowingFirstInstallWelcome {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .zIndex(50)
                FirstInstallWelcomeCardView(
                    viewModel: viewModel,
                    onOpenStorageSettings: {
                        ui.settingsTab = .storage
                        ui.isShowingSettingsSheet = true
                    }
                )
                .zIndex(51)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
    }

    // MARK: - Column 1: Apple Voice Memos Sidebar
    private var sidebarView: some View {
        VStack(spacing: 0) {
            List(selection: $ui.selectedFilter) {
                Section(uiText("資料庫")) {
                    sidebarRow(.all, count: viewModel.recordings.count)
                    sidebarRow(.today, count: viewModel.recordings.filter { $0.dateString == todayHkt }.count)
                    sidebarRow(.internalSystem, count: viewModel.recordings.filter { $0.sourceTag == "internal" }.count)
                    sidebarRow(.externalMic, count: viewModel.recordings.filter { $0.sourceTag == "external" }.count)
                    sidebarRow(.combined, count: viewModel.recordings.filter { $0.sourceTag == "both" }.count)
                    sidebarRow(.iphone, count: viewModel.recordings.filter { $0.isIPhoneSource }.count)
                }

                if !uniqueDates.isEmpty {
                    Section(uiText("日期歸檔")) {
                        ForEach(uniqueDates.prefix(15), id: \.self) { day in
                            sidebarRow(
                                .dateFolder(day),
                                count: viewModel.recordings.filter { $0.dateString == day }.count
                            )
                        }
                    }
                }

                Section(uiText("垃圾桶（30 天自動清除）")) {
                    sidebarRow(.recentlyDeleted, count: viewModel.trashedRecordings.count)
                }
            }
            .listStyle(.sidebar)

            if viewModel.workflow.deliverySettings.notion.enabled {
                Button {
                    viewModel.openNotionMeetingsHub()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.up.right.square")
                            .foregroundStyle(.indigo)
                        Text(uiText("開啟 Notion 會議總覽"))
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(uiText("在瀏覽器開啟 Notion 會議紀要資料庫總覽"))
            }

            Button {
                ui.settingsTab = .storage
                ui.isShowingSettingsSheet = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "icloud")
                        .foregroundStyle(Color.accentColor)
                    Text(uiText("雲端資料夾同步"))
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(uiText("設定 iCloud Drive 或 Google Drive 資料夾以跨裝置共享錄音"))

            Divider()

            // Pinned Voice Memos Bottom Record Dock
            VStack(spacing: 10) {
                HStack {
                    Text(viewModel.isRecording ? uiText("錄音中") : viewModel.sourceState.activeSource.shortLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(viewModel.isRecording ? .red : .secondary)
                    Spacer()
                    Text(viewModel.isRecording ? viewModel.formattedElapsed : "48 kbps AAC")
                        .font(.caption.monospaced())
                        .foregroundStyle(viewModel.isRecording ? .red : .secondary)
                }

                // Compact live RMS bar
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.18))
                        Capsule()
                            .fill(viewModel.isRecording ? Color.red : Color.accentColor.opacity(0.5))
                            .frame(width: max(4, geo.size.width * CGFloat(viewModel.rmsLevel)))
                            .animation(.linear(duration: 0.08), value: viewModel.rmsLevel)
                    }
                }
                .frame(height: 5)

                TextField(uiText("輸入會議主題…"), text: $viewModel.meetingTitle)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                HStack(spacing: 6) {
                    Toggle(isOn: Binding(
                        get: { viewModel.isScreenCaptureEnabled },
                        set: { enabled in
                            viewModel.isScreenCaptureEnabled = enabled
                            if enabled {
                                viewModel.refreshScreenTargets()
                            }
                        }
                    )) {
                        Label(uiText("同時錄屏分析"), systemImage: viewModel.isScreenCaptureEnabled ? "rectangle.inset.filled.and.person.filled" : "rectangle.on.rectangle.slash")
                            .font(.caption2.weight(.medium))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(viewModel.isRecording || viewModel.isFinalizingRecording)
                    Spacer()
                    if viewModel.isScreenCaptureActive {
                        Text(uiText("{0} 頁", viewModel.capturedSlidesCount))
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.indigo)
                    }
                }

                Button {
                    viewModel.toggleRecording()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: viewModel.isRecording ? "stop.fill" : "record.circle.fill")
                            .font(.body)
                        Text(viewModel.isRecording
                             ? (viewModel.isScreenCaptureActive ? uiText("停止錄音與錄屏") : uiText("停止並產出紀要"))
                             : (viewModel.isFinalizingRecording ? uiText("正在儲存音檔…") : (viewModel.isScreenCaptureEnabled ? uiText("開始錄音＋錄屏") : uiText("開始錄音"))))
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(viewModel.isRecording ? .red : Color(nsColor: .systemRed))
                .disabled(viewModel.isFinalizingRecording)
            }
            .padding(12)
            .background(.regularMaterial)
        }
    }

    private func sidebarRow(_ filter: SidebarLibraryFilter, count: Int) -> some View {
        HStack {
            Label(filter.title, systemImage: filter.icon)
            Spacer()
            if count > 0 {
                Text("\(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .tag(filter)
    }

    // MARK: - Column 2: Recordings List
    private var recordingsListView: some View {
        Group {
            if ui.selectedFilter == .recentlyDeleted {
                trashedRecordingsListView
            } else if filteredRecordings.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "waveform")
                        .font(.system(size: 36))
                        .foregroundStyle(.tertiary)
                    Text(ui.searchText.isEmpty ? uiText("尚無會議錄音") : uiText("找不到相符的錄音"))
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text(uiText("點擊左下角紅色按鈕即可開始錄音，\n系統會自動依香港日期與時間歸檔。"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    Button(uiText("前往錄音工作台")) {
                        ui.showStudioMode = true
                        ui.selectedRecordingID = nil
                    }
                    .buttonStyle(.bordered)
                    if ui.selectedFilter == .iphone {
                        Button {
                            ui.settingsTab = .storage
                            ui.isShowingSettingsSheet = true
                        } label: {
                            Label(uiText("設定雲端同步資料夾"), systemImage: "icloud")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                List(filteredRecordings, selection: $ui.selectedRecordingID) { item in
                    RecordingListRowView(item: item)
                        .tag(item.id)
                        .contextMenu {
                            Button(uiText("播放錄音")) {
                                ui.selectedRecordingID = item.id
                                player.togglePlayPause(for: item.fileURL)
                            }
                            Button(uiText("重新產出逐字稿與 Notion 紀要")) {
                                Task { await viewModel.reprocessRecording(item) }
                            }
                            .disabled(viewModel.isBusy(item))
                            Divider()
                            Button(uiText("在 Finder 中顯示")) {
                                viewModel.workflow.openActiveStorageFolderInFinder(selecting: item.fileURL)
                            }
                            if let noteURL = item.obsidianTranscriptURL {
                                Button(uiText("開啟 Obsidian 逐字稿")) {
                                    NSWorkspace.shared.open(noteURL)
                                }
                            }
                            Button(uiText("開啟 Notion 會議紀要")) {
                                viewModel.openNotionPage(for: item)
                            }
                            Menu(uiText("發送郵件 Recap")) {
                                Button(uiText("中文 Recap（書面繁體中文）")) {
                                    ui.emailRecapTarget = EmailRecapSheetTarget(item: item, initialLanguage: .chinese)
                                }
                                Button(uiText("English Recap（英文商務紀要）")) {
                                    ui.emailRecapTarget = EmailRecapSheetTarget(item: item, initialLanguage: .english)
                                }
                                Button(uiText("雙語 Recap（中文 ＋ English）")) {
                                    ui.emailRecapTarget = EmailRecapSheetTarget(item: item, initialLanguage: .bilingual)
                                }
                            }
                            Divider()
                            Button(role: .destructive) {
                                deleteRecordingToTrash(item)
                            } label: {
                                Label(uiText("刪除（移至垃圾桶）"), systemImage: "trash")
                            }
                        }
                }
                .listStyle(.inset)
            }
        }
        .searchable(text: $ui.searchText, placement: .toolbar, prompt: uiText("搜尋會議主題、日期"))
        .navigationSubtitle(
            ui.selectedFilter == .recentlyDeleted
                ? uiText("垃圾桶 · {0} 筆錄音（30 天自動刪除）", filteredTrashedRecordings.count)
                : uiText("{0} 筆錄音", filteredRecordings.count)
        )
    }

    private var trashedRecordingsListView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(uiText("保留 30 天後自動永久刪除"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(uiText("清空垃圾桶"), role: .destructive) {
                    ui.isConfirmingEmptyTrash = true
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(viewModel.trashedRecordings.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.08))

            Divider()

            if filteredTrashedRecordings.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "trash")
                        .font(.system(size: 34))
                        .foregroundStyle(.tertiary)
                    Text(ui.searchText.isEmpty ? uiText("垃圾桶是空的") : uiText("找不到相符的已刪除錄音"))
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text(uiText("隨時可刪除不需要的錄音；移至垃圾桶後可於 30 天內隨時還原，逾期將自動永久刪除。"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                List(filteredTrashedRecordings, selection: $ui.selectedTrashedID) { trashed in
                    TrashedRecordingRowView(item: trashed)
                        .tag(trashed.id)
                        .contextMenu {
                            Button {
                                restoreTrashedItem(trashed)
                            } label: {
                                Label(uiText("還原錄音"), systemImage: "arrow.uturn.backward")
                            }
                            Divider()
                            Button(role: .destructive) {
                                ui.pendingPermanentDeleteItem = trashed
                            } label: {
                                Label(uiText("立即永久刪除"), systemImage: "trash.slash")
                            }
                        }
                }
                .listStyle(.inset)
            }
        }
    }

    private func deleteRecordingToTrash(_ item: ArchivedRecordingItem) {
        if ui.selectedRecordingID == item.id {
            player.stop()
            let remaining = filteredRecordings.filter { $0.id != item.id }
            ui.selectedRecordingID = remaining.first?.id
        }
        _ = viewModel.moveToTrash(item)
    }

    private func restoreTrashedItem(_ trashed: TrashedRecordingItem) {
        if ui.selectedTrashedID == trashed.id {
            player.stop()
            let remaining = filteredTrashedRecordings.filter { $0.id != trashed.id }
            ui.selectedTrashedID = remaining.first?.id
        }
        _ = viewModel.restoreFromTrash(trashed)
    }

    // MARK: - Column 3: Detail Inspector (Live Studio OR Playback & Minutes Reader OR Trash Inspector)
    @ViewBuilder
    private var detailPaneView: some View {
        if viewModel.isRecording || ui.showStudioMode {
            if ui.showLiveDraft, let draft = viewModel.liveDraft {
                LiveMinutesWorkspace(viewModel: viewModel, draft: draft, studio: {
                    ui.showLiveDraft = false
                }, openFinal: { item in
                    ui.selectedFilter = .all
                    ui.searchText = ""
                    ui.showStudioMode = false
                    ui.readerTab = .minutes
                    ui.selectedRecordingID = item.id
                    loadReadingContents(for: item)
                })
                .id(draft.id)
            } else {
                liveRecordingStudioView
            }
        } else if ui.selectedFilter == .recentlyDeleted {
            if let trashed = selectedTrashedRecording {
                trashedDetailView(for: trashed)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "trash.circle")
                        .font(.system(size: 46))
                        .foregroundStyle(.tertiary)
                    Text(uiText("最近刪除（垃圾桶）"))
                        .font(.title3.weight(.semibold))
                    Text(uiText("選擇左側的已刪除錄音可試聽、還原至原始資料夾，或立即永久刪除。\n超過 30 天未處理的錄音將自動永久清除。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            }
        } else if let item = selectedRecording {
            recordingDetailView(for: item)
        } else {
            liveRecordingStudioView
        }
    }

    private func trashedDetailView(for trashed: TrashedRecordingItem) -> some View {
        let daysLeft = trashed.remainingDays()
        let audioURL = viewModel.workflow.trashedAudioURL(for: trashed)
        return VStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(trashed.title)
                            .font(.title2.weight(.bold))
                            .textSelection(.enabled)
                        HStack(spacing: 10) {
                            Label(trashed.formattedDateTime, systemImage: "calendar")
                            Label(trashed.sourceBadgeLabel, systemImage: trashed.sourceSymbolName)
                            Label(trashed.formattedFileSize, systemImage: "doc")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        Button {
                            restoreTrashedItem(trashed)
                        } label: {
                            Label(uiText("還原錄音"), systemImage: "arrow.uturn.backward")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button(role: .destructive) {
                            ui.pendingPermanentDeleteItem = trashed
                        } label: {
                            Label(uiText("立即永久刪除"), systemImage: "trash.slash")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(daysLeft <= 5 ? .red : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(uiText("此錄音位於垃圾桶，將於 {0} 天後自動永久刪除", daysLeft))
                            .font(.subheadline.weight(.semibold))
                        Text(uiText("刪除時間：{0} (HKT) · 原歸檔位置：{1}", trashed.formattedDeletedAt, trashed.originalRelativePath))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(12)
                .background((daysLeft <= 5 ? Color.red : Color.orange).opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                if let audioURL {
                    VStack(spacing: 10) {
                        Slider(
                            value: Binding(
                                get: { player.currentTime },
                                set: { player.seek(to: $0) }
                            ),
                            in: 0...max(1, player.duration)
                        )
                        .tint(.orange)

                        HStack {
                            Text(MacAudioPlayerController.formatClock(player.currentTime))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            HStack(spacing: 18) {
                                Button { player.skip(by: -15) } label: {
                                    Image(systemName: "gobackward.15").font(.title3)
                                }.buttonStyle(.plain)
                                Button { player.togglePlayPause(for: audioURL) } label: {
                                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                        .font(.system(size: 34))
                                        .foregroundStyle(.orange)
                                }.buttonStyle(.plain)
                                Button { player.skip(by: 15) } label: {
                                    Image(systemName: "goforward.15").font(.title3)
                                }.buttonStyle(.plain)
                            }
                            Spacer()
                            Text("-\(MacAudioPlayerController.formatClock(max(0, player.duration - player.currentTime)))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(14)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(24)

            Spacer()
        }
    }

    private var liveRecordingStudioView: some View {
        ScrollView {
            VStack(spacing: 22) {
                // Header status pill
                HStack {
                    Label(
                        viewModel.isRecording ? uiText("正在錄音") : uiText("錄音工作台（待命）"),
                        systemImage: viewModel.isRecording ? "record.circle.fill" : "waveform.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(viewModel.isRecording ? .red : .secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background((viewModel.isRecording ? Color.red : Color.secondary).opacity(0.12))
                    .clipShape(Capsule())

                    Menu {
                        Button {
                            viewModel.resetAppDetectionToAuto()
                        } label: {
                            HStack {
                                Text(uiText("自動偵測（依即時發聲與會議視窗）"))
                                if !viewModel.isManualAppSelection {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        Button {
                            viewModel.selectSourceAppManually(nil)
                        } label: {
                            HStack {
                                Text(uiText("不標記來源 App（使用「會議錄音」）"))
                                if viewModel.isManualAppSelection && viewModel.selectedAppName.isEmpty {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }

                        let activeAudioApps = viewModel.selectableApps.filter { $0.isActiveAudio }
                        if !activeAudioApps.isEmpty {
                            Divider()
                            Section(uiText("正在發聲／通話中")) {
                                ForEach(activeAudioApps) { app in
                                    Button {
                                        viewModel.selectSourceAppManually(app.canonicalName)
                                    } label: {
                                        Text("\(app.canonicalName)（\(app.signal.badgePrefix)）")
                                    }
                                }
                            }
                        }

                        let otherApps = viewModel.selectableApps.filter { !$0.isActiveAudio }
                        if !otherApps.isEmpty {
                            Divider()
                            Section(uiText("目前開啟中的 App")) {
                                ForEach(otherApps) { app in
                                    Button {
                                        viewModel.selectSourceAppManually(app.canonicalName)
                                    } label: {
                                        Text(app.canonicalName)
                                    }
                                }
                            }
                        }

                        Divider()
                        Button(uiText("重新掃描發聲 App")) {
                            viewModel.refreshEnvironment()
                        }
                    } label: {
                        Label(viewModel.activeAppBadgeText, systemImage: viewModel.activeAppSymbolName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(viewModel.selectedAppName.isEmpty ? Color.secondary : (viewModel.isActiveAudioAppDetected ? Color.green : Color.accentColor))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background((viewModel.selectedAppName.isEmpty ? Color.secondary : (viewModel.isActiveAudioAppDetected ? Color.green : Color.accentColor)).opacity(0.12))
                            .clipShape(Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(uiText("系統會優先偵測正在發聲的 App，不會誤判背景閒置的微信；點擊可手動指定任意開啟中的 App"))
                    Spacer()
                    Text(viewModel.formattedArchiveDateTime)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                // Contextual First-Install / Permission Readiness Banner
                studioPermissionReadinessBanner

                // AI Key Readiness Banner (when user hasn't added an API key yet)
                if !viewModel.workflow.hasConfiguredAIReady {
                    HStack(spacing: 12) {
                        Image(systemName: "key.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(uiText("尚未設定 AI 轉錄與會議紀要金鑰"))
                                .font(.subheadline.weight(.semibold))
                            Text(uiText("錄音不需要金鑰。需要逐字稿或紀要時，可在「AI 與模型」連接自己的服務。"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(uiText("設定 AI")) {
                            ui.settingsTab = .aiKeys
                            ui.isShowingSettingsSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(14)
                    .background(Color.accentColor.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                HStack {
                    LiveLanguagePicker(viewModel: viewModel)
                    Spacer()
                    if viewModel.liveDraft != nil {
                        Button(viewModel.isRecording ? uiText("查看即時紀要") : uiText("查看上次雙語初稿")) {
                            ui.showStudioMode = true
                            ui.showLiveDraft = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                // Large Apple Voice Memos Clock & 28-Bar Live Acoustic Waveform
                VStack(spacing: 16) {
                    Text(viewModel.isRecording ? viewModel.formattedElapsed : "00:00")
                        .font(.system(size: 54, weight: .semibold, design: .monospaced))
                        .foregroundStyle(viewModel.isRecording ? .red : .primary)
                        .monospacedDigit()

                    HStack(alignment: .center, spacing: 5) {
                        ForEach(Array(viewModel.waveformHistory.enumerated()), id: \.offset) { _, level in
                            Capsule()
                                .fill(viewModel.isRecording ? Color.red : Color.secondary.opacity(0.28))
                                .frame(width: 6, height: max(8, CGFloat(level) * 72))
                                .animation(.easeOut(duration: 0.09), value: level)
                        }
                    }
                    .frame(height: 80)

                    // Concentric Apple Voice Memos Record Button
                    Button {
                        viewModel.toggleRecording()
                    } label: {
                        ZStack {
                            Circle()
                                .strokeBorder(Color.primary.opacity(0.75), lineWidth: 3.5)
                                .frame(width: 68, height: 68)
                            RoundedRectangle(cornerRadius: viewModel.isRecording ? 8 : 28, style: .continuous)
                                .fill(Color.red)
                                .frame(width: viewModel.isRecording ? 26 : 54, height: viewModel.isRecording ? 26 : 54)
                                .animation(.spring(response: 0.25, dampingFraction: 0.78), value: viewModel.isRecording)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isFinalizingRecording)
                    .help(viewModel.isRecording ? uiText("停止並儲存錄音") : uiText("立即開始錄音"))

                    Text(viewModel.isRecording ? uiText("點擊紅色方塊停止並儲存錄音") : uiText("點擊紅色按鈕立即開始錄音（背景整理期間亦可直接開始下一場）"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                // Native Grouped Metadata & Source Card
                VStack(alignment: .leading, spacing: 14) {
                    Text(uiText("會議主題與自動歸檔"))
                        .font(.headline)

                    HStack(spacing: 8) {
                        TextField(
                            uiText("輸入會議主題（選填）"),
                            text: $viewModel.meetingTitle
                        )
                        .textFieldStyle(.roundedBorder)

                        if !viewModel.meetingTitle.isEmpty {
                            Button(uiText("清除")) { viewModel.meetingTitle = "" }
                                .controlSize(.small)
                        }
                    }

                    HStack {
                        Text(uiText("目前錄音音源"))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { viewModel.sourceState.activeSource },
                            set: { viewModel.switchSource($0) }
                        )) {
                            Text(uiText("電腦裡面的聲音")).tag(AudioSourceMode.internalSystem)
                            Text(uiText("外面的聲音 (麥克風)")).tag(AudioSourceMode.externalMic)
                            Text(uiText("電腦 + 麥克風雙錄")).tag(AudioSourceMode.combined)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 340)
                        .disabled(viewModel.isRecording)
                    }

                    HStack {
                        Label(uiText("歸檔路徑"), systemImage: "folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(viewModel.archiveStorageDisplayName)/\(viewModel.archiveRelativePathPreview)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(18)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                // Optional Screen Recording & Visual Presentation Brief Card (Default OFF)
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label(uiText("會議錄屏與展示畫面 Brief（選用）"), systemImage: viewModel.isScreenCaptureEnabled || viewModel.isScreenCaptureActive ? "rectangle.inset.filled.and.person.filled" : "rectangle.on.rectangle.slash")
                            .font(.headline)
                            .foregroundStyle(viewModel.isScreenCaptureEnabled || viewModel.isScreenCaptureActive ? .indigo : .primary)
                        Spacer()
                        if viewModel.isScreenCaptureActive {
                            Label(uiText("錄屏中 · 已擷取 {0} 張", viewModel.capturedSlidesCount), systemImage: "record.circle.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.indigo.opacity(0.16))
                                .foregroundStyle(.indigo)
                                .clipShape(Capsule())
                        } else {
                            Text(uiText("防誤錄：預設關閉，錄完自動彈回關閉"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: Binding(
                        get: { viewModel.isScreenCaptureEnabled },
                        set: { enabled in
                            viewModel.isScreenCaptureEnabled = enabled
                            if enabled {
                                viewModel.refreshScreenTargets()
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(uiText("本次會議同時錄製對方展示畫面，錄完自動產出 Visual Brief"))
                                .font(.subheadline.weight(.medium))
                            Text(uiText("將保存精簡 2 fps 錄屏 (.mp4) 與換頁關鍵截圖，AI 交叉比對簡報內容與逐字稿。"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .disabled(viewModel.isRecording || viewModel.isFinalizingRecording)

                    if viewModel.isScreenCaptureEnabled || viewModel.isScreenCaptureActive {
                        Divider()

                        HStack(spacing: 10) {
                            Text(uiText("擷取範圍"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("", selection: Binding(
                                get: { viewModel.screenCaptureTargetMode },
                                set: { viewModel.setScreenCaptureTargetMode($0) }
                            )) {
                                ForEach(ScreenCaptureTargetMode.allCases) { mode in
                                    Text(mode.shortLabel).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(maxWidth: 340)
                            .disabled(viewModel.isRecording)

                            Button {
                                viewModel.refreshScreenTargets()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(viewModel.isRecording)
                            .help(uiText("重新掃描目前開啟的會議視窗與顯示器"))
                        }

                        if viewModel.screenCaptureTargetMode == .specificWindow {
                            HStack {
                                Text(uiText("指定視窗"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Picker(uiText("指定視窗"), selection: Binding(
                                    get: { viewModel.selectedWindowID ?? 0 },
                                    set: { viewModel.selectedWindowID = $0 == 0 ? nil : $0 }
                                )) {
                                    if viewModel.availableWindows.isEmpty {
                                        Text(uiText("找不到可用視窗，請點擊重新整理")).tag(UInt32(0))
                                    } else {
                                        ForEach(viewModel.availableWindows) { win in
                                            Text(win.displayLabel).tag(win.windowID)
                                        }
                                    }
                                }
                                .labelsHidden()
                                .disabled(viewModel.isRecording)
                            }
                        } else if viewModel.screenCaptureTargetMode == .entireDisplay && viewModel.availableDisplays.count > 1 {
                            HStack {
                                Text(uiText("指定螢幕"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Picker(uiText("指定螢幕"), selection: Binding(
                                    get: { viewModel.selectedDisplayID ?? 0 },
                                    set: { viewModel.selectedDisplayID = $0 == 0 ? nil : $0 }
                                )) {
                                    ForEach(viewModel.availableDisplays) { disp in
                                        Text(disp.label).tag(disp.displayID)
                                    }
                                }
                                .labelsHidden()
                                .disabled(viewModel.isRecording)
                            }
                        }

                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: viewModel.screenCaptureTargetMode == .autoMeetingWindow && viewModel.detectedAutoMeetingWindow == nil && !viewModel.isScreenCaptureActive ? "exclamationmark.triangle.fill" : "lock.shield.fill")
                                .foregroundStyle(viewModel.screenCaptureTargetMode == .autoMeetingWindow && viewModel.detectedAutoMeetingWindow == nil && !viewModel.isScreenCaptureActive ? .orange : .indigo)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(viewModel.isScreenCaptureActive ? uiText("正在鎖定錄屏：{0}", viewModel.activeScreenTargetLabel) : viewModel.screenCapturePreviewSummary)
                                    .font(.caption.weight(.semibold))
                                Text(viewModel.screenCaptureTargetMode.privacyHint)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if viewModel.isScreenCaptureActive, let preview = viewModel.latestSlidePreviewImage {
                            HStack(spacing: 12) {
                                Image(nsImage: preview)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(height: 92)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(Color.indigo.opacity(0.35), lineWidth: 1)
                                    )
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(uiText("最新擷取的展示畫面（第 {0} 張）", viewModel.capturedSlidesCount))
                                        .font(.caption.weight(.semibold))
                                    Text(uiText("當對方切換投影片或捲動畫面時，系統會自動去重並擷取清晰截圖，錄完後即時交給 AI 產出 Brief。"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(10)
                            .background(Color.indigo.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

                        if let screenWarn = viewModel.screenCaptureWarning {
                            Label(screenWarn, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .padding(18)
                .background(viewModel.isScreenCaptureEnabled || viewModel.isScreenCaptureActive ? Color.indigo.opacity(0.06) : Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder((viewModel.isScreenCaptureEnabled || viewModel.isScreenCaptureActive) ? Color.indigo.opacity(0.32) : Color.clear, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                // Processing / Feedback Banner
                if viewModel.isProcessingPipeline || viewModel.lastPipelineSummary != nil || viewModel.errorMessage != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        if viewModel.isProcessingPipeline {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                let titlePart = viewModel.activePipelineTitle.map { "「\($0)」" } ?? ""
                                let queuePart = viewModel.pendingPipelineCount > 1 ? uiText("（尚有 {0} 筆排隊）", viewModel.pendingPipelineCount) : ""
                                Text(uiText("背景正在整理{0}逐字稿與中英文 Notion 紀要{1} — 您隨時可直接開始下一場錄音。", titlePart, queuePart))
                                    .font(.subheadline)
                            }
                        } else {
                            Text(interfaceNotice(viewModel.statusMessage))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if let summary = viewModel.lastPipelineSummary {
                            Label(summary, systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                        if let err = viewModel.errorMessage {
                            Label(err, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(24)
            .frame(maxWidth: 740)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var studioPermissionReadinessBanner: some View {
        let activeSource = viewModel.sourceState.activeSource
        let usingLoopback = activeSource == .internalSystem && !(viewModel.sourceState.selectedLoopbackDeviceUID ?? "").isEmpty
        let activeReady = viewModel.permissions.isAuthorized(for: activeSource, usingVirtualLoopback: usingLoopback)
        let missingAny = !viewModel.permissions.screenCaptureAuthorized || !viewModel.permissions.microphoneAuthorized

        if !activeReady {
            let needsScreen = activeSource.includesInternal && !usingLoopback && !viewModel.permissions.screenCaptureAuthorized
            let needsMic = (activeSource.includesExternal || usingLoopback) && !viewModel.permissions.microphoneAuthorized
            let focus: PermissionSetupFocus = (needsScreen && needsMic) ? .all : (needsScreen ? .screenCapture : .microphone)
            let missingLabel = (needsScreen && needsMic)
                ? uiText("螢幕與系統音訊錄製、麥克風")
                : (needsScreen ? uiText("螢幕與系統音訊錄製") : uiText("麥克風"))

            HStack(spacing: 12) {
                Image(systemName: "hand.draw.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(uiText("尚未完成「{0}」權限設定", missingLabel))
                        .font(.subheadline.weight(.semibold))
                    Text(uiText("點擊右側按鈕，將自動開啟「系統設定」並在旁邊彈出浮動拖拉小視窗，免自己找檔案。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(uiText("立即設定權限")) {
                    viewModel.startGuidedPermissionSetup(focus: focus, autoStartRecording: false)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(14)
            .background(Color.orange.opacity(0.10))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if missingAny {
            let missingMicOnly = viewModel.permissions.screenCaptureAuthorized && !viewModel.permissions.microphoneAuthorized
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.accentColor)
                Text(missingMicOnly
                     ? uiText("電腦內部錄音已就緒；「麥克風權限」尚未授權，可先一鍵開啟以便日後使用麥克風或雙錄。")
                     : uiText("麥克風錄音已就緒；「螢幕與系統音訊錄製」尚未授權，可先設定以錄製 Teams / Zoom 聲音。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(missingMicOnly ? uiText("一鍵授權麥克風") : uiText("設定系統音訊權限")) {
                    viewModel.startGuidedPermissionSetup(
                        focus: missingMicOnly ? .microphone : .screenCapture,
                        autoStartRecording: false
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.accentColor.opacity(0.07))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func recordingDetailView(for item: ArchivedRecordingItem) -> some View {
        VStack(spacing: 0) {
            // Top Header & Quick Actions (2-row layout so buttons never clip or squeeze title on narrower windows)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(item.title)
                        .font(.title2.weight(.bold))
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Spacer()
                }

                HStack(spacing: 10) {
                    Label(item.formattedDateTime, systemImage: "calendar")
                    Label(item.sourceBadgeLabel, systemImage: item.sourceSymbolName)
                    Label(item.formattedFileSize, systemImage: "doc")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    Button {
                        viewModel.workflow.openActiveStorageFolderInFinder(selecting: item.fileURL)
                    } label: {
                        Label("Finder", systemImage: "folder")
                    }
                    .controlSize(.small)
                    .fixedSize()

                    if let videoURL = item.screenVideoURL {
                        Button {
                            NSWorkspace.shared.open(videoURL)
                        } label: {
                            Label(uiText("錄屏"), systemImage: "play.rectangle.fill")
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }

                    if let obsURL = item.obsidianTranscriptURL {
                        Button {
                            NSWorkspace.shared.open(obsURL)
                        } label: {
                            Label("Obsidian", systemImage: "doc.text")
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }

                    if item.isNotionSynced
                        || viewModel.workflow.workflowRecordsByFileName[item.fileName]?.notionExternalURL != nil
                        || viewModel.workflow.deliverySettings.notion.enabled {
                        Button {
                            viewModel.openNotionPage(for: item)
                        } label: {
                            Label("Notion", systemImage: "arrow.up.right.square")
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .help(item.notionPageURL != nil ? uiText("開啟此場會議的 Notion 紀要頁面") : uiText("開啟 Notion 會議紀要資料庫總覽"))
                    }

                    Button {
                        ui.emailRecapTarget = EmailRecapSheetTarget(item: item, initialLanguage: nil)
                    } label: {
                        Label(uiText("郵件"), systemImage: "envelope")
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help(uiText("選擇中文、英文或雙語 Recap 並寄出進階會議紀要郵件"))

                    let isReprocessingThisItem = viewModel.isBusy(item)
                    Button {
                        Task { await viewModel.reprocessRecording(item) }
                    } label: {
                        if isReprocessingThisItem {
                            HStack(spacing: 4) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text(uiText("整理中…"))
                            }
                        } else {
                            Label(uiText("重新整理"), systemImage: "sparkles")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(isReprocessingThisItem)
                    .help(uiText("紀要未完成時沿用已儲存的逐字稿，其餘錄音會重新轉錄及整理"))

                    Spacer(minLength: 4)

                    Button(role: .destructive) {
                        deleteRecordingToTrash(item)
                    } label: {
                        Label(uiText("刪除"), systemImage: "trash")
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help(uiText("刪除並移至垃圾桶（30 天內可還原，逾期自動永久刪除）"))
                    .keyboardShortcut(.delete, modifiers: .command)
                }

                // Apple Voice Memos Scrubber Audio Player Card
                VStack(spacing: 10) {
                    Slider(
                        value: Binding(
                            get: { player.currentTime },
                            set: { player.seek(to: $0) }
                        ),
                        in: 0...max(1, player.duration)
                    )
                    .tint(.red)

                    HStack {
                        Text(MacAudioPlayerController.formatClock(player.currentTime))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Spacer()

                        HStack(spacing: 18) {
                            Button {
                                player.skip(by: -15)
                            } label: {
                                Image(systemName: "gobackward.15")
                                    .font(.title3)
                            }
                            .buttonStyle(.plain)

                            Button {
                                player.togglePlayPause(for: item.fileURL)
                            } label: {
                                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 34))
                                    .foregroundStyle(Color.accentColor)
                            }
                            .buttonStyle(.plain)

                            Button {
                                player.skip(by: 15)
                            } label: {
                                Image(systemName: "goforward.15")
                                    .font(.title3)
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer()

                        HStack(spacing: 10) {
                            Menu("\(String(format: "%g", player.playbackRate))×") {
                                ForEach([Float(1.0), 1.25, 1.5, 2.0], id: \.self) { rate in
                                    Button("\(String(format: "%g", rate))×") {
                                        player.setRate(rate)
                                    }
                                }
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()

                            Text("-\(MacAudioPlayerController.formatClock(max(0, player.duration - player.currentTime)))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let playErr = player.errorMessage {
                        Text(playErr).font(.caption).foregroundStyle(.red)
                    }
                }
                .padding(14)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                if viewModel.isProcessingPipeline {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(uiText("正在轉錄並傳送至已連結的目的地（郵件／Google Drive／Obsidian／Notion／Webhook）…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if viewModel.editingMinutesFiles.contains(item.fileName) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(viewModel.statusMessage).font(.caption)
                    }
                } else if viewModel.pendingBackgroundFiles.contains(item.fileName) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(item.obsidianTranscriptURL == nil ? "背景正在轉錄，完成後會自動更新。" : "逐字稿已儲存，背景正在整理紀要。")
                            .font(.caption)
                    }
                } else if item.notionSyncStatus == "minutes_pending" {
                    Text("逐字稿已儲存，紀要未完成。請按「重新整理」從逐字稿重試。")
                        .font(.caption).foregroundStyle(.orange)
                } else if let summary = viewModel.lastPipelineSummary, viewModel.errorMessage == nil {
                    Label(summary, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                if let err = viewModel.errorMessage {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                deliveryStatusCard(for: item)
            }
            .padding(20)

            Divider()

            // Segmented Reader Tabs
            VStack(spacing: 0) {
                Picker(uiText("內容檢視"), selection: $ui.readerTab) {
                    ForEach(DetailReaderTab.allCases) { tab in
                        Text(uiText(tab.rawValue)).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        switch ui.readerTab {
                        case .transcript:
                            if ui.loadedTranscriptText.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(uiText("尚未找到對應的 Obsidian 逐字稿檔案。"))
                                        .font(.headline)
                                        .foregroundStyle(.secondary)
                                    Text(uiText("點擊上方「重新整理紀要」即可自動轉錄並寫入 Obsidian 本機逐字稿與 Notion 會議紀要。"))
                                        .font(.subheadline)
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 20)
                            } else {
                                Text(ui.loadedTranscriptText)
                                    .font(.body)
                                    .lineSpacing(5)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        case .minutes:
                            if let draft = viewModel.draft(for: item.fileURL) {
                                if ui.loadedMinutesText.isEmpty {
                                    LiveMinutesCard(draft: draft).id(draft.id)
                                } else {
                                    DisclosureGroup("查看會中雙語初稿") {
                                        LiveMinutesCard(draft: draft).id(draft.id)
                                    }
                                }
                            }
                            if ui.loadedMinutesText.isEmpty && viewModel.draft(for: item.fileURL) == nil {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(uiText("本機尚未快取此場會議的紀要 Markdown。"))
                                        .font(.headline)
                                        .foregroundStyle(.secondary)
                                    Text(uiText("您可以直接點擊上方「Notion 紀要」檢視已同步的線上會議紀要，或點擊「重新整理紀要」立即產出。"))
                                        .font(.subheadline)
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 20)
                            } else {
                                Text(ui.loadedMinutesText)
                                    .font(.body)
                                    .lineSpacing(5)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        case .visualBrief:
                            VStack(alignment: .leading, spacing: 14) {
                                HStack(spacing: 10) {
                                    if let videoURL = item.screenVideoURL {
                                        Button {
                                            NSWorkspace.shared.open(videoURL)
                                        } label: {
                                            Label(uiText("播放會議錄屏 (.mp4)"), systemImage: "play.rectangle.fill")
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.indigo)
                                        .controlSize(.small)
                                    }
                                    if let slidesDir = item.slidesDirectoryURL {
                                        Button {
                                            NSWorkspace.shared.open(slidesDir)
                                        } label: {
                                            Label(uiText("開啟截圖資料夾（{0} 張）", ui.loadedSlides.count), systemImage: "photo.on.rectangle.angled")
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                    Spacer()
                                }

                                if !ui.loadedSlides.isEmpty {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(uiText("自動擷取的對方展示畫面（點擊可放大檢視）"))
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                        ScrollView(.horizontal, showsIndicators: true) {
                                            HStack(spacing: 10) {
                                                ForEach(ui.loadedSlides) { slide in
                                                    Button {
                                                        NSWorkspace.shared.open(slide.fileURL)
                                                    } label: {
                                                        VStack(alignment: .leading, spacing: 4) {
                                                            if let img = slide.image {
                                                                Image(nsImage: img)
                                                                    .resizable()
                                                                    .aspectRatio(contentMode: .fill)
                                                                    .frame(width: 176, height: 104)
                                                                    .clipped()
                                                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                            } else {
                                                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                                    .fill(Color.secondary.opacity(0.15))
                                                                    .frame(width: 176, height: 104)
                                                                    .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                                                            }
                                                            Text("[\(slide.timestampLabel)]")
                                                                .font(.caption2.monospacedDigit())
                                                                .foregroundStyle(.secondary)
                                                        }
                                                    }
                                                    .buttonStyle(.plain)
                                                }
                                            }
                                            .padding(.vertical, 4)
                                        }
                                    }
                                    Divider()
                                }

                                if ui.loadedVisualBriefText.isEmpty {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Text(item.hasScreenCapture ? uiText("尚未載入畫面分析 Brief。") : uiText("這筆錄音未開啟會議錄屏。"))
                                            .font(.headline)
                                            .foregroundStyle(.secondary)
                                        Text(item.hasScreenCapture
                                             ? uiText("背景管線分析完成後會自動顯示在此，或點擊上方「重新整理紀要」立即產出對方展示畫面 Brief。")
                                             : uiText("下次開會前在錄音面板勾選「同時錄製會議畫面並分析 Brief」，系統即會錄製對方展示畫面並產出重點分析。"))
                                            .font(.subheadline)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.vertical, 12)
                                } else {
                                    Text(ui.loadedVisualBriefText)
                                        .font(.body)
                                        .lineSpacing(5)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        case .info:
                            VStack(alignment: .leading, spacing: 10) {
                                infoRow(uiText("檔案名稱"), item.fileName)
                                infoRow(uiText("儲存位置"), "\(viewModel.archiveStorageDisplayName)/\(item.relativePath)")
                                infoRow(uiText("錄音音源"), item.sourceBadgeLabel)
                                infoRow(uiText("錄製時間"), "\(item.formattedDateTime) (HKT)")
                                infoRow(uiText("檔案大小"), item.formattedFileSize)
                                infoRow(uiText("錄音長度"), item.formattedDuration)
                                infoRow(uiText("會議錄屏檔 (.mp4)"), item.screenVideoURL?.path ?? uiText("未開啟錄屏"))
                                infoRow(uiText("換頁截圖目錄"), item.slidesDirectoryURL?.path ?? uiText("未開啟錄屏"))
                                infoRow(uiText("畫面分析 Brief"), item.visualBriefMarkdownURL?.path ?? uiText("尚未產出"))
                                infoRow(uiText("Obsidian 逐字稿"), item.obsidianTranscriptURL?.path ?? uiText("尚未對應"))
                                infoRow(uiText("本機紀要檔"), item.localMinutesMarkdownURL?.path ?? uiText("尚未快取"))
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(uiText("Notion 會議紀要"))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    HStack(spacing: 10) {
                                        Text(
                                            item.notionPageURL?.absoluteString
                                                ?? (item.isNotionSynced ? uiText("已同步至 Notion 會議紀要資料庫") : uiText("尚未同步或尚未對應連結"))
                                        )
                                        .font(.callout.monospaced())
                                        .textSelection(.enabled)
                                        Spacer()
                                        Button {
                                            viewModel.openNotionPage(for: item)
                                        } label: {
                                            Label(item.notionPageURL != nil ? uiText("開啟此筆 Notion 頁面") : uiText("開啟 Notion 會議總覽"), systemImage: "arrow.up.right.square")
                                        }
                                        .controlSize(.small)
                                        .buttonStyle(.bordered)
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder
    private func deliveryStatusCard(for item: ArchivedRecordingItem) -> some View {
        let record = viewModel.workflow.workflowRecordsByFileName[item.fileName]
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label(uiText("同步狀態"), systemImage: "paperplane.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Spacer()
                if item.isNotionSynced || record?.notionExternalURL != nil {
                    Button {
                        viewModel.openNotionPage(for: item)
                    } label: {
                        Label(item.notionPageURL != nil ? uiText("開啟 Notion") : uiText("Notion 總覽"), systemImage: "arrow.up.right.square")
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .fixedSize()
                }
                Button(uiText("郵件寄出")) {
                    ui.emailRecapTarget = EmailRecapSheetTarget(item: item, initialLanguage: nil)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .fixedSize()
                .help(uiText("選擇中文、英文或雙語 Recap 並預覽寄出"))

                Button(uiText("重新傳送")) {
                    Task { await viewModel.retryDelivery(for: item) }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .fixedSize()
                .disabled(viewModel.isProcessingPipeline)
            }

            if let report = record?.deliveryReport {
                let activeResults = report.results.filter { $0.status != .skipped }
                if activeResults.isEmpty {
                    Text(uiText("尚未啟用任何傳送目的地，請至「設定 → 分享與同步」開啟電子郵件或外部應用同步。"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    FlowDeliveryBadgesView(results: activeResults)
                    if let firstError = activeResults.first(where: { $0.status == .failed })?.errorMessage {
                        Text(uiText("最近失敗原因：{0}", firstError))
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                }
            } else if item.obsidianTranscriptURL != nil || item.isNotionSynced || item.localMinutesMarkdownURL != nil {
                HStack(spacing: 6) {
                    Label(uiText("Drive 已歸檔"), systemImage: "checkmark.circle.fill")
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.14))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                    if item.obsidianTranscriptURL != nil {
                        Label(uiText("Obsidian 已同步"), systemImage: "checkmark.circle.fill")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.green.opacity(0.14))
                            .foregroundStyle(.green)
                            .clipShape(Capsule())
                    }
                    if item.isNotionSynced {
                        Label(uiText("Notion 已同步"), systemImage: "checkmark.circle.fill")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.indigo.opacity(0.14))
                            .foregroundStyle(.indigo)
                            .clipShape(Capsule())
                    }
                    Spacer(minLength: 0)
                }
            } else {
                Text(uiText("尚未執行同步紀錄，可點擊「重新整理紀要」或「重新傳送」立即產出並同步至 Obsidian 與 Notion。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospaced())
                .textSelection(.enabled)
        }
        .padding(.vertical, 3)
    }

    private func loadReadingContents(for item: ArchivedRecordingItem) {
        if let obsURL = item.obsidianTranscriptURL,
           let content = viewModel.workflow.readTextFromScopedFile(obsURL) {
            ui.loadedTranscriptText = content
        } else if let record = viewModel.workflow.workflowRecordsByFileName[item.fileName],
                  !record.transcriptText.isEmpty {
            ui.loadedTranscriptText = record.transcriptText
        } else {
            ui.loadedTranscriptText = ""
        }

        if let minURL = item.localMinutesMarkdownURL,
           let content = viewModel.workflow.readTextFromScopedFile(minURL) {
            ui.loadedMinutesText = content
        } else {
            ui.loadedMinutesText = ""
        }

        if let briefURL = item.visualBriefMarkdownURL,
           let content = viewModel.workflow.readTextFromScopedFile(briefURL) {
            ui.loadedVisualBriefText = content
        } else if let extracted = extractVisualBriefSection(from: ui.loadedMinutesText) ?? extractVisualBriefSection(from: ui.loadedTranscriptText) {
            ui.loadedVisualBriefText = extracted
        } else {
            ui.loadedVisualBriefText = ""
        }

        ui.loadedSlides = loadSlideThumbnails(for: item)
    }

    private func extractVisualBriefSection(from markdown: String) -> String? {
        guard !markdown.isEmpty else { return nil }
        let markers = ["## 對方展示畫面分析 Brief", "## Visual Presentation Brief", "## 🖥️ 對方展示畫面分析 Brief"]
        for marker in markers {
            if let range = markdown.range(of: marker) {
                let tail = String(markdown[range.lowerBound...])
                if let nextH2 = tail.range(of: "\n## 完整逐字稿") {
                    return String(tail[..<nextH2.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return tail.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private func loadSlideThumbnails(for item: ArchivedRecordingItem) -> [LoadedSlideThumbnail] {
        guard let slidesDir = item.slidesDirectoryURL else { return [] }
        let fm = FileManager.default
        if let manifestURL = item.slidesManifestURL,
           let data = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONDecoder().decode(ScreenSlidesManifest.self, from: data) {
            return manifest.frames.prefix(30).compactMap { frame in
                let imgURL = slidesDir.appendingPathComponent(frame.fileName, isDirectory: false)
                guard fm.fileExists(atPath: imgURL.path) else { return nil }
                return LoadedSlideThumbnail(
                    id: frame.fileName,
                    fileURL: imgURL,
                    timestampLabel: frame.timestampLabel,
                    image: NSImage(contentsOf: imgURL)
                )
            }
        }
        guard let entries = try? fm.contentsOfDirectory(at: slidesDir, includingPropertiesForKeys: nil) else {
            return []
        }
        return entries
            .filter { ["jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .prefix(30)
            .map { url in
                LoadedSlideThumbnail(
                    id: url.lastPathComponent,
                    fileURL: url,
                    timestampLabel: url.deletingPathExtension().lastPathComponent,
                    image: NSImage(contentsOf: url)
                )
            }
    }

    private func openImportAudioPanel() {
        let panel = NSOpenPanel()
        panel.title = uiText("選取要轉成會議紀要的音檔或影片")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio, .mpeg4Movie, .movie]
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await viewModel.ingestExternalFile(url)
            }
        }
    }
}

struct RecordingListRowView: View {
    let item: ArchivedRecordingItem

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text(item.formattedDuration)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Text(item.formattedDateTime)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("·")
                    .foregroundStyle(.tertiary)
                Label(item.sourceBadgeLabel, systemImage: item.sourceSymbolName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 4) {
                if item.obsidianTranscriptURL != nil {
                    Text(uiText("逐字稿"))
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.14))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                }
                if item.localMinutesMarkdownURL != nil {
                    Text(uiText("紀要"))
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(Capsule())
                }
                if item.isNotionSynced {
                    Text("Notion")
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.indigo.opacity(0.14))
                        .foregroundStyle(.indigo)
                        .clipShape(Capsule())
                }
                if item.hasScreenCapture {
                    Text(uiText("錄屏"))
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.14))
                        .foregroundStyle(.purple)
                        .clipShape(Capsule())
                }
                Spacer(minLength: 4)
                Text(item.formattedFileSize)
                    .font(.caption2)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }
}

struct TrashedRecordingRowView: View {
    let item: TrashedRecordingItem

    var body: some View {
        let daysLeft = item.remainingDays()
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text(item.formattedDuration)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Text(item.formattedDateTime)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("·")
                    .foregroundStyle(.tertiary)
                Label(item.sourceBadgeLabel, systemImage: item.sourceSymbolName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Label(uiText("剩餘 {0} 天", daysLeft), systemImage: "clock")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background((daysLeft <= 5 ? Color.red : Color.orange).opacity(0.15))
                    .foregroundStyle(daysLeft <= 5 ? .red : .orange)
                    .clipShape(Capsule())
                Spacer()
                Text(item.formattedFileSize)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }
}

struct FlowDeliveryBadgesView: View {
    let results: [DeliveryDestinationResult]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(results, id: \.destination) { result in
                let color: Color = {
                    switch result.status {
                    case .succeeded: return .green
                    case .composePrepared: return .blue
                    case .failed: return .red
                    case .skipped: return .secondary
                    }
                }()
                let icon: String = {
                    switch result.status {
                    case .succeeded: return "checkmark.circle.fill"
                    case .composePrepared: return "envelope.badge.fill"
                    case .failed: return "exclamationmark.triangle.fill"
                    case .skipped: return "minus.circle"
                    }
                }()
                let displayStatus = result.status == .composePrepared ? uiText("郵件草稿已備妥") : result.status.displayName
                Label("\(result.destination.displayName)：\(displayStatus)", systemImage: icon)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(color.opacity(0.14))
                    .foregroundStyle(color)
                    .clipShape(Capsule())
                    .help(result.summary)
            }
        }
    }
}

extension Notification.Name {
    static let meetingRecorderOpenSettingsSheet = Notification.Name("meetingRecorderOpenSettingsSheet")
    static let meetingRecorderOpenImportPanel = Notification.Name("meetingRecorderOpenImportPanel")
    static let meetingRecorderShowStudio = Notification.Name("meetingRecorderShowStudio")
}

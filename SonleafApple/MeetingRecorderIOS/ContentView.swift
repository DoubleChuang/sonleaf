import MeetingRecorderCore
import MeetingRecorderKit
import SwiftUI

public struct ContentView: View {
    @ObservedObject private var viewModel: RecorderViewModel
    @StateObject private var player = AudioPlaybackController()

    @State private var selectedTab: Int = 0
    @State private var searchText: String = ""
    @State private var expandedRecordingID: RecordingItem.ID?
    @State private var isShowingOnboarding = false
    @State private var shareItemURL: URL?
    @State private var emailRecapItem: RecordingItem?
    @State private var speakerLabelingItem: RecordingItem?
    @State private var pendingDeleteItem: RecordingItem?
    @State private var isMultiSelectMode: Bool = false
    @State private var selectedDeleteIDs: Set<RecordingItem.ID> = []
    @State private var isConfirmingBatchDelete: Bool = false

    public init(viewModel: RecorderViewModel) {
        self.viewModel = viewModel
    }

    private var filteredRecordings: [RecordingItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return viewModel.recordings }
        return viewModel.recordings.filter {
            $0.fileName.lowercased().contains(q)
            || $0.sourceMode.shortLabel.lowercased().contains(q)
        }
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            recordingsTab
                .tabItem {
                    Label(uiText("所有錄音"), systemImage: "waveform")
                }
                .tag(0)

            studioTab
                .tabItem {
                    Label(uiText("錄音工作台"), systemImage: "record.circle")
                }
                .tag(1)

            EndUserSettingsView(viewModel: viewModel)
                .tabItem {
                    Label(uiText("設定"), systemImage: "gearshape")
                }
                .tag(2)
        }
        .tint(.teal)
        .onAppear {
            if !viewModel.hasCompletedOnboarding {
                isShowingOnboarding = true
            }
        }
        .sheet(isPresented: $isShowingOnboarding) {
            EndUserOnboardingSheet(viewModel: viewModel, openStudio: { selectedTab = 1 })
        }
        #if canImport(UIKit)
        .sheet(item: shareSheetBinding) { wrapper in
            ShareSheetView(
                activityItems: [wrapper.url],
                scopedFolderBookmarkData: viewModel.storageConfig.activePreset == .appDocuments
                    ? nil
                    : viewModel.storageConfig.bookmarkData,
                bookmarkResolver: viewModel.bookmarkResolver
            )
        }
        #endif
        .sheet(item: $emailRecapItem) { item in
            IOSEmailRecapComposerSheet(item: item, viewModel: viewModel)
        }
        .sheet(item: $speakerLabelingItem) { item in
            IOSSpeakerLabelingSheet(item: item, viewModel: viewModel, player: player)
        }
        .sheet(item: mailComposeBinding) { wrapper in
            MailComposeSheet(payload: wrapper.payload) { status in
                viewModel.statusMessage = status
            }
        }
        .confirmationDialog(
            deleteDialogTitle,
            isPresented: Binding(
                get: { pendingDeleteItem != nil },
                set: { if !$0 { pendingDeleteItem = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = pendingDeleteItem {
                Button(uiText("確認刪除手機錄音"), role: .destructive) {
                    performSingleDelete(target)
                }
                Button(uiText("取消"), role: .cancel) {
                    pendingDeleteItem = nil
                }
            }
        } message: {
            if let target = pendingDeleteItem {
                Text(uiText("刪除後將移除裝置上的「{0}」，此操作無法復原。", target.fileName))
            }
        }
        .confirmationDialog(
            uiText("確定要刪除已選取的 {0} 筆錄音？", selectedDeleteIDs.count),
            isPresented: $isConfirmingBatchDelete,
            titleVisibility: .visible
        ) {
            Button(uiText("刪除已選錄音（{0} 筆）", selectedDeleteIDs.count), role: .destructive) {
                performBatchDelete()
            }
            Button(uiText("取消"), role: .cancel) {}
        } message: {
            Text(uiText("批次刪除將移除已勾選的本機錄音檔案，刪除後無法復原。"))
        }
    }

    private var deleteDialogTitle: String {
        guard let target = pendingDeleteItem else { return uiText("刪除錄音") }
        return uiText("刪除「{0}」？", target.fileName)
    }

    private func performSingleDelete(_ item: RecordingItem) {
        if player.loadedURL?.standardizedFileURL == item.fileURL.standardizedFileURL {
            player.stop()
        }
        if expandedRecordingID == item.id {
            expandedRecordingID = nil
        }
        pendingDeleteItem = nil
        Task {
            _ = await viewModel.deleteRecording(item)
        }
    }

    private func performBatchDelete() {
        let targets = filteredRecordings.filter { selectedDeleteIDs.contains($0.id) }
        if let loaded = player.loadedURL?.standardizedFileURL,
           targets.contains(where: { $0.fileURL.standardizedFileURL == loaded }) {
            player.stop()
        }
        if let exp = expandedRecordingID, selectedDeleteIDs.contains(exp) {
            expandedRecordingID = nil
        }
        selectedDeleteIDs.removeAll()
        isMultiSelectMode = false
        Task {
            _ = await viewModel.deleteRecordings(targets)
        }
    }

    private var shareSheetBinding: Binding<ShareableURLWrapper?> {
        Binding(
            get: { shareItemURL.map { ShareableURLWrapper(url: $0) } },
            set: { shareItemURL = $0?.url }
        )
    }

    private var mailComposeBinding: Binding<MailComposeWrapper?> {
        Binding(
            get: { viewModel.activeMailComposePayload.map { MailComposeWrapper(payload: $0) } },
            set: { viewModel.activeMailComposePayload = $0?.payload }
        )
    }

    // MARK: - Tab 1: Recordings List + Inline Player + Delivery Status + Bottom Tray

    private var recordingsTab: some View {
        NavigationStack {
            Group {
                if filteredRecordings.isEmpty {
                    List {
                        statusBannersSection
                        Section {
                            ContentUnavailableView(
                                searchText.isEmpty ? uiText("尚無會議錄音") : uiText("找不到相符的錄音"),
                                systemImage: "waveform",
                                description: Text(uiText("點擊下方紅色錄音鍵即可開始錄製，錄音檔將儲存於「{0}」，並可一鍵生成會議紀要與傳送至多個平台。", viewModel.storageConfig.interfaceName))
                            )
                        }
                    }
                    .listStyle(.insetGrouped)
                } else {
                    List {
                        statusBannersSection

                        Section(uiText("目前儲存位置")) {
                            HStack {
                                Label(viewModel.storageConfig.interfaceName, systemImage: "folder.fill")
                                    .font(.subheadline)
                                Spacer()
                                Button(uiText("變更")) {
                                    selectedTab = 2
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }

                        Section(uiText("已歸檔錄音 ({0})", filteredRecordings.count)) {
                            ForEach(filteredRecordings) { item in
                                libraryListRow(item)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle(uiText("所有錄音"))
            .searchable(text: $searchText, prompt: uiText("搜尋會議主題或檔名"))
            .toolbar {
                #if os(iOS)
                libraryToolbarItems
                #endif
            }
            .safeAreaInset(edge: .bottom) {
                voiceMemosBottomTray
            }
        }
    }

    @ViewBuilder
    private func libraryListRow(_ item: RecordingItem) -> some View {
        HStack(spacing: 10) {
            if isMultiSelectMode {
                Button {
                    if selectedDeleteIDs.contains(item.id) {
                        selectedDeleteIDs.remove(item.id)
                    } else {
                        selectedDeleteIDs.insert(item.id)
                    }
                } label: {
                    Image(systemName: selectedDeleteIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selectedDeleteIDs.contains(item.id) ? Color.red : Color.secondary)
                }
                .buttonStyle(.plain)
            }

            recordingRow(item)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            librarySwipeActions(for: item)
        }
    }

    @ViewBuilder
    private func librarySwipeActions(for item: RecordingItem) -> some View {
        Button(role: .destructive) {
            pendingDeleteItem = item
        } label: {
            Label(uiText("刪除"), systemImage: "trash")
        }

        Button {
            speakerLabelingItem = item
        } label: {
            Label(uiText("標記發言人"), systemImage: "person.wave.2")
        }
        .tint(.indigo)

        Button {
            shareItemURL = item.fileURL
        } label: {
            Label(uiText("分享"), systemImage: "square.and.arrow.up")
        }
        .tint(.blue)
    }

    #if os(iOS)
    @ToolbarContentBuilder
    private var libraryToolbarItems: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if isMultiSelectMode {
                Button(uiText("取消")) {
                    isMultiSelectMode = false
                    selectedDeleteIDs.removeAll()
                }
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if !filteredRecordings.isEmpty {
                if isMultiSelectMode {
                    Button(selectedDeleteIDs.count == filteredRecordings.count ? uiText("取消全選") : uiText("全選")) {
                        if selectedDeleteIDs.count == filteredRecordings.count {
                            selectedDeleteIDs.removeAll()
                        } else {
                            selectedDeleteIDs = Set(filteredRecordings.map(\.id))
                        }
                    }
                    Button(role: .destructive) {
                        isConfirmingBatchDelete = true
                    } label: {
                        Text(uiText("刪除({0})", selectedDeleteIDs.count))
                            .foregroundStyle(selectedDeleteIDs.isEmpty ? Color.secondary : Color.red)
                    }
                    .disabled(selectedDeleteIDs.isEmpty)
                } else {
                    Button(uiText("多選")) {
                        isMultiSelectMode = true
                        selectedDeleteIDs.removeAll()
                    }
                    Button {
                        viewModel.refreshRecordings()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel(uiText("重新掃描錄音"))
                }
            } else {
                Button {
                    viewModel.refreshRecordings()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel(uiText("重新掃描錄音"))
            }
        }
    }
    #endif

    @ViewBuilder
    private var statusBannersSection: some View {
        if viewModel.isWatchPaired {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: viewModel.isWatchReachable ? "applewatch.radiowaves.left.and.right" : "applewatch")
                        .font(.title3)
                        .foregroundStyle(viewModel.isWatchReachable ? .blue : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            viewModel.isWatchAppInstalled
                                ? (viewModel.isWatchReachable ? uiText("Apple Watch 已連線") : uiText("Apple Watch 已配對（背景待命）"))
                                : uiText("已配對 Apple Watch（請在 Watch App 安裝手錶版）")
                        )
                        .font(.footnote.weight(.semibold))
                        Text(
                            viewModel.isWatchAppInstalled
                                ? uiText("支援手錶獨立錄音自動回傳 iPhone／Mac，以及腕上遙控 iPhone 錄音。")
                                : uiText("安裝後即可直接用 Apple Watch 錄音並自動同步至 Mac 與 Notion。")
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if viewModel.receivedWatchRecordingCount > 0 {
                        Text(uiText("已收 {0}", viewModel.receivedWatchRecordingCount))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.14), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                }
            }
        }
        if !viewModel.isAIConfigured {
            Section {
                HStack {
                    Label(uiText("如需逐字稿，請前往「設定 → AI 與模型」。"), systemImage: "key.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button(uiText("前往設定")) {
                        selectedTab = 2
                    }
                    .font(.caption.weight(.semibold))
                }
            }
        }
        if let recent = viewModel.recentRecordingForSpeakerLabeling {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "person.wave.2.fill")
                            .font(.title3)
                            .foregroundStyle(.indigo)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                viewModel.awaitingSpeakersFileNames.contains(recent.fileName)
                                    ? uiText("請標記發言人姓名以產出會議筆記")
                                    : uiText("剛完成錄音：可聽聲音標記發言人名字")
                            )
                            .font(.footnote.weight(.semibold))
                            Text(uiText("{0} — 標記一次後，系統會記住聲紋，未來自動知道誰是誰。", recent.fileName))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Button {
                            viewModel.recentRecordingForSpeakerLabeling = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        speakerLabelingItem = recent
                    } label: {
                        Label(uiText("聽聲音標記發言人姓名"), systemImage: "person.badge.plus")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                    .controlSize(.small)
                }
                .padding(.vertical, 2)
            }
        }
        if let status = viewModel.statusMessage {
            Section {
                Label(interfaceNotice(status), systemImage: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.green)
            }
        }
        if let error = viewModel.errorMessage {
            Section {
                Label(interfaceNotice(error), systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private func recordingRow(_ item: RecordingItem) -> some View {
        let isExpanded = expandedRecordingID == item.id
        let isCurrentAudio = player.loadedURL?.standardizedFileURL == item.fileURL.standardizedFileURL
        let workflowResult = viewModel.workflowResultsByFilePath[item.filePath]
        let deliveryReport = viewModel.deliveryReportsByFileName[item.fileName] ?? workflowResult?.deliveryReport
        let isProcessingThisItem = viewModel.isProcessingWorkflow && viewModel.processingRecordingID == item.id

        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if isExpanded {
                        expandedRecordingID = nil
                    } else {
                        expandedRecordingID = item.id
                        if !viewModel.isRecordingExternal {
                            player.load(url: item.fileURL, audioStorageManager: viewModel.audioStorageManager)
                        }
                    }
                }
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.fileName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        HStack(spacing: 6) {
                            if WatchSyncKeys.isWatchRecordingFileName(item.fileName) {
                                Label("Apple Watch", systemImage: "applewatch")
                                    .foregroundStyle(.blue)
                            } else {
                                Label(item.sourceMode.shortLabel, systemImage: item.sourceMode.systemImageName)
                            }
                            Text("·")
                            Text(item.formattedSize)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 4) {
                        Text(item.formattedDuration)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)

                        recordingBadgeView(
                            item: item,
                            report: deliveryReport,
                            isProcessing: isProcessingThisItem
                        )
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 12) {
                    Slider(
                        value: Binding(
                            get: { isCurrentAudio ? player.currentTime : 0 },
                            set: { player.seek(to: $0) }
                        ),
                        in: 0...max(1, isCurrentAudio ? player.duration : item.durationSeconds)
                    )
                    .tint(.red)

                    HStack {
                        Text(AudioPlaybackController.formatClock(isCurrentAudio ? player.currentTime : 0))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        HStack(spacing: 24) {
                            Button {
                                player.skip(by: -15)
                            } label: {
                                Image(systemName: "gobackward.15")
                                    .font(.title3)
                            }
                            .buttonStyle(.plain)

                            Button {
                                guard !viewModel.isRecordingExternal else {
                                    viewModel.statusMessage = uiText("錄音進行中無法播放舊音檔，請先停止錄音以保護錄音穩定。")
                                    return
                                }
                                player.togglePlayPause(for: item.fileURL, audioStorageManager: viewModel.audioStorageManager)
                            } label: {
                                Image(systemName: (isCurrentAudio && player.isPlaying) ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 34))
                                    .foregroundStyle(.red)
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
                        Text("-\(AudioPlaybackController.formatClock(max(0, (isCurrentAudio ? player.duration : item.durationSeconds) - (isCurrentAudio ? player.currentTime : 0))))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 8) {
                        Button {
                            speakerLabelingItem = item
                        } label: {
                            let pendingSpk = viewModel.unconfirmedSpeakerCountByFileName[item.fileName] ?? 0
                            HStack(spacing: 5) {
                                Image(systemName: "person.wave.2.fill")
                                Text(pendingSpk > 0 ? uiText("標記發言人 ({0})", pendingSpk) : uiText("標記發言人"))
                                    .font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.indigo)
                        .controlSize(.small)
                    }

                    HStack(spacing: 8) {
                        Button {
                            Task { await viewModel.processRecording(item) }
                        } label: {
                            HStack(spacing: 6) {
                                if isProcessingThisItem {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "sparkles")
                                }
                                Text(workflowResult == nil ? uiText("本機紀要") : uiText("重出紀要"))
                                    .font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.small)
                        .disabled(viewModel.isProcessingWorkflow)

                        Button {
                            emailRecapItem = item
                        } label: {
                            Label(uiText("郵件"), systemImage: "envelope.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            shareItemURL = item.fileURL
                        } label: {
                            Label(uiText("分享"), systemImage: "square.and.arrow.up")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button(role: .destructive) {
                            pendingDeleteItem = item
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .controlSize(.small)
                        .accessibilityLabel(uiText("刪除此錄音"))
                    }

                    if let workflowResult {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(uiText("會議摘要"))
                                .font(.caption.weight(.semibold))
                            Text(workflowResult.minutes.executiveSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(4)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    if let deliveryReport {
                        deliveryStatusPanel(report: deliveryReport, item: item)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func recordingBadgeView(
        item: RecordingItem,
        report: DeliveryExecutionReport?,
        isProcessing: Bool
    ) -> some View {
        if viewModel.awaitingSpeakersFileNames.contains(item.fileName) {
            Text(uiText("待標記發言人"))
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.indigo.opacity(0.18))
                .foregroundStyle(.indigo)
                .clipShape(Capsule())
        } else if isProcessing {
            Text(uiText("處理中"))
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.blue.opacity(0.16))
                .foregroundStyle(.blue)
                .clipShape(Capsule())
        } else if let report {
            Text(report.allEnabledSucceeded ? uiText("已完成傳送") : uiText("部分失敗"))
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(report.allEnabledSucceeded ? Color.green.opacity(0.16) : Color.orange.opacity(0.16))
                .foregroundStyle(report.allEnabledSucceeded ? .green : .orange)
                .clipShape(Capsule())
        } else {
            Text(item.exportStatus.isExported ? item.exportStatus.badgeText : uiText("已錄製"))
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(item.exportStatus.isExported ? Color.green.opacity(0.16) : Color.secondary.opacity(0.16))
                .foregroundStyle(item.exportStatus.isExported ? .green : .secondary)
                .clipShape(Capsule())
        }
    }

    private func deliveryStatusPanel(report: DeliveryExecutionReport, item: RecordingItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(uiText("傳送狀態"))
                    .font(.caption.weight(.semibold))
                Spacer()
                if !report.allEnabledSucceeded {
                    Button {
                        Task { await viewModel.retryDelivery(for: item) }
                    } label: {
                        Label(uiText("一鍵重送"), systemImage: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(viewModel.isProcessingWorkflow)
                }
            }

            ForEach(report.results, id: \.destination) { res in
                if res.status != .skipped {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: iconName(for: res.status))
                            .foregroundStyle(color(for: res.status))
                            .font(.caption)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(res.destination.displayName)：\(res.status.displayName)")
                                .font(.caption2.weight(.semibold))
                            Text(res.errorMessage ?? res.summary)
                                .font(.caption2)
                                .foregroundStyle(res.status == .failed ? .red : .secondary)
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func iconName(for status: DeliveryStatus) -> String {
        switch status {
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .skipped: return "minus.circle"
        case .composePrepared: return "envelope.open.fill"
        }
    }

    private func color(for status: DeliveryStatus) -> Color {
        switch status {
        case .succeeded: return .green
        case .failed: return .red
        case .skipped: return .secondary
        case .composePrepared: return .blue
        }
    }

    // MARK: - Bottom Frosted Record Tray

    private var voiceMemosBottomTray: some View {
        VStack(spacing: 10) {
            Picker(uiText("錄音音源"), selection: Binding(
                get: { viewModel.activeSourceMode },
                set: { viewModel.selectSourceMode($0) }
            )) {
                Text(uiText("外面的聲音 (麥克風)")).tag(AudioSourceMode.externalMic)
                Text(uiText("手機內部音訊 (ReplayKit)")).tag(AudioSourceMode.internalReplayKit)
            }
            .pickerStyle(.segmented)
            .disabled(viewModel.isRecordingExternal)

            HStack(spacing: 8) {
                TextField(uiText("輸入會議主題（留空自動命名）"), text: $viewModel.meetingTitle)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline)
                if !viewModel.meetingTitle.isEmpty {
                    Button {
                        viewModel.meetingTitle = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if viewModel.activeSourceMode == .externalMic {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(viewModel.isRecordingExternal ? formatDuration(viewModel.elapsedSeconds) : uiText("準備錄音"))
                            .font(.title3.monospacedDigit().weight(.semibold))
                            .foregroundStyle(viewModel.isRecordingExternal ? .red : .primary)
                        ProgressView(value: Double(viewModel.audioLevel), total: 1.0)
                            .tint(.red)
                    }

                    voiceMemosRecordButton
                }
            } else {
                HStack(spacing: 14) {
                    #if canImport(UIKit)
                    ReplayKitBroadcastPicker(includeMicrophone: viewModel.includeMicInReplayKit)
                        .frame(width: 56, height: 56)
                        .background(Color.red.opacity(0.14))
                        .clipShape(Circle())
                    #endif

                    VStack(alignment: .leading, spacing: 3) {
                        Text(viewModel.isBroadcastingInternal ? uiText("系統廣播錄音中") : uiText("點擊左側按鈕啟動 ReplayKit 內錄"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(viewModel.isBroadcastingInternal ? .red : .primary)
                        Text(uiText("選取 MeetingRecorderBroadcastExtension 擷取手機內部音訊"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private var voiceMemosRecordButton: some View {
        Button {
            if viewModel.isRecordingExternal {
                viewModel.stopExternalRecording()
            } else {
                Task { await viewModel.startExternalRecording() }
            }
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(Color.primary.opacity(0.8), lineWidth: 3)
                    .frame(width: 60, height: 60)
                RoundedRectangle(cornerRadius: viewModel.isRecordingExternal ? 7 : 24, style: .continuous)
                    .fill(Color.red)
                    .frame(width: viewModel.isRecordingExternal ? 24 : 48, height: viewModel.isRecordingExternal ? 24 : 48)
                    .animation(.spring(response: 0.24, dampingFraction: 0.78), value: viewModel.isRecordingExternal)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(viewModel.isRecordingExternal ? uiText("停止錄音") : uiText("開始錄音"))
    }

    // MARK: - Tab 2: Dedicated Recording Studio

    private var studioTab: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 16) {
                        HStack {
                            Label(viewModel.activeSourceMode.shortLabel, systemImage: viewModel.activeSourceMode.systemImageName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(viewModel.activeSourceMode.sourceTag.uppercased())
                                .font(.caption2.monospaced().weight(.bold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.red.opacity(0.14))
                                .foregroundStyle(.red)
                                .clipShape(Capsule())
                        }

                        Text(formatDuration(viewModel.elapsedSeconds))
                            .font(.system(size: 48, weight: .semibold, design: .monospaced))
                            .foregroundStyle(viewModel.isRecordingExternal ? .red : .primary)
                            .monospacedDigit()

                        ProgressView(value: Double(viewModel.audioLevel), total: 1.0)
                            .tint(.red)

                        HStack(spacing: 6) {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                            Text(uiText("原生背景音訊模式 · 鎖屏與長會議持續錄音不中斷"))
                                .font(.caption2.weight(.medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.green.opacity(0.12))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())

                        if viewModel.activeSourceMode == .externalMic {
                            voiceMemosRecordButton
                        } else {
                            VStack(spacing: 8) {
                                #if canImport(UIKit)
                                ReplayKitBroadcastPicker(includeMicrophone: viewModel.includeMicInReplayKit)
                                    .frame(width: 66, height: 66)
                                    .background(Color.red.opacity(0.14))
                                    .clipShape(Circle())
                                #endif
                                Text(uiText("點擊啟動 ReplayKit 系統廣播錄音"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 12)
                }

                Section(uiText("錄音音源與會議資訊")) {
                    Picker(uiText("錄音音源"), selection: Binding(
                        get: { viewModel.activeSourceMode },
                        set: { viewModel.selectSourceMode($0) }
                    )) {
                        Text(uiText("外面的聲音 (麥克風)")).tag(AudioSourceMode.externalMic)
                        Text(uiText("手機內部音訊 (ReplayKit)")).tag(AudioSourceMode.internalReplayKit)
                    }
                    .disabled(viewModel.isRecordingExternal)

                    TextField(uiText("會議主題（留空自動命名）"), text: $viewModel.meetingTitle)

                    TextField(uiText("與會者名單（選填，例如 小林、小陳、小李）"), text: $viewModel.meetingAttendeesInput)

                    Picker(uiText("會議軟體"), selection: $viewModel.selectedMeetingApp) {
                        ForEach(SupportedMeetingApp.allCases) { app in
                            Text(app.localizedLabel).tag(app)
                        }
                    }
                }

                Section(uiText("儲存目的地與日期歸檔預覽")) {
                    LabeledContent(uiText("儲存位置"), value: viewModel.storageConfig.interfaceName)
                    LabeledContent(uiText("香港時間"), value: viewModel.archiveDateTimeDisplay)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(uiText("目標路徑預覽"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(viewModel.archivePreviewPath)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(uiText("錄音工作台"))
        }
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

private struct ShareableURLWrapper: Identifiable {
    let id = UUID()
    let url: URL
}

private struct MailComposeWrapper: Identifiable {
    let id = UUID()
    let payload: MailComposePayload
}

// MARK: - Post-Recording Speaker Voice Labeling Sheet (iPhone)

public struct IOSSpeakerLabelingSheet: View {
    let item: RecordingItem
    @ObservedObject var viewModel: RecorderViewModel
    @ObservedObject var player: AudioPlaybackController
    @Environment(\.dismiss) private var dismiss

    @State private var isLoading: Bool = true
    @State private var response: RecordingSpeakersResponse?
    @State private var nameInputs: [String: String] = [:]
    @State private var extraAttendeesText: String = ""
    @State private var feedbackMessage: String?
    @State private var isSubmitting: Bool = false
    @State private var pollTask: Task<Void, Never>?

    public var body: some View {
        NavigationStack {
            Group {
                if isLoading && response == nil {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text(uiText("正在讀取此錄音的發言人聲音片段…"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let resp = response, resp.status == "ready", !resp.speakers.isEmpty {
                    speakerListForm(resp)
                } else {
                    pendingOrEmptyView
                }
            }
            .navigationTitle(uiText("標記發言人聲音"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(uiText("關閉")) {
                        player.stop()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await loadSpeakers(showSpinner: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoading || isSubmitting)
                }
            }
            .task {
                await loadSpeakers(showSpinner: true)
            }
            .onDisappear {
                pollTask?.cancel()
                pollTask = nil
                if player.activeClipID != nil {
                    player.stop()
                }
            }
        }
    }

    private func speakerListForm(_ resp: RecordingSpeakersResponse) -> some View {
        let quickNames = mergedKnownSpeakers(from: resp)
        return Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.fileName)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(2)
                    Text(uiText("點擊每位發言人的「試聽」確認是誰，再輸入或點選姓名。系統會自動學習聲紋，並以真實姓名重新整理會議筆記（同步更新 Obsidian 與 Notion）。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let feedback = feedbackMessage {
                Section {
                    Label(feedback, systemImage: interfaceIndicatesFailure(feedback) || feedback.contains("⚠️") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(interfaceIndicatesFailure(feedback) || feedback.contains("⚠️") ? .orange : .green)
                }
            }

            ForEach(resp.speakers) { speaker in
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(speaker.displayLabel, systemImage: speaker.needsLabel ? "person.fill.questionmark" : "person.crop.circle.badge.checkmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(speaker.needsLabel ? .indigo : .green)
                            Spacer()
                            Text(uiText("{0} 段 · 約 {1} 秒", speaker.turnCount, Int(speaker.totalDurationSeconds.rounded())))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        ForEach(speaker.sampleClips) { clip in
                            let clipKey = "\(speaker.speakerId)_\(clip.id)"
                            let isThisClipPlaying = player.isPlaying && player.activeClipID == clipKey
                            HStack(alignment: .top, spacing: 10) {
                                Button {
                                    player.toggleClip(
                                        url: item.fileURL,
                                        start: clip.startSec,
                                        end: clip.endSec,
                                        clipID: clipKey,
                                        audioStorageManager: viewModel.audioStorageManager
                                    )
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: isThisClipPlaying ? "stop.circle.fill" : "play.circle.fill")
                                            .font(.title3)
                                        Text(isThisClipPlaying ? uiText("停止") : uiText("試聽"))
                                            .font(.caption.weight(.semibold))
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(isThisClipPlaying ? Color.red.opacity(0.16) : Color.indigo.opacity(0.14), in: Capsule())
                                    .foregroundStyle(isThisClipPlaying ? .red : .indigo)
                                }
                                .buttonStyle(.plain)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("[\(clip.startTimestamp)]")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Text(clip.sampleText)
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                        .lineLimit(3)
                                }
                            }
                            .padding(.vertical, 2)
                        }

                        TextField(
                            uiText("輸入這位發言人的名字（例如 小林、小陳）"),
                            text: Binding(
                                get: { nameInputs[speaker.speakerId] ?? "" },
                                set: { nameInputs[speaker.speakerId] = $0 }
                            )
                        )
                        .textFieldStyle(.roundedBorder)

                        if !quickNames.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(quickNames, id: \.self) { person in
                                        let isPicked = (nameInputs[speaker.speakerId] ?? "").caseInsensitiveCompare(person) == .orderedSame
                                        Button {
                                            nameInputs[speaker.speakerId] = person
                                        } label: {
                                            Text(person)
                                                .font(.caption.weight(isPicked ? .semibold : .regular))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(isPicked ? Color.indigo : Color.secondary.opacity(0.14), in: Capsule())
                                                .foregroundStyle(isPicked ? .white : .primary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Section(uiText("補充與會者（選填）")) {
                TextField(uiText("其他旁聽或未發言同事（逗號分隔）"), text: $extraAttendeesText)
            }

            Section {
                Button {
                    Task { await submitLabels(skipUnfilled: false) }
                } label: {
                    HStack(spacing: 8) {
                        if isSubmitting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.seal.fill")
                        }
                        Text(resp.awaitingSpeakers ? uiText("確認名單、記憶聲紋並產出筆記") : uiText("儲存聲紋並更新會議筆記"))
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
                .disabled(isSubmitting)

                if resp.awaitingSpeakers {
                    Button {
                        Task { await submitLabels(skipUnfilled: true) }
                    } label: {
                        Text(uiText("暫時略過標記，立即產出會議筆記"))
                            .font(.footnote)
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(isSubmitting)
                }
            }
        }
    }

    private var pendingOrEmptyView: some View {
        VStack(spacing: 16) {
            if response?.status == "processing" {
                ProgressView()
                    .controlSize(.large)
                Text(uiText("Mac 正在區分不同發言人的聲音…"))
                    .font(.headline)
                Text(uiText("完成語音轉錄後（通常約 15–40 秒），這裡會自動出現每位發言人的試聽片段，無需重新整理。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            } else {
                Image(systemName: "person.wave.2")
                    .font(.system(size: 42))
                    .foregroundStyle(.indigo)
                Text(response?.message ?? uiText("尚未取得此錄音的發言人片段"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Text(uiText("請先點選「本機紀要」完成語音轉錄，即可在此逐一聽聲音標記發言人姓名。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func mergedKnownSpeakers(from resp: RecordingSpeakersResponse) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for name in resp.knownSpeakers + viewModel.knownSpeakerNames + viewModel.parsedAttendeesInput {
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            if seen.insert(clean.lowercased()).inserted {
                result.append(clean)
            }
        }
        return result
    }

    private func loadSpeakers(showSpinner: Bool) async {
        if showSpinner { isLoading = true }
        let fetched = await viewModel.fetchSpeakers(for: item)
        isLoading = false
        response = fetched

        if let fetched, fetched.status == "ready" {
            for spk in fetched.speakers {
                if nameInputs[spk.speakerId] == nil {
                    nameInputs[spk.speakerId] = spk.suggestedName
                }
            }
            pollTask?.cancel()
            pollTask = nil
        } else if fetched?.status == "processing" {
            startAutoPollIfNeeded()
        }
    }

    private func startAutoPollIfNeeded() {
        guard pollTask == nil else { return }
        pollTask = Task {
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { return }
                await loadSpeakers(showSpinner: false)
                if response?.status == "ready" {
                    return
                }
            }
        }
    }

    private func submitLabels(skipUnfilled: Bool) async {
        isSubmitting = true
        feedbackMessage = nil
        player.stop()

        var map: [String: String] = [:]
        if !skipUnfilled, let speakers = response?.speakers {
            for spk in speakers {
                let typed = (nameInputs[spk.speakerId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !typed.isEmpty {
                    map[spk.speakerId] = typed
                    if spk.displayLabel != spk.speakerId {
                        map[spk.displayLabel] = typed
                    }
                }
            }
        }

        let extraAttendees = extraAttendeesText
            .components(separatedBy: CharacterSet(charactersIn: ",，、\n;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let outcome = await viewModel.applySpeakerLabels(
            for: item,
            speakerMap: map,
            attendees: extraAttendees
        )
        isSubmitting = false
        feedbackMessage = outcome.message
        if outcome.ok {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            dismiss()
        }
    }
}

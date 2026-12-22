import MacRecorderCore
import MeetingRecorderCore
import SwiftUI

struct LiveLanguagePicker: View {
    @ObservedObject var viewModel: RecorderViewModel

    var body: some View {
        Picker(uiText("即時雙語紀要"), selection: $viewModel.liveLanguage) {
            Text(uiText("關閉")).tag("off")
            Text(uiText("粵語發言")).tag("zh-HK")
            Text(uiText("英語發言")).tag("en-US")
            if LiveMinutesDraft.supportsMandarin { Text(uiText("普通話發言")).tag("zh-CN") }
        }
        .disabled(viewModel.isRecording || viewModel.isStartingRecording || viewModel.isFinalizingRecording)
        .help(uiText("選擇主要發言語言。需有對應的本機語音辨識資源（macOS 26 以上提供本機摘要與翻譯）。"))
    }
}

struct LiveMinutesWorkspace: View {
    @ObservedObject var viewModel: RecorderViewModel
    @ObservedObject var draft: LiveMinutesDraft
    let studio: () -> Void
    let openFinal: (ArchivedRecordingItem) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if viewModel.isRecording {
                    TextField(uiText("會議主題"), text: $viewModel.meetingTitle)
                        .textFieldStyle(.roundedBorder)
                    Text(viewModel.formattedElapsed).monospacedDigit()
                    Button { viewModel.toggleRecording() } label: {
                        Label(uiText("停止"), systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent).tint(.red)
                } else {
                    Text(draft.title).font(.headline).lineLimit(1)
                    Spacer()
                    if let item = viewModel.recordings.first(where: { draft.matches($0.fileURL) }),
                       item.localMinutesMarkdownURL != nil {
                        Button(uiText("查看正式紀要")) { openFinal(item) }.buttonStyle(.borderedProminent)
                    }
                }
                Button(viewModel.isRecording ? uiText("錄音設定") : uiText("錄音工作台"), action: studio)
            }
            .padding()
            Divider()
            ScrollView { LiveMinutesCard(draft: draft).padding(20) }
            if let error = viewModel.errorMessage {
                Text(error).foregroundStyle(.red).font(.caption).padding(.horizontal)
            }
            if viewModel.isFinalizingRecording {
                Text(uiText("正在儲存完整錄音…")).foregroundStyle(.secondary).font(.caption).padding(8)
            } else if let item = viewModel.recordings.first(where: { draft.matches($0.fileURL) }),
                      item.localMinutesMarkdownURL == nil {
                if item.notionSyncStatus == "minutes_pending" {
                    Text(uiText("正式紀要尚未完成，可在錄音庫使用已儲存的逐字稿重試。")).font(.caption).padding(8)
                } else if viewModel.isBusy(item) {
                    Text(uiText("正式紀要正在背景整理，可先閱讀雙語初稿。")).font(.caption).padding(8)
                }
            }
        }
    }
}

struct LiveMinutesCard: View {
    @ObservedObject var draft: LiveMinutesDraft
    @State private var filter: LiveNote.Kind?
    @State private var expanded = Set<Double>()
    private let accent = Color(nsColor: .systemTeal)

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(draft.stopped ? uiText("中英雙語紀要 · 初稿") : uiText("即時雙語紀要"), systemImage: "text.bubble")
                    .font(.title2.bold())
                Spacer()
                if let last = draft.sections.last(where: { !$0.notes.isEmpty }) {
                    let t = Int(last.end)
                    let clock = String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
                    Text(uiText("最近更新至 {0}", clock))
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(uiText("初稿僅在本機暫存。點選時間可核對原文，請留意會議後段的修訂。"))
                .font(.caption).foregroundStyle(.secondary)
            if let issue = draft.issue { warning(issue) }
            if draft.hasGaps { warning(uiText("部分片段辨識不完整，請核對下方標記的時間。")) }
            if draft.literalCount > 0 { warning(uiText("有 {0} 段僅保留原文或直譯，請核對是否有待辦及決定。", draft.literalCount)) }
            if draft.untranslated { warning(uiText("部分內容暫時只有原文，請檢查本機翻譯語言。")) }
            Picker(uiText("檢視"), selection: $filter) {
                Text(uiText("全部")).tag(nil as LiveNote.Kind?)
                ForEach([LiveNote.Kind.highlight, .decision, .action], id: \.self) { kind in
                    let count = draft.sections.reduce(0) { $0 + $1.notes.filter { $0.kind == kind }.count }
                    Text("\(uiText(kind.shortTitle)) \(count)").tag(Optional(kind))
                }
            }.pickerStyle(.segmented).labelsHidden()

            if filter == nil {
                if !draft.partial.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(uiText("正在辨識 · 未定稿"), systemImage: "waveform").font(.caption.bold())
                        Text(draft.partial).textSelection(.enabled)
                        if let caption = draft.caption {
                            Text(caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                }
                if draft.pending > 0 || (draft.stopped && !draft.drained) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(draft.pending > 0 ? uiText("正在整理 {0} 段內容", draft.pending) : uiText("正在核對最後一段語音"))
                    }.font(.caption).foregroundStyle(.secondary)
                }
                if draft.sections.isEmpty && draft.partial.isEmpty && draft.issue == nil {
                    Text(draft.drained ? uiText("未辨識到清晰發言，請核對錄音。") : uiText("正在等候發言，辨識後會在此顯示中英文內容。"))
                        .foregroundStyle(.secondary)
                }
                ForEach(draft.sections.suffix(draft.pending).reversed()) { section in
                    if !section.source.isEmpty {
                        Text("\(section.time)　\(section.source)").foregroundStyle(.secondary).textSelection(.enabled)
                        if let caption = section.pendingCaption { Text(caption).foregroundStyle(.secondary) }
                    }
                }
                ForEach(draft.sections.filter(\.incomplete)) { section in
                    warning(uiText("{0}　此段可能有遺漏。", section.time))
                }
            }
            ForEach([LiveNote.Kind.action, .decision, .highlight, .excerpt], id: \.self) { kind in
                if (filter == nil || filter == kind) && (kind != .excerpt || draft.literalCount > 0) { group(kind) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func group(_ kind: LiveNote.Kind) -> some View {
        let rows = draft.sections.reversed().filter { section in section.notes.contains { $0.kind == kind } }
        LazyVStack(alignment: .leading, spacing: 9) {
            Label(kind.rawValue, systemImage: kind == .action ? "checklist" : kind == .decision ? "checkmark.seal" : "list.bullet")
                .font(.headline)
            if rows.isEmpty { Text(uiText("暫未整理出相關內容")).font(.callout).foregroundStyle(.secondary) }
            ForEach(rows) { section in
                ForEach(Array(section.notes.enumerated()), id: \.offset) { _, note in
                    if note.kind == kind {
                        HStack(alignment: .top, spacing: 12) {
                            Button {
                                if !expanded.insert(section.id).inserted { expanded.remove(section.id) }
                            } label: {
                                Label(section.time, systemImage: expanded.contains(section.id) ? "chevron.down" : "chevron.right")
                                    .font(.caption.monospacedDigit())
                            }
                            .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                            .help(uiText("展開或收起此段辨識原文"))
                            VStack(alignment: .leading, spacing: 4) {
                                if !note.chinese.isEmpty { Text(note.chinese) }
                                if !note.english.isEmpty { Text(note.english).foregroundStyle(.secondary) }
                                if expanded.contains(section.id) {
                                    Text(uiText("辨識原文　{0}", section.source)).font(.callout)
                                        .padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                                }
                            }.lineSpacing(2).textSelection(.enabled)
                        }
                    }
                }
                Divider()
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
    }
}

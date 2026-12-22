#if os(macOS) || os(iOS)
import MeetingRecorderCore
import SwiftUI

@MainActor
public final class AISettingsDraft: ObservableObject {
    struct Route {
        var key = ""
        var options = ModelChoices()
        var saved = false
        var loading = false
        var loaded = false
        var problem: String?
        var revision = UUID()
    }

    @Published var config = AIConfiguration()
    @Published private var routes: [AIKeySlot: Route] = [:]
    @Published public private(set) var dirty = false
    @Published var message: String?
    @Published public private(set) var failure: String?
    private var tasks: [AIKeySlot: Task<Void, Never>] = [:]
    private var keychain: (any KeychainStoring)?
    private var store: AIConfigurationStore?
    private var catalog: ModelCatalog
    private var savedConfig = AIConfiguration()

    public init(catalog: ModelCatalog = ModelCatalog()) { self.catalog = catalog }

    public func prepare(store: AIConfigurationStore, keychain: any KeychainStoring) {
        guard self.store == nil else { return }
        self.store = store
        self.keychain = keychain
        reset()
    }

    public func reset() {
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        config = store?.load() ?? AIConfiguration()
        savedConfig = config
        dirty = false
        message = nil
        failure = nil
        routes = [:]
        for slot in AIKeySlot.allCases {
            var route = Route()
            if let keychain, let accounts = try? keychain.allStoredAccounts(), accounts.contains(slot.account) {
                route.saved = true
                if slot.address(config).0 != .appleSpeech {
                    do { _ = try ProviderCredential.read(slot, config: config, from: keychain) }
                    catch { route.problem = uiText("請為目前的服務重新輸入金鑰，舊金鑰不會自動傳送。") }
                }
            }
            routes[slot] = route
        }
    }

    func route(_ slot: AIKeySlot) -> Route { routes[slot] ?? Route() }
    func service(_ slot: AIKeySlot) -> AIService {
        let (kind, base) = slot.address(config)
        return AIService.resolve(kind, base: base)
    }
    func changed() {
        message = nil
        failure = nil
        dirty = true
    }

    func setMode(_ mode: AIKeyConfigurationMode) {
        guard config.mode != mode else { return }
        changed()
        config.mode = mode
        for slot in AIKeySlot.allCases where !AIKeySlot.active(config).contains(slot) {
            restore(slot)
        }
        if mode == .singleKey && !service(.primary).supportsTranscription {
            choose(.gemini, for: .primary)
            message = uiText("已切換至支援語音的服務。請確認服務商後輸入金鑰。")
        }
    }

    private func restore(_ slot: AIKeySlot) {
        tasks[slot]?.cancel()
        routes[slot] = Route(saved: (try? keychain?.allStoredAccounts().contains(slot.account)) == true)
        let (kind, base) = slot.address(savedConfig)
        switch slot {
        case .primary:
            config.primaryProvider = kind
            config.primaryBaseURL = base
            config.primaryTranscriptionModel = savedConfig.primaryTranscriptionModel
            config.primarySummarizationModel = savedConfig.primarySummarizationModel
        case .speech:
            config.transcriptionProvider = kind
            config.transcriptionBaseURL = base
            config.transcriptionModel = savedConfig.transcriptionModel
        case .minutes:
            config.summarizationProvider = kind
            config.summarizationBaseURL = base
            config.summarizationModel = savedConfig.summarizationModel
        }
    }

    func choose(_ provider: AIService, for slot: AIKeySlot, customURL: String = "") {
        changed()
        tasks[slot]?.cancel()
        if slot == .primary && config.mode == .singleKey && !provider.supportsTranscription {
            config.mode = .appleSpeechPlusKey
            message = uiText("這項服務只負責紀要。已切換為 Apple 語音轉錄。")
        }
        let base = provider == .custom ? customURL : provider.base
        let match = slot.address(savedConfig) == (provider.kind, base)
        if match { restore(slot); return }
        routes[slot] = Route()
        switch slot {
        case .primary:
            config.primaryProvider = provider.kind
            config.primaryBaseURL = base
            config.primaryTranscriptionModel = ""
            config.primarySummarizationModel = ""
        case .speech:
            config.transcriptionProvider = provider.kind
            config.transcriptionBaseURL = base
            config.transcriptionModel = provider == .apple ? "apple-speech" : ""
        case .minutes:
            config.summarizationProvider = provider.kind
            config.summarizationBaseURL = base
            config.summarizationModel = ""
        }
    }

    func enter(_ key: String, for slot: AIKeySlot) {
        changed()
        tasks[slot]?.cancel()
        routes[slot] = Route(key: key, saved: route(slot).saved)
        if key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if route(slot).saved { restore(slot) }
            return
        }
        refresh(slot, delay: true)
    }

    func refresh(_ slot: AIKeySlot, delay: Bool = false) {
        tasks[slot]?.cancel()
        var next = route(slot)
        failure = nil
        message = nil
        next.revision = UUID()
        next.loading = true
        next.loaded = false
        next.problem = nil
        next.options = ModelChoices()
        routes[slot] = next
        let revision = next.revision
        tasks[slot] = Task { [weak self] in
            if delay { try? await Task.sleep(for: .milliseconds(800)) }
            guard let self, !Task.isCancelled, self.route(slot).revision == revision,
                  let keychain = self.keychain else { return }
            do {
                let input = self.route(slot).key.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = input.isEmpty ? try ProviderCredential.read(slot, config: self.config, from: keychain) ?? "" : input
                let options = try await self.catalog.list(service: self.service(slot), customURL: slot.address(self.config).1, key: key)
                guard !Task.isCancelled, self.route(slot).revision == revision else { return }
                self.routes[slot]?.options = options
                self.routes[slot]?.loaded = true
                self.routes[slot]?.loading = false
                for speech in [true, false] where self.needs(slot, speech: speech) {
                    let ids = speech ? options.transcription : options.minutes
                    let current = self.selection(slot, speech: speech)
                    if !ids.contains(current) {
                        self.select(ids.count == 1 ? ids[0] : "", slot: slot, speech: speech)
                    }
                }
            } catch {
                guard !Task.isCancelled, self.route(slot).revision == revision else { return }
                self.routes[slot]?.loading = false
                self.routes[slot]?.problem = (error as? AppStoreError)?.localizedDescription ?? uiText("無法取得模型，請重新整理。")
            }
        }
    }

    func needs(_ slot: AIKeySlot, speech: Bool) -> Bool {
        speech ? slot == .speech || (slot == .primary && config.mode == .singleKey) : slot != .speech
    }
    func selection(_ slot: AIKeySlot, speech: Bool) -> String {
        if speech { return slot == .primary ? config.primaryTranscriptionModel : config.transcriptionModel }
        return slot == .primary ? config.primarySummarizationModel : config.summarizationModel
    }
    func select(_ id: String, slot: AIKeySlot, speech: Bool) {
        changed()
        if speech {
            if slot == .primary { config.primaryTranscriptionModel = id }
            else { config.transcriptionModel = id }
        } else {
            if slot == .primary { config.primarySummarizationModel = id }
            else { config.summarizationModel = id }
        }
    }

    @discardableResult
    public func save() -> Bool {
        guard let store, let keychain else { return false }
        do {
            var inputs: [AIKeySlot: String] = [:]
            for slot in AIKeySlot.active(config) {
                let state = route(slot)
                guard !state.loading else { throw AppStoreError.invalidInput(uiText("正在取得模型清單，請稍候。")) }
                let key = state.key.trimmingCharacters(in: .whitespacesAndNewlines)
                let newRole = slot == .primary && config.mode == .singleKey && savedConfig.mode != .singleKey
                if !key.isEmpty || !state.saved || state.loaded || state.problem != nil || newRole {

                    guard state.loaded else { throw AppStoreError.invalidInput(uiText("請先取得模型清單，再儲存設定。")) }
                    for speech in [true, false] where needs(slot, speech: speech) {
                        let ids = speech ? state.options.transcription : state.options.minutes
                        guard ids.contains(selection(slot, speech: speech)) else {
                            throw AppStoreError.invalidInput(speech ? uiText("請選擇逐字稿模型，或改用 Apple 轉錄。") : uiText("請選擇紀要模型。"))
                        }
                    }
                }
                inputs[slot] = key
            }
            try store.commit(config, drafts: inputs, to: keychain)
            let previous = routes
            reset()
            for slot in AIKeySlot.active(config) where previous[slot]?.loaded == true {
                routes[slot]?.loaded = true
                routes[slot]?.options = previous[slot]?.options ?? ModelChoices()
            }
            message = uiText("已儲存設定，金鑰只保存在這台裝置的鑰匙圈。")
            return true
        } catch {
            failure = error.localizedDescription
            return false
        }
    }

    func forget(_ slot: AIKeySlot) {
        do {
            try keychain?.deleteSecret(for: slot.account)
            tasks[slot]?.cancel()
            routes[slot] = Route()
            failure = nil
            message = uiText("已移除此裝置上的金鑰。")
        } catch { failure = uiText("無法移除金鑰，請稍後重試。") }
    }
}

public struct AISettingsPanel: View {
    @ObservedObject var draft: AISettingsDraft
    @Binding var automatic: Bool
    let onUpdate: () -> Void
    @State private var replacing: Set<AIKeySlot> = []
    @State private var removing: AIKeySlot?
    @State private var choosing: Selection?
    @State private var search = ""
    struct Selection: Identifiable {
        let id = UUID()
        let slot: AIKeySlot
        let speech: Bool
        let options: [String]
        let revision: UUID
    }

    public init(draft: AISettingsDraft, automatic: Binding<Bool>, onUpdate: @escaping () -> Void) {
        self.draft = draft
        self._automatic = automatic
        self.onUpdate = onUpdate
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(uiText("逐字稿與紀要"), systemImage: "waveform.and.mic").font(.headline)
            Picker(uiText("處理方式"), selection: Binding(get: { draft.config.mode }, set: { draft.setMode($0) })) {
                ForEach(AIKeyConfigurationMode.allCases) { mode in Text(mode.displayName).tag(mode) }
            }.pickerStyle(.menu)
            Text(draft.config.mode.summaryDescription).font(.callout).foregroundStyle(.secondary)
            if draft.config.mode == .separateKeys {
                provider(.speech, label: uiText("逐字稿"))
                provider(.minutes, label: uiText("會議紀要"))
            } else {
                provider(.primary, label: draft.config.mode == .singleKey ? uiText("語音與紀要") : uiText("會議紀要"))
            }
            DisclosureGroup(uiText("語言及輸出")) {
                VStack(alignment: .leading, spacing: 12) {
                    Picker(uiText("語音語言"), selection: Binding(get: { draft.config.preferredLanguage }, set: { draft.changed(); draft.config.preferredLanguage = $0 })) {
                        Text(uiText("自動偵測")).tag("auto")
                        Text(uiText("粵語（香港）")).tag("zh-HK")
                        Text(uiText("國語（台灣）")).tag("zh-TW")
                        Text(uiText("英語")).tag("en-US")
                    }.pickerStyle(.menu)
                    Toggle(uiText("以書面繁體中文整理"), isOn: Binding(get: { draft.config.forceWrittenTraditionalChinese }, set: { draft.changed(); draft.config.forceWrittenTraditionalChinese = $0 }))
                }.padding(.top, 8)
            }
            HStack {
                Button(uiText("儲存 AI 設定")) { if draft.save() { replacing.removeAll(); onUpdate() } }
                    .buttonStyle(.borderedProminent)
                if draft.dirty { Button(uiText("取消變更")) { replacing.removeAll(); draft.reset() }.buttonStyle(.bordered) }
            }
            if let message = draft.message { Label(interfaceNotice(message), systemImage: draft.dirty ? "info.circle" : "checkmark.circle").foregroundStyle(draft.dirty ? Color.secondary : Color.green).font(.callout) }
            if let error = draft.failure { Text(interfaceNotice(error)).foregroundStyle(.red).font(.callout) }
            Divider()
            Toggle(uiText("錄音結束後自動處理及傳送"), isOn: $automatic)
            Text(uiText("此開關立即生效。啟用後會按已儲存的設定傳送音訊或逐字稿，並送往已開啟的分享平台。服務商可能收費。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .tint(Color(red: 0.03, green: 0.48, blue: 0.45))
        .confirmationDialog(uiText("移除這台裝置上已儲存的金鑰？"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible) {
            if let slot = removing {
                Button(uiText("移除金鑰"), role: .destructive) { draft.forget(slot); onUpdate() }
            }
        }
        .sheet(item: $choosing) { choice in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(choice.speech ? uiText("逐字稿模型") : uiText("紀要模型")).font(.headline)
                    Spacer()
                    Button(uiText("關閉")) { choosing = nil }
                }
                if choice.options.count > 8 {
                    TextField(uiText("搜尋模型"), text: $search).textFieldStyle(.roundedBorder)
                }
                let matches = choice.options.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
                List(matches, id: \.self) { id in
                    Button {
                        if choice.revision == draft.route(choice.slot).revision {
                            draft.select(id, slot: choice.slot, speech: choice.speech)
                        }
                        choosing = nil
                    } label: {
                        HStack {
                            Text(verbatim: id)
                            Spacer()
                            if draft.selection(choice.slot, speech: choice.speech) == id { Image(systemName: "checkmark") }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.overlay { if matches.isEmpty { Text(uiText("找不到符合的模型")).foregroundStyle(.secondary) } }
            }.padding()
            #if os(macOS)
            .frame(width: 480, height: 420)
            #endif
        }
    }

    private func provider(_ slot: AIKeySlot, label: String) -> some View {
        let service = draft.service(slot)
        let state = draft.route(slot)
        return GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Picker(label, selection: Binding(get: { service }, set: { draft.choose($0, for: slot) })) {
                    ForEach(AIService.allCases.filter { option in
                        if slot == .speech { return option.supportsTranscription }
                        return option != .apple
                    }) { option in
                        Text(uiText(option.rawValue) + (slot == .primary && !option.supportsTranscription ? uiText(" · 搭配 Apple 轉錄") : "")).tag(option)
                    }
                }.pickerStyle(.menu)
                if service != .apple {
                    if service == .custom {
                        TextField("https://…/v1", text: Binding(get: { slot.address(draft.config).1 },
                            set: { draft.choose(.custom, for: slot, customURL: $0) }))
                            .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                        Text(uiText("請只填入信任的伺服器。網址改動後須重新輸入金鑰。")).font(.caption).foregroundStyle(.orange)
                    }
                    if state.saved && !replacing.contains(slot) && state.key.isEmpty && state.problem == nil {
                        HStack {
                            Label(uiText("已儲存金鑰"), systemImage: "lock.fill").foregroundStyle(.secondary)
                            Spacer()
                            Button(uiText("更換金鑰")) { replacing.insert(slot) }.buttonStyle(.borderless)
                        }
                    } else {
                        Text(uiText("輸入金鑰後只向下列網址查詢模型，不會上傳錄音。")).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: slot.address(draft.config).1).font(.caption.monospaced()).foregroundStyle(.secondary)
                        SecureField(uiText("貼上 API 金鑰"), text: Binding(get: { state.key }, set: { draft.enter($0, for: slot) }))
                            .textFieldStyle(.roundedBorder).privacySensitive().autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                    HStack {
                        if state.loading {
                            ProgressView().controlSize(.small)
                            Text(uiText("正在取得模型…")).font(.caption)
                        } else {
                            Button(uiText("重新整理模型"), systemImage: "arrow.clockwise") { draft.refresh(slot) }
                                .disabled(!state.saved && state.key.isEmpty)
                        }
                        Spacer()
                        if state.saved {
                            Menu {
                                Button(uiText("移除金鑰"), role: .destructive) { removing = slot }
                            } label: { Image(systemName: "ellipsis.circle").accessibilityLabel(uiText("金鑰操作")) }
                                .fixedSize()
                        }
                    }.buttonStyle(.borderless)
                    if let problem = state.problem { Text(interfaceNotice(problem)).foregroundStyle(.red).font(.callout) }
                    if state.loaded || (state.saved && state.key.isEmpty && state.problem == nil && !state.loading) {
                        if draft.needs(slot, speech: true) { model(slot, speech: true) }
                        if draft.needs(slot, speech: false) { model(slot, speech: false) }
                        Text(state.loaded ? uiText("清單按用途篩選，實際支援及額度以供應商為準。") : uiText("顯示已儲存的設定。重新整理後可更改模型。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func model(_ slot: AIKeySlot, speech: Bool) -> some View {
        let state = draft.route(slot)
        let ids = speech ? state.options.transcription : state.options.minutes
        let selected = draft.selection(slot, speech: speech)
        return VStack(alignment: .leading, spacing: 4) {
            if state.loaded && ids.isEmpty {
                Text(speech ? uiText("沒有可選的轉錄模型。請改用 Apple 轉錄或更換服務。") : uiText("沒有可選的文字模型，請更換服務。"))
                    .font(.callout).foregroundStyle(.orange)
            } else {
                Button {
                    search = ""
                    choosing = Selection(slot: slot, speech: speech, options: ids, revision: state.revision)
                } label: {
                    HStack {
                        Text(speech ? uiText("逐字稿模型") : uiText("紀要模型")).foregroundStyle(.primary).fixedSize()
                        Spacer()
                        Text(verbatim: selected.isEmpty ? uiText("請選擇") : selected).multilineTextAlignment(.trailing)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(ids.isEmpty)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(.background, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(.secondary.opacity(0.18)))
            }
        }
    }
}
#endif

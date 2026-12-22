import Combine
import Foundation
import Speech

/// A draft belongs to one recording, never to a meeting title. It is intentionally
/// memory-only and is not a delivery artifact, a receipt or a source for email.
@MainActor
public final class LiveMinutesDraft: ObservableObject, Identifiable {
    public struct Section: Identifiable, Sendable {
        public let id: Double
        public let end: Double
        public let source: String
        public let incomplete: Bool
        public let pendingCaption: String?
        public fileprivate(set) var notes: [LiveNote] = []
        public var time: String {
            let sec = Int(id)
            return String(format: "%02d:%02d:%02d", sec / 3600, (sec / 60) % 60, sec % 60)
        }
    }

    public static let supportsMandarin = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))?.supportsOnDeviceRecognition == true

    public let id = UUID()
    public let audio = LiveAudioFeed()
    @Published public private(set) var sections: [Section] = []
    @Published public private(set) var partial = ""
    @Published public private(set) var caption: String?
    @Published public private(set) var issue: String?
    @Published public private(set) var stopped = false
    @Published public private(set) var drained = false
    @Published public private(set) var title: String
    @Published public private(set) var archive: URL?
    private var speech: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var translator: Task<Void, Never>?
    private var captionStart: Double?
    private var lastTranslatedAt: ContinuousClock.Instant?
    @Published private var next = 0
    private var captionSource = ""
    private var renderTimedOut = false
    private var translationTimedOut = false
    private let timeout: Duration
    private let render: @Sendable (String) async -> [LiveNote]
    private let translate: @Sendable (String) async -> LiveNote

    public convenience init(title: String) {
        self.init(title: title, render: { await LiveBilingualNotes.render($0) },
                  translate: { await LiveBilingualNotes.translate($0) })
    }

    init(title: String, timeout: Duration = .seconds(10), render: @escaping @Sendable (String) async -> [LiveNote],
         translate: @escaping @Sendable (String) async -> LiveNote) {
        self.title = title
        self.timeout = timeout
        self.render = render
        self.translate = translate
    }

    public var literalCount: Int { sections.filter { $0.notes.contains { $0.kind == .excerpt } }.count }
    public var pending: Int { sections.count - next }
    public var hasGaps: Bool { sections.contains(where: \.incomplete) }
    public var untranslated: Bool { sections.contains { $0.notes.contains { !$0.isBilingual } } }

    public func start(locale: String) {
        guard speech == nil, !stopped else { return }
        let feed = audio
        speech = Task { [weak self] in
            var status = SFSpeechRecognizer.authorizationStatus()
            if status == .notDetermined {
                status = await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
                }
            }
            guard !Task.isCancelled else { return }
            guard status == .authorized else {
                feed.finish()
                self?.receive(.unavailable("請在「系統設定 → 隱私權與安全性 → 語音辨識」允許會議錄音。原錄音不受影響。"))
                return
            }
            await LiveSpeech.run(feed, locale: locale) { [weak self] event in
                await self?.receive(event)
            }
        }
    }

    /// Snapshot the current state immediately. The writer closes the feed after
    /// its last audio buffer, including the combined backend's final mix.
    public func stop(title: String) {
        self.title = title
        stopped = true
    }

    public func associate(with url: URL) { archive = url.standardizedFileURL }

    public func matches(_ url: URL) -> Bool { archive == url.standardizedFileURL }

    public func cancel() {
        audio.finish()
        speech?.cancel()
        writer?.cancel()
        translator?.cancel()
    }

    func receive(_ event: LiveSpeech.Event) {
        guard !drained else { return }
        switch event {
        case let .partial(start, text):
            guard start >= (sections.last?.end ?? 0), text != partial else { return }
            if !text.hasPrefix(captionSource) || captionStart != start {
                caption = nil
                captionSource = ""
            }
            partial = text
            captionStart = start
            if translator == nil, !translationTimedOut,
               lastTranslatedAt.map({ $0.duration(to: .now) >= .seconds(3) }) ?? true {
                lastTranslatedAt = .now
                translator = Task { [weak self, translate] in
                    let pair = await Self.withDeadline(.seconds(4)) { await translate(text) }
                    guard let self, !Task.isCancelled, self.captionStart == start else { return }
                    self.translator = nil
                    guard let pair else { self.translationTimedOut = true; return }
                    guard pair.isBilingual, self.partial.hasPrefix(text) else { return }
                    self.captionSource = text
                    self.caption = LiveBilingualNotes.hasHan(text) ? pair.english : pair.chinese
                }
            }
        case let .segment(start, end, text, incomplete):
            guard end > start, start >= (sections.last?.end ?? 0) else { return }
            let priorCaption = captionStart == start && text.hasPrefix(captionSource) ? caption : nil
            if captionStart == start {
                partial = ""
                captionStart = nil
                caption = nil
                captionSource = ""
                translator?.cancel()
                translator = nil
                lastTranslatedAt = nil
            }
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard incomplete || !clean.isEmpty else { return }
            sections.append(Section(id: start, end: end, source: clean, incomplete: incomplete, pendingCaption: priorCaption))
            drainNotes()
        case let .unavailable(reason):
            issue = reason
            drained = true
        case .drained:
            drained = true
        }
    }

    /// Single consumer per meeting. Even while generation is catching up, every
    /// unprocessed section remains readable. Backlog uses direct local translation.
    private func drainNotes() {
        guard writer == nil else { return }
        writer = Task { [weak self] in
            while let self, self.next < self.sections.count, !Task.isCancelled {
                let index = self.next
                let source = self.sections[index].source
                if !source.isEmpty {
                    var notes: [LiveNote] = []
                    if !self.renderTimedOut && self.pending <= 2 {
                        let result = await Self.withDeadline(self.timeout) { [render = self.render] in await render(source) }
                        if result == nil { self.renderTimedOut = true }
                        notes = result ?? []
                    }
                    if notes.isEmpty, !self.translationTimedOut, !Task.isCancelled {
                        let result = await Self.withDeadline(.seconds(4)) { [translate = self.translate] in await translate(source) }
                        if let result { notes = [result] } else { self.translationTimedOut = true }
                    }
                    if notes.isEmpty { notes = [LiveBilingualNotes.original(source)] }
                    guard !Task.isCancelled else { return }
                    self.sections[index].notes = notes
                }
                self.next += 1
            }
            self?.writer = nil
        }
    }

    // Unstructured worker so an unresponsive system service cannot block the next
    // section. After a timeout, disable that service for this meeting only.
    private static func withDeadline<T: Sendable>(
        _ timeout: Duration, operation: @escaping @Sendable () async -> T
    ) async -> T? {
        let (results, sink) = AsyncStream<T>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let worker = Task { sink.yield(await operation()); sink.finish() }
        let deadline = Task { try? await Task.sleep(for: timeout); sink.finish() }
        defer { worker.cancel(); deadline.cancel(); sink.finish() }
        var iterator = results.makeAsyncIterator()
        return await iterator.next()
    }
}

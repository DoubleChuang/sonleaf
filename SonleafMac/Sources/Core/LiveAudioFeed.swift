import AVFoundation
import Foundation
import Speech

/// A best-effort, bounded mirror of the mono PCM being archived. Overflow only
/// affects the draft. The source clock advances even when packets get dropped.
public final class LiveAudioFeed: @unchecked Sendable {
    struct Packet: Sendable {
        let samples: [Float]
        let rate: Double
        let start: Double
        var end: Double { start + Double(samples.count) / rate }
    }
    let packets: AsyncStream<Packet>
    private let sink: AsyncStream<Packet>.Continuation
    private let lock = NSLock()
    private var elapsed = 0.0

    public init(capacity: Int = 384) {
        (packets, sink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(max(1, capacity)))
    }

    func offer(_ samples: [Float], rate: Double) {
        guard !samples.isEmpty, rate.isFinite, rate > 0 else { return }
        lock.withLock {
            let packet = Packet(samples: samples, rate: rate, start: elapsed)
            elapsed = packet.end
            sink.yield(packet)
        }
    }

    public func finish() { sink.finish() }
    deinit { finish() }
}

struct DraftWindowClock {
    let start: Double
    private var quiet = 0.0

    init(start: Double) { self.start = start }

    mutating func shouldClose(end: Double, duration: Double, rms: Float) -> Bool {
        quiet = rms < 0.008 ? quiet + duration : 0
        return end - start >= 25 || (end - start >= 12 && quiet >= 0.45)
    }
}

/// One local speech request per window. A late callback can only update its own
/// request. Wait for the final revision off the recorder's critical path.
private final class SpeechWindow: @unchecked Sendable {
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private let lock = NSLock()
    private var recognition: SFSpeechRecognitionTask?
    private var latest = ""
    private var ended = false
    private var failed = false
    private var clock: DraftWindowClock
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    var snapshot: (text: String, ended: Bool, failed: Bool) {
        lock.withLock { (latest, ended, failed) }
    }
    var start: Double { clock.start }

    init(_ recognizer: SFSpeechRecognizer, start: Double) {
        clock = DraftWindowClock(start: start)
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            self.lock.withLock {
                guard !self.ended else { return }
                if let text = result?.bestTranscription.formattedString, !text.isEmpty { self.latest = text }
                self.ended = error != nil || result?.isFinal == true
                if let e = error as NSError? {
                    self.failed = !(e.domain == "kAFAssistantErrorDomain" && e.code == 1110)
                }
            }
        }
    }

    func append(_ packet: LiveAudioFeed.Packet) -> Bool {
        let audio = AudioPCMUtils.resampleInterleavedFloat(
            samples: packet.samples, fromRate: packet.rate, toRate: 16_000, channels: 1)
        let frames = AVAudioFrameCount(audio.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buffer.floatChannelData?[0] else {
            lock.withLock { failed = true }
            return true
        }
        buffer.frameLength = frames
        audio.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
        request.append(buffer)
        return clock.shouldClose(end: packet.end, duration: packet.end - packet.start,
                                 rms: AudioPCMUtils.computeRMS(samples: audio))
    }

    func seal() async -> (text: String, incomplete: Bool) {
        request.endAudio()
        for _ in 0..<50 {
            if snapshot.ended || Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let final = snapshot
        if !final.ended { recognition?.cancel() }
        return (final.text, !final.ended || final.failed)
    }

    deinit { recognition?.cancel() }
}

enum LiveSpeech {
    enum Event: Sendable {
        case partial(Double, String)
        case segment(Double, Double, String, Bool)
        case unavailable(String)
        case drained
    }

    static func run(_ feed: LiveAudioFeed, locale: String, emit: @Sendable (Event) async -> Void) async {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            feed.finish()
            await emit(.unavailable("無法在本機辨識所選語言。可在下一場切換語言，完整錄音仍會照常處理。"))
            return
        }
        var window: SpeechWindow?
        var end = 0.0
        var nextUpdate = 0.0
        var errors = 0
        for await packet in feed.packets {
            if Task.isCancelled { return }
            if let old = window, old.snapshot.ended || packet.start > end + 0.001 {
                let result = await old.seal()
                await emit(.segment(old.start, end, result.text, result.incomplete))
                errors = result.incomplete ? errors + 1 : 0
                window = nil
            }
            if packet.start > end + 0.001 {
                await emit(.segment(end, packet.start, "", true))
            }
            if errors >= 3 || !recognizer.supportsOnDeviceRecognition {
                feed.finish()
                await emit(.unavailable("本機辨識暫停，後續內容請以會後正式紀要為準。"))
                return
            }
            let active = window ?? SpeechWindow(recognizer, start: packet.start)
            window = active
            end = packet.end
            let close = active.append(packet)
            if end >= nextUpdate || close {
                nextUpdate = end + 0.4
                let text = active.snapshot.text
                if !text.isEmpty { await emit(.partial(active.start, text)) }
            }
            if close {
                let final = await active.seal()
                await emit(.segment(active.start, end, final.text, final.incomplete))
                errors = final.incomplete ? errors + 1 : 0
                window = nil
            }
        }
        if let last = window {
            let final = await last.seal()
            await emit(.segment(last.start, end, final.text, final.incomplete))
        }
        await emit(.drained)
    }
}

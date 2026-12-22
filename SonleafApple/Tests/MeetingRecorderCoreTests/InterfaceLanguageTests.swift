import Foundation
import Observation
import Testing
@testable import MeetingRecorderCore

@Suite("Sonleaf interface language")
struct InterfaceLanguageTests {
    @MainActor @Test("A language choice persists across launches without changing output settings")
    func persist() throws {
        let suite = "Sonleaf.Language.Tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("zh-HK", forKey: "preferredLanguage")
        defaults.set(true, forKey: "forceWrittenTraditionalChinese")
        let preferences = InterfacePreferences(defaults: defaults)
        #expect(preferences.language == .traditional)
        for language in [InterfaceLanguage.english, .simplified, .traditional] {
            preferences.select(language)
            let fresh = try #require(UserDefaults(suiteName: suite))
            #expect(InterfacePreferences(defaults: fresh).language == language)
            #expect(fresh.string(forKey: "preferredLanguage") == "zh-HK")
            #expect(fresh.bool(forKey: "forceWrittenTraditionalChinese"))
        }
        defaults.set("unsupported", forKey: InterfacePreferences.key)
        #expect(preferences.language == .traditional)
    }

    @MainActor @Test("Changing languages invalidates observed labels without rebuilding a view")
    func observation() throws {
        let suite = "Sonleaf.Tracking.Tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = InterfacePreferences(defaults: defaults)
        let changed = DispatchSemaphore(value: 0)
        withObservationTracking {
            _ = preferences.language.text("設定")
        } onChange: {
            changed.signal()
        }
        preferences.select(.traditional)
        #expect(changed.wait(timeout: .now()) == .timedOut)
        preferences.select(.simplified)
        #expect(changed.wait(timeout: .now()) == .success)
        #expect(preferences.language.text("設定") == "设置")
    }

    @Test("Language names remain recognizable and core controls have all three labels")
    func labels() {
        #expect(InterfaceLanguage.allCases.map(\.nativeName) == ["繁體中文", "简体中文", "English"])
        #expect(InterfaceLanguage.allCases.map { $0.text("介面語言") } == ["介面語言", "界面语言", "Language"])
        #expect(InterfaceLanguage.allCases.map { $0.text("開始錄音") } == ["開始錄音", "开始录音", "Start Recording"])
        #expect(InterfaceLanguage.english.text("AI 與模型") == "AI & Models")
        #expect(InterfaceLanguage.simplified.text("貼上 API 金鑰") == "粘贴 API 密钥")
        #expect(InterfaceLanguage.english.text("紀要模型") == "Minutes Model")
        #expect(InterfaceLanguage.simplified.text("逐字稿模型") == "转写模型")
        #expect(InterfaceLanguage.english.text("自訂的會議標題") == "自訂的會議標題")
    }

    @Test("Interpolated data is never translated or reinterpreted as a format string")
    func arguments() {
        let userText = "設定 {1} 100% 🎤"
        for language in InterfaceLanguage.allCases {
            let rendered = language.text("自動歸檔：{0}/{1}", arguments: [userText, "2026"])
            #expect(rendered.contains(userText))
            #expect(rendered.contains("2026"))
        }
    }

    @Test("All translations preserve argument slots and format directives")
    func catalog() throws {
        let regex = try NSRegularExpression(pattern: #"\{\d+\}|%\.?\d*[df@]"#)
        func slots(_ input: String) -> [String] {
            let string = input as NSString
            return regex.matches(in: input, range: NSRange(location: 0, length: string.length))
                .map { string.substring(with: $0.range) }.sorted()
        }
        #expect(InterfaceCatalog.entries.count > 1300)
        for (source, translation) in InterfaceCatalog.entries {
            for text in [translation.simplified, translation.english] {
                #expect(!text.isEmpty)
                #expect(slots(source) == slots(text), "Missing interpolation argument in \(source)")
            }
            #expect(translation.english.range(of: "[一-鿿]", options: .regularExpression) == nil)
        }
    }
}

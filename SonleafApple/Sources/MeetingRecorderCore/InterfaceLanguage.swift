import Foundation
import Observation
import SwiftUI

/// Presentation only. Never use this preference to select a transcription language,
/// format an export, rename a file, or derive a provider or persistence identifier.
public enum InterfaceLanguage: String, CaseIterable, Identifiable, Sendable {
    case traditional = "zh-Hant"
    case simplified = "zh-Hans"
    case english = "en"

    public var id: String { rawValue }

    public var nativeName: String {
        switch self {
        case .traditional: "繁體中文"
        case .simplified: "简体中文"
        case .english: "English"
        }
    }

    public var locale: Locale { Locale(identifier: rawValue) }

    public func text(_ source: String, arguments: [String] = []) -> String {
        let template: String
        switch self {
        case .traditional: template = source
        case .simplified: template = InterfaceCatalog.entries[source]?.simplified ?? source
        case .english: template = InterfaceCatalog.entries[source]?.english ?? source
        }
        guard !arguments.isEmpty else { return template }
        // Replace slots in the original template only. Titles and provider responses
        // can contain braces, percentage signs or text that looks like another slot.
        let result = NSMutableString(string: template)
        let matches = Self.slots.matches(in: template, range: NSRange(location: 0, length: result.length))
        for match in matches.reversed() {
            let token = (template as NSString).substring(with: match.range(at: 1))
            if let index = Int(token), arguments.indices.contains(index) {
                result.replaceCharacters(in: match.range, with: arguments[index])
            }
        }
        return result as String
    }

    private static let slots = try! NSRegularExpression(pattern: #"\{([0-9]+)\}"#)
}

/// The Observation registrar and UserDefaults are thread-safe. Only the main actor
/// changes the preference. Background tasks can read it when producing UI feedback.
@Observable
public final class InterfacePreferences: @unchecked Sendable {
    public static let shared = InterfacePreferences(defaults: .standard)
    public static let didChange = Notification.Name("SonleafInterfaceLanguageDidChange")
    static let key = "sonleaf.interfaceLanguage"
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var language: InterfaceLanguage {
        access(keyPath: \.language)
        return defaults.string(forKey: Self.key).flatMap(InterfaceLanguage.init(rawValue:)) ?? .traditional
    }

    @MainActor public func select(_ language: InterfaceLanguage) {
        guard language != self.language else { return }
        withMutation(keyPath: \.language) {
            defaults.set(language.rawValue, forKey: Self.key)
        }
        if self === Self.shared {
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
    }
}

/// Pass developer-authored templates only. Each argument is opaque user or system data.
public func uiText(_ source: String, _ arguments: Any...) -> String {
    InterfacePreferences.shared.language.text(source, arguments: arguments.map { String(describing: $0) })
}

public struct InterfaceLanguagePicker: View {
    public init() {}

    public var body: some View {
        let preferences = InterfacePreferences.shared
        Picker(selection: Binding(get: { preferences.language }, set: { preferences.select($0) })) {
            ForEach(InterfaceLanguage.allCases) { language in
                Text(verbatim: language.nativeName).tag(language)
            }
        } label: {
            Label(uiText("介面語言"), systemImage: "globe")
        }
        .accessibilityIdentifier("sonleaf.interface-language")
        #if !os(watchOS)
        .pickerStyle(.menu)
        #endif
    }
}

/// Refresh a previously emitted static notice on a language change. Never parse
/// a title, transcript, model ID or text containing runtime arguments.
public func interfaceNotice(_ message: String) -> String {
    let language = InterfacePreferences.shared.language
    guard let source = InterfaceCatalog.noticeSources[message] else { return message }
    return language.text(source)
}

public func interfaceIndicatesFailure(_ message: String) -> Bool {
    message.contains("失敗") || message.contains("失败") ||
    message.localizedCaseInsensitiveContains("failed") || message.localizedCaseInsensitiveContains("couldn’t") ||
    message.localizedCaseInsensitiveContains("could not")
}

private struct InterfaceLocaleModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.environment(\.locale, InterfacePreferences.shared.language.locale)
    }
}

extension View {
    public func withInterfaceLocale() -> some View {
        modifier(InterfaceLocaleModifier())
    }
}

import MeetingRecorderCore
import Foundation

enum AIKeySlot: CaseIterable, Hashable, Sendable {
    case primary, speech, minutes
    var account: CredentialAccount {
        switch self {
        case .primary: return .aiPrimaryApiKey
        case .speech: return .aiTranscriptionApiKey
        case .minutes: return .aiSummarizationApiKey
        }
    }
    func address(_ config: AIConfiguration) -> (AIProviderKind, String) {
        switch self {
        case .primary: return (config.primaryProvider, config.primaryBaseURL)
        case .speech: return (config.transcriptionProvider, config.transcriptionBaseURL)
        case .minutes: return (config.summarizationProvider, config.summarizationBaseURL)
        }
    }
    func identity(_ config: AIConfiguration) throws -> String {
        let (kind, base) = address(config)
        let url = try AIAddress.validate(base, provider: kind)
        return kind.rawValue + "|" + url.absoluteString
    }
    static func active(_ config: AIConfiguration) -> [AIKeySlot] {
        if config.mode != .separateKeys { return [.primary] }
        return config.transcriptionProvider == .appleSpeech ? [.minutes] : [.speech, .minutes]
    }
}

/// The binding travels with the key in Keychain, never with the editable preferences.
struct ProviderCredential: Codable {
    let destination: String
    let value: String

    static func read(_ slot: AIKeySlot, config: AIConfiguration, from store: any KeychainStoring) throws -> String? {
        let expected = try slot.identity(config)
        guard let stored = try store.loadSecret(for: slot.account) else { return nil }
        if let credential = try? JSONDecoder().decode(Self.self, from: Data(stored.utf8)) {
            guard credential.destination == expected else {
                throw AppStoreError.missingCredentials(uiText("服務網址已變更，請為此服務重新輸入金鑰。"))
            }
            return credential.value
        }
        // Existing unit fixtures use an ephemeral keychain. Persistent legacy keys cannot be
        // attributed to an endpoint and must never be silently sent to the current address.
        if store is InMemoryKeychainStore { return stored }
        throw AppStoreError.missingCredentials(uiText("舊版金鑰未綁定服務。請在「AI 與模型」重新輸入。"))
    }

    static func encode(_ key: String, slot: AIKeySlot, config: AIConfiguration) throws -> String {
        let record = Self(destination: try slot.identity(config), value: key)
        return String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
    }
}

extension AIConfigurationStore {
    /// Validate all active routes in a temporary store before mutating any persistent value.
    func commit(_ config: AIConfiguration, drafts: [AIKeySlot: String], to keychain: any KeychainStoring) throws {
        let staging = InMemoryKeychainStore()
        var pending: [(CredentialAccount, String)] = []
        var originals: [CredentialAccount: String] = [:]
        for slot in AIKeySlot.active(config) {
            let account = slot.account
            let input = drafts[slot]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let key: String
            if input.isEmpty {
                key = try ProviderCredential.read(slot, config: config, from: keychain) ?? ""
            } else {
                key = input
            }
            guard !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else {
                throw AppStoreError.missingCredentials(uiText("請輸入此服務的金鑰。"))
            }
            let encoded = try ProviderCredential.encode(key, slot: slot, config: config)
            try staging.saveSecret(encoded, for: account)
            if !input.isEmpty {
                originals[account] = try keychain.loadSecret(for: account)
                pending.append((account, encoded))
            }
        }
        _ = try Self.resolveExecutionPlan(config: config, keychain: staging)
        var changed: [CredentialAccount] = []
        do {
            for (account, encoded) in pending {
                try keychain.saveSecret(encoded, for: account)
                changed.append(account)
            }
            try save(config)
        } catch {
            for account in changed.reversed() {
                if let original = originals[account] {
                    try keychain.saveSecret(original, for: account)
                } else {
                    try keychain.deleteSecret(for: account)
                }
            }
            throw error
        }
    }
}

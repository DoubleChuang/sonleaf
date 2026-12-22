import MeetingRecorderCore
import Foundation
import Security

public enum CredentialAccount: String, CaseIterable, Codable, Sendable {
    case aiPrimaryApiKey        = "ai.primary.apiKey"
    case aiTranscriptionApiKey  = "ai.transcription.apiKey"
    case aiSummarizationApiKey  = "ai.summarization.apiKey"
    case emailSmtpPassword      = "email.smtp.password"
    case emailProviderApiKey    = "email.provider.apiKey"
    case notionIntegrationToken = "notion.integrationToken"
    case googleDriveAccessToken = "gdrive.oauth.accessToken"
    case webhookEndpoint = "webhook.endpoint"
    case webhookBearerToken     = "webhook.bearerToken"
}

public protocol KeychainStoring: Sendable {
    func saveSecret(_ value: String, for account: CredentialAccount) throws
    func loadSecret(for account: CredentialAccount) throws -> String?
    func deleteSecret(for account: CredentialAccount) throws
    func allStoredAccounts() throws -> [CredentialAccount]
}

public final class AppleKeychainStore: KeychainStoring, @unchecked Sendable {
    public let service: String
    public let useDataProtectionKeychain: Bool

    public init(
        service: String = "dev.olk.sonleaf.credentials",
        useDataProtectionKeychain: Bool? = nil
    ) {
        self.service = service
        #if os(iOS)
        self.useDataProtectionKeychain = useDataProtectionKeychain ?? true
        #else
        self.useDataProtectionKeychain = useDataProtectionKeychain ?? false
        #endif
    }

    public func saveSecret(_ value: String, for account: CredentialAccount) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            throw AppStoreError.invalidInput(uiText("金鑰或密碼不可為空白。"))
        }

        var query = baseQuery(for: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(query as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }

        if addStatus == errSecDuplicateItem {
            let matchQuery = baseQuery(for: account)
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            let updateStatus = SecItemUpdate(matchQuery as CFDictionary, attributesToUpdate as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw AppStoreError.keychainError(
                    status: updateStatus,
                    message: securityErrorMessage(for: updateStatus)
                )
            }
            return
        }

        throw AppStoreError.keychainError(
            status: addStatus,
            message: securityErrorMessage(for: addStatus)
        )
    }

    public func loadSecret(for account: CredentialAccount) throws -> String? {
        var query = baseQuery(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw AppStoreError.keychainError(
                status: status,
                message: securityErrorMessage(for: status)
            )
        }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return value
    }

    public func deleteSecret(for account: CredentialAccount) throws {
        let query = baseQuery(for: account)
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw AppStoreError.keychainError(
            status: status,
            message: securityErrorMessage(for: status)
        )
    }

    public func allStoredAccounts() throws -> [CredentialAccount] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        if useDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain as String] = true
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw AppStoreError.keychainError(
                status: status,
                message: securityErrorMessage(for: status)
            )
        }
        guard let items = result as? [[String: Any]] else {
            return []
        }

        let storedRaw = Set(items.compactMap { $0[kSecAttrAccount as String] as? String })
        return CredentialAccount.allCases.filter { storedRaw.contains($0.rawValue) }
    }

    private func baseQuery(for account: CredentialAccount) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue
        ]
        if useDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    private func securityErrorMessage(for status: OSStatus) -> String {
        if let message = SecCopyErrorMessageString(status, nil) as String? {
            return message
        }
        return uiText("無法完成鑰匙圈操作")
    }
}

public final class InMemoryKeychainStore: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CredentialAccount: String]

    public init(initialSecrets: [CredentialAccount: String] = [:]) {
        self.storage = initialSecrets
    }

    public func saveSecret(_ value: String, for account: CredentialAccount) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AppStoreError.invalidInput(uiText("金鑰或密碼不可為空白。"))
        }
        lock.lock()
        defer { lock.unlock() }
        storage[account] = trimmed
    }

    public func loadSecret(for account: CredentialAccount) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }

    public func deleteSecret(for account: CredentialAccount) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: account)
    }

    public func allStoredAccounts() throws -> [CredentialAccount] {
        lock.lock()
        defer { lock.unlock() }
        return CredentialAccount.allCases.filter { storage[$0] != nil }
    }
}

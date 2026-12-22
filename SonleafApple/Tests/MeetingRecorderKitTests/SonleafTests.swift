import Foundation
import Testing
@testable import MeetingRecorderKit

private final class FaultStore: KeychainStoring, @unchecked Sendable {
    let storage = InMemoryKeychainStore()
    func saveSecret(_ value: String, for account: CredentialAccount) throws {
        if account == .aiSummarizationApiKey { throw AppStoreError.invalidInput("Synthetic failure") }
        try storage.saveSecret(value, for: account)
    }
    func loadSecret(for account: CredentialAccount) throws -> String? { try storage.loadSecret(for: account) }
    func deleteSecret(for account: CredentialAccount) throws { try storage.deleteSecret(for: account) }
    func allStoredAccounts() throws -> [CredentialAccount] { try storage.allStoredAccounts() }
}

@Suite("Sonleaf model selection and credential boundaries")
struct SonleafTests {
    @Test("Gemini pages, generation capabilities, deduplication and no generation on list")
    func geminiPages() async throws {
        let transport = MockHTTPTransport { req, _ in
            #expect(req.url?.path == "/v1beta/models")
            #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "fixture")
            #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(req.httpBody == nil)
            let payload = req.url?.query == nil
                ? #"{"models":[{"name":"models/gemini-test","supportedGenerationMethods":["generateContent"]},{"name":"models/gemini-image","supportedGenerationMethods":["generateContent"]},{"name":"models/gemini-other","supportedGenerationMethods":["embedContent"]}],"nextPageToken":"second"}"#
                : #"{"models":[{"name":"models/gemini-test","supportedGenerationMethods":["generateContent"]},{"name":"models/gemma-3","supportedGenerationMethods":["generateContent"]}]}"#
            return (Data(payload.utf8), makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        let options = try await ModelCatalog(transport: transport).list(service: .gemini, key: "fixture")
        #expect(options.transcription == ["gemini-test"])
        #expect(options.minutes == ["gemini-test", "gemma-3"])
        let requests = transport.requestsSnapshot()
        #expect(requests.count == 2)
        #expect(requests.last?.url.contains("pageToken=second") == true)
        #expect(requests.allSatisfy { $0.method == "GET" && !$0.url.contains("fixture") })
    }

    @Test("Compatible services use only the chosen origin", arguments: AIService.allCases.filter { ![.gemini, .apple, .claude, .cohere].contains($0) })
    func origins(_ service: AIService) async throws {
        let expected = service == .custom ? "https://example.invalid/v1" : service.base
        let transport = MockHTTPTransport { request, _ in
            #expect(request.url?.absoluteString == expected + (service == .router ? "/models/user" : "/models"))
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            let response = #"{"data":[{"id":"gpt-4o-mini"},{"id":"whisper-1"},{"id":"text-embedding"},{"id":"gpt-4o-transcribe-diarize"},{"id":"gone","active":false},{"id":"no-text","architecture":{"output_modalities":["image"]}},{"id":"bad?query"},{"id":"gpt-4o-mini"}]}"#
            return (Data(response.utf8), makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let options = try await ModelCatalog(transport: transport).list(service: service, customURL: expected, key: "fixture")
        #expect(options.minutes == ["gpt-4o-mini"])
        #expect(options.transcription == (service.supportsTranscription ? ["whisper-1"] : []))
        #expect(transport.requestsSnapshot().count == 1)
    }

    @Test("Mistral authoritative capabilities and router IDs with slashes")
    func advertisedAbilities() async throws {
        let transport = MockHTTPTransport { req, _ in
            let response = #"{"data":[{"id":"voxtral-mini","capabilities":{"completion_chat":false,"audio_transcription":true}},{"id":"org/language:free","architecture":{"input_modalities":["text"],"output_modalities":["text"]}}]}"#
            return (Data(response.utf8), makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        let models = try await ModelCatalog(transport: transport).list(service: .mistral, key: "fixture")
        #expect(models.minutes == ["org/language:free"])
        #expect(models.transcription == ["voxtral-mini"])
    }

    @Test("Claude list and native messages use the same destination")
    func claude() async throws {
        let transport = MockHTTPTransport { req, _ in
            #expect(req.url?.host == "api.anthropic.com")
            #expect(req.value(forHTTPHeaderField: "x-api-key") == "fixture")
            #expect(req.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
            let response: String
            if req.url?.path == "/v1/models" {
                response = #"{"data":[{"id":"claude-fixture-id"} ,{"id":"claude-sonnet"}],"has_more":false}"#
            } else {
                #expect(req.url?.path == "/v1/messages")
                #expect(req.httpMethod == "POST")
                response = #"{"content":[{"type":"text","text":"{\"ok\":true}"}]}"#
            }
            return (Data(response.utf8), makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        let models = try await ModelCatalog(transport: transport).list(service: .claude, key: "fixture")
        #expect(models.minutes == ["claude-sonnet"])
        #expect(models.transcription.isEmpty)
        let endpoint = ResolvedAIEndpoint(provider: .openAICompatible, baseURL: URL(string: AIService.claude.base), model: "claude-sonnet", apiKey: "fixture")
        _ = try await CompositeMinutesGenerator(transport: transport).testConnection(endpoint: endpoint)
        #expect(transport.requestsSnapshot().count == 2)
    }

    @Test("Cohere lists names, Together accepts a bare array")
    func variants() async throws {
        let transport = MockHTTPTransport { req, _ in
            let payload: String
            if req.url?.host == "api.cohere.ai" {
                #expect(req.url?.absoluteString == "https://api.cohere.ai/v1/models?endpoint=chat")
                payload = #"{"models":[{"name":"command-r"}]}"#
            } else {
                payload = #"[{"type":"chat","id":"org/assistant"},{"type":"image","id":"org/art"}]"#
            }
            return (Data(payload.utf8), makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        let catalog = ModelCatalog(transport: transport)
        let a = try await catalog.list(service: .cohere, key: "fixture")
        let b = try await catalog.list(service: .together, key: "fixture")
        #expect(a.minutes == ["command-r"])
        #expect(b.minutes == ["org/assistant"])
    }

    @Test("Failure never reflects a remote body or follows to another host", arguments: [301, 401, 403, 404, 429, 500, 200])
    func failure(_ status: Int) async throws {
        let transport = MockHTTPTransport { req, _ in
            (Data("fixture-private-echo".utf8), makeHTTPResponse(url: req.url!, statusCode: status))
        }
        do {
            _ = try await ModelCatalog(transport: transport).list(service: .groq, key: "fixture-private-echo")
            Issue.record("Unexpected success")
        } catch {
            #expect(!error.localizedDescription.contains("fixture-private-echo"))
        }
        #expect(transport.requestsSnapshot().count == 1)
        let session = URLSessionHTTPTransport().session
        #expect(session.configuration.urlCache == nil)
        #expect(session.configuration.urlCredentialStorage == nil)
        #expect(session.configuration.httpShouldSetCookies == false)
    }

    @Test("Reject unsafe custom addresses before networking", arguments: ["", "http://example.invalid", "https://u:p@example.invalid", "https://example.invalid?key=example", "https://example.invalid#frag", "https://example.invalid/v1/../other"])
    func invalidURL(_ address: String) async throws {
        let transport = MockHTTPTransport { _, _ in throw CancellationError() }
        await #expect(throws: AppStoreError.self) {
            try await ModelCatalog(transport: transport).list(service: .custom, customURL: address, key: "fixture")
        }
        #expect(transport.requestsSnapshot().isEmpty)
    }

    @Test("Bound key cannot follow a changed host or path, and is absent from defaults")
    func keyBinding() throws {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AIConfigurationStore(userDefaults: defaults)
        let chain = InMemoryKeychainStore()
        var config = AIConfiguration.defaultFor(provider: .openAICompatible)
        try store.commit(config, drafts: [.primary: "fixture-only", .speech: "unused"], to: chain)
        #expect(try chain.allStoredAccounts() == [.aiPrimaryApiKey])
        let encoded = defaults.data(forKey: AIConfigurationStore.defaultUserDefaultsKey)!
        #expect(!String(decoding: encoded, as: UTF8.self).contains("fixture-only"))
        _ = try AIConfigurationStore.resolveExecutionPlan(config: store.load(), keychain: chain)
        for address in [AIService.groq.base, "https://api.openai.com/v1/other"] {
            config.primaryBaseURL = address
            #expect(throws: AppStoreError.self) {
                try AIConfigurationStore.resolveExecutionPlan(config: config, keychain: chain)
            }
        }
    }

    @Test("Failed split credential write rolls back prior write, rejects unbound persistent state")
    func rollback() throws {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AIConfigurationStore(userDefaults: defaults)
        var split = AIConfiguration()
        split.mode = .separateKeys
        let chain = FaultStore()
        try chain.storage.saveSecret("fixture-old", for: .aiTranscriptionApiKey)
        #expect(throws: AppStoreError.self) {
            try store.commit(split, drafts: [.speech: "one", .minutes: "two"], to: chain)
        }
        #expect(try chain.loadSecret(for: .aiTranscriptionApiKey) == "fixture-old")
        #expect(throws: AppStoreError.self) { try ProviderCredential.read(.speech, config: split, from: chain) }
        #expect(store.load() == AIConfiguration())
    }

    @MainActor @Test("Debounce, service switching, stale selection and explicit save")
    func draft() async throws {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let chain = InMemoryKeychainStore()
        let transport = MockHTTPTransport { req, _ in
            let payload = #"{"data":[{"id":"whisper-large-v3"},{"id":"openai/gpt-oss-20b"}]}"#
            return (Data(payload.utf8), makeHTTPResponse(url: req.url!, statusCode: 200))
        }
        let draft = AISettingsDraft(catalog: ModelCatalog(transport: transport))
        let store = AIConfigurationStore(userDefaults: defaults)
        draft.prepare(store: store, keychain: chain)
        draft.enter("first", for: .primary)
        draft.choose(.groq, for: .primary)
        #expect(draft.route(.primary).key.isEmpty)
        draft.enter("second", for: .primary)
        #expect(!draft.save())
        for _ in 0..<80 where draft.route(.primary).loading { try await Task.sleep(for: .milliseconds(30)) }
        #expect(transport.requestsSnapshot().count == 1)
        #expect(transport.requestsSnapshot().first?.url == AIService.groq.base + "/models")
        #expect(try chain.allStoredAccounts().isEmpty)
        #expect(draft.save())
        #expect(draft.route(.primary).key.isEmpty)
        #expect(store.load().primarySummarizationModel == "openai/gpt-oss-20b")
        draft.choose(.custom, for: .primary, customURL: "https://example.invalid/v1")
        #expect(!draft.save())
        #expect(store.load().primaryBaseURL == AIService.groq.base)
    }

    @Test("Webhook URL remains outside preferences")
    func webhook() throws {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let keychain = InMemoryKeychainStore()
        let store = DeliverySettingsStore(userDefaults: defaults, keychain: keychain)
        var settings = DeliverySettings()
        settings.webhook.endpointURL = "https://example.invalid/private-path"
        try store.save(settings)
        let data = defaults.data(forKey: DeliverySettingsStore.defaultUserDefaultsKey)!
        #expect(!String(decoding: data, as: UTF8.self).contains("private-path"))
        #expect(store.load().webhook.endpointURL == settings.webhook.endpointURL)
    }
}

extension SonleafTests {
    @Test("A locally recognizable mismatched key is never probed")
    func mismatched() async throws {
        let transport = MockHTTPTransport { _,_ in throw CancellationError() }
        await #expect(throws: AppStoreError.self) {
            try await ModelCatalog(transport: transport).list(service: .openAI, key: "gsk_fixture")
        }
        #expect(transport.requestsSnapshot().isEmpty)
    }

    @Test("Clearing a replacement key restores the old selection and a new task needs discovery")
    @MainActor func restoreSelection() throws {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AIConfigurationStore(userDefaults: defaults)
        let chain = InMemoryKeychainStore()
        let original = AIConfiguration.defaultFor(provider: .appleSpeech)
        try store.commit(original, drafts: [.primary: "fixture-only"], to: chain)
        let draft = AISettingsDraft()
        draft.prepare(store: store, keychain: chain)
        draft.enter("updated", for: .primary)
        draft.select("foreign", slot: .primary, speech: false)
        draft.enter("", for: .primary)
        #expect(draft.selection(.primary, speech: false) == original.primarySummarizationModel)
        draft.setMode(.singleKey)
        #expect(!draft.save())
        #expect(store.load() == original)
        draft.choose(.claude, for: .primary)
        #expect(draft.config.mode == .appleSpeechPlusKey)
    }
}

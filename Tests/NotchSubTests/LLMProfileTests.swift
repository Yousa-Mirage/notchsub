import Foundation
import GRDB
import Testing
@testable import NotchSub

@Suite struct LLMProfileTests {
    @Test(arguments: [
        ("localhost", true), ("LOCALHOST", true), ("studio.local", true), ("127.0.0.1", true),
        ("10.1.2.3", true), ("172.16.0.1", true), ("172.31.255.255", true), ("172.32.0.1", false),
        ("192.168.1.20", true), ("169.254.0.5", true), ("::1", true), ("[::1]", true), ("fd12:3456::1", true),
        ("fe80::1", true), ("api.openai.com", false), ("8.8.8.8", false), ("fd.example.com", false),
        ("256.1.1.1", false), ("192.169.0.1", false),
    ])
    func localHostDetection(host: String, local: Bool) {
        #expect(LLMProfile.isLocalHost(host) == local)
    }

    @Test func presetsDecideLocalityAndDefaults() throws {
        let presets = Dictionary(uniqueKeysWithValues: LLMPreset.all.map { ($0.id, $0.makeProfile()) })
        let ollama = try #require(presets["ollama"])
        #expect(ollama.isLocal)
        #expect(ollama.timeoutSeconds == 60)
        #expect(try #require(presets["apple"]).isLocal)
        let claude = try #require(presets["anthropic"])
        #expect(!claude.isLocal)
        #expect(claude.effort == "low")
        #expect(claude.serverSideFallback)
        #expect(claude.model == "claude-opus-5-5")
        #expect(claude.hostDescription == "api.anthropic.com")
        var deepseek = try #require(presets["deepseek"])
        #expect(!deepseek.isLocal)
        #expect(deepseek.effort == nil)
        deepseek.isLocalOverride = true
        #expect(deepseek.isLocal)
    }

    @Test func configurationOnlyCarriesAnthropicOptionsForAnthropic() {
        var profile = LLMPreset.all.first { $0.id == "openai" }!.makeProfile()
        profile.effort = "low"
        profile.serverSideFallback = true
        profile.baseURL = " https://api.openai.com/v1 "
        let configuration = profile.configuration(apiKey: "k")
        #expect(configuration.effort == nil)
        #expect(!configuration.serverSideFallback)
        #expect(configuration.baseURL?.absoluteString == "https://api.openai.com/v1")
        let apple = LLMPreset.all.first { $0.id == "apple" }!.makeProfile().configuration(apiKey: nil)
        #expect(apple.model == AppleOnDeviceProvider.modelID)
    }

    @Test func storeSavesProfilesAndKeysSeparately() async throws {
        let database = try AppDatabase.inMemory()
        let secrets = InMemorySecretStore()
        let store = LLMProfileStore(database: database, secrets: secrets)
        // Times in the database are precise to the millisecond; use whole-second times so fields can be compared one by one.
        var profile = LLMPreset.all.first { $0.id == "anthropic" }!.makeProfile(at: Date(timeIntervalSince1970: 1_800_000_000))
        profile.headers = ["X-Org": "team"]
        try store.save(profile, apiKey: "sk-ant-1")
        #expect(try store.profiles() == [profile])
        #expect(try store.apiKey(for: profile) == "sk-ant-1")

        // The API key does not go into the database.
        // Read inside the closure: `Row` isn't `Sendable`.
        let (rowText, headers) = try await database.writer.read { db -> (String?, String?) in
            let row = try Row.fetchOne(db, sql: "SELECT * FROM llm_profiles")
            return (row?.description, row?["headers"])
        }
        #expect(rowText?.contains("sk-ant") == false)
        #expect(headers == #"{"X-Org":"team"}"#)

        // A nil apiKey leaves the key unchanged; an empty string deletes the key.
        profile.name = "Claude 2"
        try store.save(profile)
        #expect(try store.apiKey(for: profile) == "sk-ant-1")
        #expect(try store.profile(id: profile.id)?.name == "Claude 2")
        try store.save(profile, apiKey: "")
        #expect(try store.apiKey(for: profile) == nil)

        try store.save(profile, apiKey: "sk-ant-2")
        try store.delete(profile)
        #expect(try store.profiles().isEmpty)
        #expect(try secrets.secret(for: profile.id.uuidString) == nil)
    }

    @Test func providerFactoryUsesStoredKey() throws {
        let store = LLMProfileStore(database: try AppDatabase.inMemory(), secrets: InMemorySecretStore())
        let profile = LLMPreset.all.first { $0.id == "anthropic" }!.makeProfile()
        try store.save(profile)
        // The Anthropic adapter refuses to be created without an API key.
        #expect(throws: LLMError.self) { try store.provider(for: profile) }
        try store.save(profile, apiKey: "k")
        let provider = try #require(try store.provider(for: profile) as? AnthropicProvider)
        #expect(provider.configuration.apiKey == "k")
        #expect(provider.configuration.effort == "low")
    }
}

final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String] = [:]

    func secret(for account: String) throws -> String? { lock.withLock { secrets[account] } }

    func setSecret(_ secret: String?, for account: String) throws {
        lock.withLock { secrets[account] = secret?.isEmpty == false ? secret : nil }
    }
}

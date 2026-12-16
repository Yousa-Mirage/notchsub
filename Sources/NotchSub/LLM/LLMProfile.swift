import Foundation
import GRDB
import Security

/// An LLM service profile (added by the user in Settings; translation, summarization, etc. pick one by purpose). The key is not stored here but in the keychain.
struct LLMProfile: Codable, Identifiable, Sendable, Equatable, Hashable, FetchableRecord, PersistableRecord, UppercaseUUIDRecord {
    static let databaseTableName = "llm_profiles"

    var id: UUID
    var name: String
    var kind: LLMProviderKind
    var baseURL: String?
    var model: String
    var headers: [String: String]
    /// Maximum allowed interval between two chunks of received data (seconds).
    var timeoutSeconds: Double
    /// Maximum number of requests in flight at once.
    var maxConcurrency: Int
    /// "Local/remote" manually set by the user; `nil` means decide automatically from the address.
    var isLocalOverride: Bool?
    var effort: String?
    var serverSideFallback: Bool
    var createdAt: Date

    /// Whether the text stays only on this Mac (or the LAN). Determines whether the UI shows the "will be sent over the network" notice.
    var isLocal: Bool { isLocalOverride ?? isLocalByAddress }

    var isLocalByAddress: Bool {
        if kind == .appleOnDevice { return true }
        guard let host = baseURL.flatMap(URL.init(string:))?.host() else { return false }
        return Self.isLocalHost(host)
    }

    /// This machine, `.local` domains, and private-network addresses (10/8, 172.16/12, 192.168/16, 169.254/16, IPv6 ULA/link-local).
    static func isLocalHost(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return true }
        if host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            return host.contains(":")
        }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0 ... 255).contains($0) }) else { return false }
        switch (parts[0], parts[1]) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, 16 ... 31): return true
        default: return false
        }
    }

    /// Service address shown in the UI ("Text will be sent to …").
    var hostDescription: String {
        switch kind {
        case .appleOnDevice: return L("this Mac")
        case .anthropic: return URL(string: baseURL ?? "")?.host() ?? AnthropicProvider.defaultBaseURL.host()!
        case .openAICompatible: return URL(string: baseURL ?? "")?.host() ?? (baseURL ?? "")
        }
    }

    func configuration(apiKey: String?) -> LLMConfiguration {
        LLMConfiguration(
            kind: kind,
            baseURL: baseURL.flatMap { URL(string: $0.trimmingCharacters(in: .whitespaces)) },
            model: kind == .appleOnDevice ? AppleOnDeviceProvider.modelID : model,
            apiKey: apiKey,
            headers: headers,
            timeout: timeoutSeconds,
            effort: kind == .anthropic ? effort : nil,
            serverSideFallback: kind == .anthropic && serverSideFallback
        )
    }

    /// Translation engine id, written to `translations.engine`.
    var engineID: String { "llm:\(id.uuidString)" }
}

/// Template for creating a new profile.
struct LLMPreset: Identifiable, Sendable {
    var id: String
    var name: String
    var kind: LLMProviderKind
    var baseURL: String?
    var model: String
    var needsKey: Bool

    static let all: [LLMPreset] = [
        .init(id: "ollama", name: "Ollama", kind: .openAICompatible, baseURL: "http://localhost:11434/v1", model: "", needsKey: false),
        .init(id: "lmstudio", name: "LM Studio", kind: .openAICompatible, baseURL: "http://localhost:1234/v1", model: "", needsKey: false),
        .init(id: "apple", name: "Apple Intelligence", kind: .appleOnDevice, baseURL: nil, model: AppleOnDeviceProvider.modelID, needsKey: false),
        .init(id: "anthropic", name: "Claude (Anthropic)", kind: .anthropic, baseURL: AnthropicProvider.defaultBaseURL.absoluteString, model: AnthropicProvider.defaultModel, needsKey: true),
        .init(id: "openai", name: "OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1", model: "", needsKey: true),
        .init(id: "deepseek", name: "DeepSeek", kind: .openAICompatible, baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat", needsKey: true),
        .init(id: "openrouter", name: "OpenRouter", kind: .openAICompatible, baseURL: "https://openrouter.ai/api/v1", model: "", needsKey: true),
        .init(id: "custom", name: "OpenAI-compatible", kind: .openAICompatible, baseURL: "http://", model: "", needsKey: false),
    ]

    func makeProfile(at date: Date = Date()) -> LLMProfile {
        let isOfficialAnthropic = kind == .anthropic
        return LLMProfile(
            id: UUID(), name: name, kind: kind, baseURL: baseURL, model: model, headers: [:],
            // A local model may take tens of seconds to load the first time.
            timeoutSeconds: baseURL.flatMap(URL.init(string:))?.host().map(LLMProfile.isLocalHost) == true ? 60 : 30,
            maxConcurrency: 2, isLocalOverride: nil,
            effort: isOfficialAnthropic ? "low" : nil,
            serverSideFallback: isOfficialAnthropic,
            createdAt: date
        )
    }
}

// MARK: - Keys

/// Key storage. The keychain in production, an in-memory implementation in tests.
protocol SecretStore: Sendable {
    func secret(for account: String) throws -> String?
    func setSecret(_ secret: String?, for account: String) throws
}

/// Generic-password keychain item: the service is fixed, the account is the profile id.
struct KeychainSecretStore: SecretStore {
    var service = "com.notchsub.app.llm"

    struct KeychainError: LocalizedError {
        var status: OSStatus
        var errorDescription: String? {
            (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
        }
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func secret(for account: String) throws -> String? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return (result as? Data).map { String(decoding: $0, as: UTF8.self) }
    }

    func setSecret(_ secret: String?, for account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
        guard let secret, !secret.isEmpty else { return }
        var item = query(account)
        item[kSecValueData as String] = Data(secret.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        item[kSecAttrLabel as String] = "NotchSub LLM API key"
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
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

// MARK: - Read/write

/// CRUD for profiles, also maintaining the keys in the keychain.
struct LLMProfileStore: Sendable {
    let database: AppDatabase
    let secrets: any SecretStore

    init(database: AppDatabase, secrets: any SecretStore = KeychainSecretStore()) {
        self.database = database
        self.secrets = secrets
    }

    func profiles() throws -> [LLMProfile] {
        try database.writer.read { try LLMProfile.order(Column("createdAt")).fetchAll($0) }
    }

    func profile(id: UUID) throws -> LLMProfile? {
        try database.writer.read { try LLMProfile.fetchOne($0, key: id.uuidString) }
    }

    /// Saves a profile. If `apiKey` is `nil` the existing key is left unchanged; an empty string deletes the key.
    func save(_ profile: LLMProfile, apiKey: String? = nil) throws {
        try database.writer.write { try profile.save($0) }
        if let apiKey { try secrets.setSecret(apiKey, for: profile.id.uuidString) }
    }

    func delete(_ profile: LLMProfile) throws {
        _ = try database.writer.write { try profile.delete($0) }
        try secrets.setSecret(nil, for: profile.id.uuidString)
    }

    func apiKey(for profile: LLMProfile) throws -> String? {
        try secrets.secret(for: profile.id.uuidString)
    }

    func provider(for profile: LLMProfile, session: URLSession = .shared) throws -> any LLMProvider {
        let key = profile.kind == .appleOnDevice ? nil : try apiKey(for: profile)
        return try LLMProviders.make(profile.configuration(apiKey: key), session: session)
    }
}

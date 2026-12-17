import Foundation
import Observation

/// The "LLM Services" window: adds, edits, deletes and tests profiles. The list itself is `LLMProfileCatalog`.
@MainActor
@Observable
final class LLMServicesModel {
    let catalog: LLMProfileCatalog
    var store: LLMProfileStore { catalog.store }
    /// The current target language code, read when a connection test runs (it may change while the window is open).
    @ObservationIgnored let targetCode: @MainActor () -> String
    /// Called after a profile is added, edited, or deleted (so the translation coordinator recreates the LLM translator).
    @ObservationIgnored var onChange: () -> Void = {}

    var profiles: [LLMProfile] { catalog.profiles }
    var errorMessage: String?

    init(catalog: LLMProfileCatalog, targetCode: @escaping @MainActor () -> String) {
        self.catalog = catalog
        self.targetCode = targetCode
    }

    func profile(id: UUID?) -> LLMProfile? {
        catalog.profile(id: id)
    }

    @discardableResult
    func add(_ preset: LLMPreset) -> LLMProfile? {
        var profile = preset.makeProfile()
        // On a name clash, append an index so they can be told apart in the picker.
        let names = Set(profiles.map(\.name))
        var index = 2
        while names.contains(profile.name) {
            profile.name = "\(preset.name) \(index)"
            index += 1
        }
        return save(profile, apiKey: nil) ? profile : nil
    }

    /// `apiKey` of `nil` means leave the saved key unchanged.
    @discardableResult
    func save(_ profile: LLMProfile, apiKey: String?) -> Bool {
        do {
            try store.save(profile, apiKey: apiKey)
            catalog.refresh()
            onChange()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func delete(_ profile: LLMProfile) {
        do {
            try store.delete(profile)
            catalog.refresh()
            onChange()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func apiKey(for profile: LLMProfile) -> String {
        (try? store.apiKey(for: profile)) ?? ""
    }

    // MARK: - Test connection (using the unsaved draft)

    struct TestResult: Equatable {
        var modelCount: Int?
        var modelsError: String?
        var firstTokenMs: Int?
        var totalMs: Int?
        var output: String?
        var error: String?
    }

    nonisolated static func provider(for draft: LLMProfile, apiKey: String) throws -> any LLMProvider {
        try LLMProviders.make(draft.configuration(apiKey: apiKey.isEmpty ? nil : apiKey))
    }

    nonisolated static func fetchModels(draft: LLMProfile, apiKey: String) async throws -> [LLMModelInfo] {
        try await provider(for: draft, apiKey: apiKey).listModels()
    }

    /// Lists models, then tries translating a short sentence to measure first-token latency and total time.
    nonisolated static func test(draft: LLMProfile, apiKey: String, targetCode: String) async -> TestResult {
        var result = TestResult()
        let provider: any LLMProvider
        do {
            provider = try Self.provider(for: draft, apiKey: apiKey)
        } catch {
            result.error = error.localizedDescription
            return result
        }
        do {
            result.modelCount = try await provider.listModels().count
        } catch {
            // Some services don't provide a model list; this doesn't affect translation.
            result.modelsError = error.localizedDescription
        }
        let configuration = LLMTranslator.Configuration(
            engineID: draft.engineID, model: draft.model, targetCode: targetCode,
            targetName: LanguageOption(code: targetCode).promptName, sourceName: "English"
        )
        let request = LLMTranslator.makeRequest(
            text: "Hi everyone, let's get started with the weekly sync.", context: [], configuration: configuration
        )
        let started = ContinuousClock.now
        do {
            let text = try await provider.collect(request) { _ in
                if result.firstTokenMs == nil { result.firstTokenMs = started.duration(to: .now).milliseconds }
            }
            result.totalMs = started.duration(to: .now).milliseconds
            result.output = LLMTranslator.clean(text, final: true)
        } catch {
            result.error = error.localizedDescription
        }
        return result
    }
}

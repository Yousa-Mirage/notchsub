import Foundation
import GRDB
import Observation

/// The list of LLM services (shared by the translation-engine picker in Settings and the "LLM Services" window), updated live from the database.
@MainActor
@Observable
final class LLMServicesModel {
    let store: LLMProfileStore
    /// Called after a profile is added, edited, or deleted (so `AppController` recreates the translator).
    @ObservationIgnored var onChange: () -> Void = {}

    private(set) var profiles: [LLMProfile] = []
    var errorMessage: String?

    @ObservationIgnored private var observation: Task<Void, Never>?

    init(store: LLMProfileStore) {
        self.store = store
        profiles = (try? store.profiles()) ?? []
        let observation = ValueObservation.tracking { try LLMProfile.order(Column("createdAt")).fetchAll($0) }
        let writer = store.database.writer
        self.observation = Task { [weak self] in
            do {
                for try await profiles in observation.values(in: writer) {
                    self?.profiles = profiles
                }
            } catch is CancellationError {
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func profile(id: UUID?) -> LLMProfile? {
        profiles.first { $0.id == id }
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
        let settings = LLMTranslator.Settings(
            engineID: draft.engineID, model: draft.model, targetCode: targetCode,
            targetName: LLMTranslator.englishName(for: targetCode), sourceName: "English"
        )
        let request = LLMTranslator.makeRequest(
            text: "Hi everyone, let's get started with the weekly sync.", context: [], settings: settings
        )
        let started = ContinuousClock.now
        func ms(_ duration: Duration) -> Int {
            Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
        }
        do {
            var text = ""
            for try await event in provider.stream(request) {
                switch event {
                case let .delta(piece):
                    if result.firstTokenMs == nil { result.firstTokenMs = ms(started.duration(to: .now)) }
                    text += piece
                case let .finished(stopReason, _):
                    if stopReason == "refusal" { throw LLMError.refused(nil) }
                }
            }
            result.totalMs = ms(started.duration(to: .now))
            result.output = LLMTranslator.clean(text, final: true)
        } catch {
            result.error = error.localizedDescription
        }
        return result
    }
}

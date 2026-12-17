import Foundation
import GRDB
import Observation
import os

/// The LLM profiles, kept current from the database by a single `ValueObservation`. Shared by the LLM Services
/// window, the settings pickers, the summary service and the translation coordinator.
@MainActor
@Observable
final class LLMProfileCatalog {
    let store: LLMProfileStore
    /// All profiles, oldest first.
    private(set) var profiles: [LLMProfile] = []

    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private let logger = Logger(category: "llm")

    init(store: LLMProfileStore) {
        self.store = store
        refresh()
        let observation = ValueObservation.tracking { try LLMProfile.order(Column("createdAt")).fetchAll($0) }
        let writer = store.database.writer
        let logger = logger
        self.observation = Task { [weak self] in
            do {
                for try await profiles in observation.values(in: writer) {
                    self?.profiles = profiles
                }
            } catch is CancellationError {
            } catch {
                logger.error("Observing the LLM profiles failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Reads the profiles now. Called after a profile is saved or deleted, so what reacts to the change sees it
    /// before the observation reports it.
    func refresh() {
        if let profiles = try? store.profiles() { self.profiles = profiles }
    }

    func profile(id: UUID?) -> LLMProfile? {
        guard let id else { return nil }
        return profiles.first { $0.id == id }
    }
}

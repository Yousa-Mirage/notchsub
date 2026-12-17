import Foundation
import GRDB
import Observation
import os

/// Runs post-meeting summaries in the background: automatically when a meeting ends (if turned on), or on demand
/// from the meeting records window. Results and failures are stored in `summaries`; the window observes that table.
///
/// Summaries need an LLM profile (`summaryProfile` setting). Without one the feature is unavailable: the buttons are
/// disabled and the automatic run does nothing.
@MainActor
@Observable
final class MeetingSummaryService {
    enum Availability: Equatable {
        case available(LLMProfile)
        case unavailable(String)

        var profile: LLMProfile? {
            if case let .available(profile) = self { profile } else { nil }
        }
    }

    enum AutoRunDecision: Equatable {
        case run(LLMProfile)
        case disabled
        case noProfile
        case tooShort(sentences: Int)
    }

    let database: AppDatabase
    let settings: AppSettings
    /// LLM profiles, kept current from the database.
    private(set) var profiles: [LLMProfile] = []
    /// Progress of running summaries by session id (absent while a run is waiting or not started).
    private(set) var progress: [UUID: MeetingSummarizer.Progress] = [:]
    /// Sessions with a summary task, including an automatic one still waiting for translations.
    private(set) var busySessions: Set<UUID> = []
    /// Sessions whose automatic summary waits for the meeting's LLM translations to finish.
    private(set) var waitingSessions: Set<UUID> = []
    var errorMessage: String?

    /// Creates the provider for a profile; tests replace it with a fake.
    @ObservationIgnored var makeProvider: (LLMProfile) throws -> any LLMProvider
    @ObservationIgnored private var tasks: [UUID: (token: Int, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var nextToken = 0
    @ObservationIgnored private var observation: Task<Void, Never>?
    private let logger = Logger(category: "summary")

    init(database: AppDatabase, profileStore: LLMProfileStore, settings: AppSettings) {
        self.database = database
        self.settings = settings
        makeProvider = { try profileStore.provider(for: $0) }
        // Runs cut off when the app last quit can be run again.
        try? database.interruptRunningSummaries()
        profiles = (try? profileStore.profiles()) ?? []
        let observation = ValueObservation.tracking { try LLMProfile.order(Column("createdAt")).fetchAll($0) }
        let writer = database.writer
        self.observation = Task { [weak self] in
            do {
                for try await profiles in observation.values(in: writer) {
                    self?.profiles = profiles
                }
            } catch {}
        }
    }

    // MARK: - Availability

    /// The profile chosen in Settings. "Automatic" follows the translation profile when it is an LLM, else the first
    /// profile; a chosen profile that was deleted also falls back to automatic.
    nonisolated static func resolveProfile(
        choice: SummaryProfileChoice, translation: TranslationEngineChoice, profiles: [LLMProfile]
    ) -> LLMProfile? {
        switch choice {
        case .none: return nil
        case let .profile(id): if let chosen = profiles.first(where: { $0.id == id }) { return chosen }
        case .automatic: break
        }
        if let id = translation.profileID, let profile = profiles.first(where: { $0.id == id }) { return profile }
        return profiles.first
    }

    var profile: LLMProfile? {
        Self.resolveProfile(choice: settings.summaryProfile, translation: settings.translationEngine, profiles: profiles)
    }

    var availability: Availability {
        if settings.summaryProfile == .none {
            return .unavailable(String(localized: "Meeting summaries are turned off in Settings."))
        }
        guard let profile else {
            return .unavailable(String(localized: "Summaries need an LLM service. Add one in Settings → LLM Services."))
        }
        if profile.kind == .appleOnDevice, let reason = AppleOnDeviceProvider.unavailableReason {
            return .unavailable(reason)
        }
        return .available(profile)
    }

    nonisolated static func autoRunDecision(enabled: Bool, profile: LLMProfile?, usableSentences: Int) -> AutoRunDecision {
        guard enabled else { return .disabled }
        guard let profile else { return .noProfile }
        guard usableSentences >= SummaryPrompt.minimumSentencesForAutoRun else { return .tooShort(sentences: usableSentences) }
        return .run(profile)
    }

    // MARK: - Running

    func isBusy(_ sessionId: UUID) -> Bool { busySessions.contains(sessionId) }

    /// Called when listening stops. With "Summarize automatically" on and a profile available, waits for the
    /// meeting's LLM translations to finish (at most `SummaryPrompt.translationWait`) so the model isn't shared with
    /// them, then summarizes in the background. Short meetings are skipped.
    func sessionEnded(_ sessionId: UUID, translationsPending: @escaping @MainActor () -> Bool = { false }) {
        guard settings.autoSummarize, availability.profile != nil else { return }
        start(sessionId) { [weak self] in
            guard let self else { return }
            let deadline = ContinuousClock.now.advanced(by: SummaryPrompt.translationWait)
            self.waitingSessions.insert(sessionId)
            while translationsPending(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(500))
            }
            self.waitingSessions.remove(sessionId)
            let transcript = try await self.loadTranscript(sessionId)
            let decision = Self.autoRunDecision(
                enabled: self.settings.autoSummarize, profile: self.availability.profile, usableSentences: transcript.lines.count
            )
            guard case let .run(profile) = decision else {
                self.logger.info("Skipping the automatic summary: \(String(describing: decision), privacy: .public)")
                return
            }
            await self.run(sessionId, transcript: transcript, profile: profile)
        }
    }

    /// Generates (or regenerates) the summary of a session now, replacing a run already in progress.
    func summarize(_ sessionId: UUID) {
        guard let profile = availability.profile else { return }
        cancel(sessionId)
        start(sessionId) { [weak self] in
            guard let self else { return }
            let transcript = try await self.loadTranscript(sessionId)
            guard !transcript.isEmpty else {
                self.errorMessage = MeetingSummarizer.SummaryError.emptyTranscript.localizedDescription
                return
            }
            await self.run(sessionId, transcript: transcript, profile: profile)
        }
    }

    func cancel(_ sessionId: UUID) {
        tasks.removeValue(forKey: sessionId)?.task.cancel()
        busySessions.remove(sessionId)
        waitingSessions.remove(sessionId)
        progress[sessionId] = nil
    }

    /// Waits for the task of a session to finish (tests).
    func wait(for sessionId: UUID) async {
        await tasks[sessionId]?.task.value
    }

    private func start(_ sessionId: UUID, _ body: @escaping @MainActor () async throws -> Void) {
        nextToken += 1
        let token = nextToken
        busySessions.insert(sessionId)
        let task = Task { [weak self] in
            do {
                try await body()
            } catch is CancellationError {
            } catch {
                self?.logger.error("Summary failed: \(error.localizedDescription, privacy: .public)")
            }
            guard let self, self.tasks[sessionId]?.token == token else { return }
            self.tasks[sessionId] = nil
            self.busySessions.remove(sessionId)
            self.progress[sessionId] = nil
        }
        tasks[sessionId] = (token, task)
    }

    private func loadTranscript(_ sessionId: UUID) async throws -> SummaryTranscript {
        // The write queue is serial: this empty write runs after the session's last queued sentences and its end.
        try await database.writer.write { _ in }
        let lines = try await database.writer.read { try AppDatabase.transcript($0, sessionId: sessionId) }
        return SummaryTranscript(lines: lines)
    }

    private func run(_ sessionId: UUID, transcript: SummaryTranscript, profile: LLMProfile) async {
        let target = settings.target.code
        let record = MeetingSummaryRecord(
            id: UUID(), sessionId: sessionId, createdAt: Date(), finishedAt: nil, status: .running, error: nil,
            profileId: profile.id, profileName: profile.name, model: profile.effectiveModel, language: target,
            promptVersion: SummaryPrompt.version, chunkCount: nil, overview: nil, content: nil
        )
        let database = database
        do {
            try await database.beginSummary(record)
            let summarizer = MeetingSummarizer(provider: try makeProvider(profile), configuration: .init(
                languageName: LLMTranslator.englishName(for: target),
                budget: SummaryPrompt.budget(for: profile)
            ))
            let token = tasks[sessionId]?.token
            let output = try await summarizer.summarize(transcript) { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.tasks[sessionId]?.token == token else { return }
                    self.progress[sessionId] = progress
                }
            }
            try Task.checkCancellation()
            try await database.finishSummary(
                id: record.id, sessionId: sessionId, overview: output.overview, content: output.content, chunkCount: output.chunkCount
            )
        } catch {
            let message = error is CancellationError || Task.isCancelled
                ? String(localized: "Canceled.")
                : error.localizedDescription
            logger.error("Summary failed: \(message, privacy: .public)")
            // A detached task, so the write isn't cancelled along with this run.
            await Task.detached {
                try? await database.failSummary(id: record.id, error: message)
            }.value
        }
    }
}

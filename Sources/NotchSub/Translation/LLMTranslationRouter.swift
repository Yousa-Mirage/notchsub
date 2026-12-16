import Foundation
import os

/// Sends confirmed sentences to the LLM, or tells the caller to use Apple Translation, as `LLMCircuitBreaker` decides.
///
/// When the breaker pauses, the requests already queued or running in `translator` are abandoned, so their sentences fall
/// back right away instead of each waiting for its timeout.
@MainActor
final class LLMTranslationRouter {
    enum Outcome: Equatable {
        case translated(LLMTranslator.Success)
        /// Use Apple Translation: the LLM is paused, or this request failed.
        case fallback
    }

    let translator: LLMTranslator
    /// Whether the service needs the internet. Services on this Mac or the LAN don't, so a lost internet path doesn't pause them.
    let usesInternet: Bool
    private(set) var breaker: LLMCircuitBreaker
    private let now: () -> ContinuousClock.Instant
    private let logger = Logger(subsystem: "com.notchsub.app", category: "llm-translation")
    /// Called on every breaker transition (pause, suspension, resumption).
    var onTransition: ((LLMCircuitBreaker.Transition) -> Void)?

    init(
        translator: LLMTranslator,
        usesInternet: Bool,
        policy: LLMCircuitBreaker.Policy = .standard,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.translator = translator
        self.usesInternet = usesInternet
        breaker = LLMCircuitBreaker(policy: policy)
        self.now = now
    }

    /// Translates `text` with the LLM unless it is paused. `onPartial` receives streaming text; `completion` is called once.
    func translate(
        _ text: String,
        onPartial: @escaping @MainActor (String) -> Void,
        completion: @escaping @MainActor (Outcome) -> Void
    ) {
        let route = breaker.route(now: now())
        guard route != .fallback else {
            completion(.fallback)
            return
        }
        let probe = route == .probe
        translator.submit(text) { partial in
            Task { @MainActor in onPartial(partial) }
        } completion: { [weak self] result in
            Task { @MainActor in
                // A router replaced by a new configuration still delivers the result, it just no longer records it.
                self?.record(result, probe: probe)
                switch result {
                case let .success(success): completion(.translated(success))
                case .failure: completion(.fallback)
                }
            }
        }
    }

    /// The system's network path changed (see `NetworkPathMonitor`).
    func networkChanged(available: Bool) {
        // Losing the internet says nothing about a service on this Mac or the LAN; regaining it may still help a LAN one.
        guard usesInternet || available else { return }
        if let transition = breaker.networkChanged(available: available, now: now()) {
            apply(transition)
        }
    }

    private func record(_ result: Result<LLMTranslator.Success, Error>, probe: Bool) {
        let transition: LLMCircuitBreaker.Transition?
        switch result {
        case let .success(success) where success.fromCache:
            // A cached translation says nothing about the service.
            breaker.recordNeutral(probe: probe)
            transition = nil
        case .success:
            transition = breaker.recordSuccess(probe: probe)
        case let .failure(error):
            transition = breaker.recordFailure(error, probe: probe, now: now())
        }
        if let transition { apply(transition) }
    }

    private func apply(_ transition: LLMCircuitBreaker.Transition) {
        logger.notice("LLM breaker: \(String(describing: transition), privacy: .public) → \(String(describing: self.breaker.state), privacy: .public)")
        switch transition {
        case .paused, .suspended: translator.abandonAll()
        case .resumed: break
        }
        onTransition?(transition)
    }
}

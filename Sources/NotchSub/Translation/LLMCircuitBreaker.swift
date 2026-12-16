import Foundation
import FoundationModels

/// Decides, sentence by sentence, whether LLM translation should be tried or skipped in favor of Apple Translation.
///
/// A circuit breaker with four states:
/// - `closed`: every sentence goes to the LLM. Network-class failures (timeouts, connection errors, 5xx) are counted;
///   `Policy.failureThreshold` consecutive ones open the breaker. Offline errors, 429 and the on-device model being
///   unavailable open it at once.
/// - `open`: sentences go straight to Apple Translation until the cool-down ends (`Retry-After` if the server sent one,
///   otherwise exponential backoff from `Policy.baseCooldown` up to `Policy.maxCooldown`).
/// - `halfOpen`: the next sentence is the probe; the others keep using Apple Translation while it runs. Any answer from the
///   service (even a refusal) closes the breaker; another network-class failure opens it again with a longer cool-down.
/// - `suspended`: a configuration problem (bad key, wrong URL or model, …). Nothing is retried until the configuration
///   changes, which creates a new breaker.
///
/// Pure value type: time is passed in, so tests drive it with a fake clock.
struct LLMCircuitBreaker: Sendable {
    /// Tunables, kept together (stage 8 item 5 moves them into hidden settings).
    struct Policy: Sendable, Equatable {
        /// Consecutive network-class failures (timeouts, connection errors, 5xx) that pause the LLM.
        var failureThreshold = 2
        /// Consecutive rejected requests (HTTP 400, 413, 422, …) taken as a configuration problem.
        var rejectionThreshold = 3
        /// Cool-down after the first trip; doubles with every failed probe.
        var baseCooldown: Duration = .seconds(15)
        var maxCooldown: Duration = .seconds(300)
        /// Bounds applied to a server's `Retry-After`.
        var minRetryAfter: Duration = .seconds(1)
        var maxRetryAfter: Duration = .seconds(600)
        /// While the system reports no network, probe anyway after this long, in case the report is wrong.
        var offlineRecheck: Duration = .seconds(300)

        static let standard = Policy()
    }

    /// Why the LLM is paused (shown in the UI).
    enum PauseReason: Sendable, Equatable {
        /// No network connection.
        case offline
        /// Requests time out.
        case timedOut
        /// The server can't be reached (connection refused, DNS failure, connection lost).
        case unreachable
        /// The service answers with server errors (5xx, error events in the stream).
        case serverError
        /// HTTP 429 or the on-device model's rate limit.
        case rateLimited
        /// The on-device model isn't ready (still downloading, Apple Intelligence turned off).
        case unavailable
    }

    /// How a failed request affects the breaker.
    enum FailureKind: Sendable, Equatable {
        /// Says nothing about the service (cancelled or abandoned request).
        case ignored
        /// The service answered but couldn't translate this sentence (refusal, unreadable or empty output).
        case content
        /// The service rejected the request (HTTP 400, 413, 422, …); repeated rejections mean a configuration problem.
        case rejected
        /// Wrong key, URL or model, unsupported language, …: retrying won't help.
        case configuration
        /// Network-class: pauses after `failureThreshold` consecutive ones, or at once if `immediate`.
        case pause(PauseReason, immediate: Bool, retryAfter: Duration?)
    }

    enum State: Sendable, Equatable {
        case closed
        case open(PauseReason, until: ContinuousClock.Instant)
        /// `probing`: the probe request is in flight.
        case halfOpen(PauseReason, probing: Bool)
        case suspended(String)
    }

    /// What to do with the next sentence.
    enum Route: Sendable, Equatable {
        case llm
        /// Send to the LLM as the probe; report its result with `probe: true`.
        case probe
        case fallback
    }

    /// A change the UI should show.
    enum Transition: Sendable, Equatable {
        /// Pausing, or still paused after a failed probe or for another reason; `retryAfter` is the cool-down, if any.
        case paused(PauseReason, retryAfter: Duration?)
        /// Stopped until the configuration changes; the message explains why.
        case suspended(String)
        case resumed
    }

    let policy: Policy
    private(set) var state: State = .closed
    private(set) var consecutiveFailures = 0
    private(set) var consecutiveRejections = 0
    /// Trips since the breaker last closed; sets the backoff.
    private(set) var trips = 0

    init(policy: Policy = .standard) {
        self.policy = policy
    }

    var isPaused: Bool { state != .closed }

    // MARK: - Routing

    mutating func route(now: ContinuousClock.Instant) -> Route {
        switch state {
        case .closed:
            return .llm
        case let .open(reason, until):
            guard now >= until else { return .fallback }
            state = .halfOpen(reason, probing: true)
            return .probe
        case let .halfOpen(reason, probing):
            guard !probing else { return .fallback }
            state = .halfOpen(reason, probing: true)
            return .probe
        case .suspended:
            return .fallback
        }
    }

    // MARK: - Results

    mutating func recordSuccess(probe: Bool) -> Transition? {
        consecutiveFailures = 0
        consecutiveRejections = 0
        switch state {
        case .closed, .suspended:
            return nil
        case .open, .halfOpen:
            // Even a late success from a request started before the trip shows the service works.
            close()
            return .resumed
        }
    }

    /// A result that says nothing about the service (cancelled, abandoned, or served from the cache).
    mutating func recordNeutral(probe: Bool) {
        if probe, case let .halfOpen(reason, true) = state {
            // Let the next sentence probe instead.
            state = .halfOpen(reason, probing: false)
        }
    }

    mutating func recordFailure(_ error: Error, probe: Bool, now: ContinuousClock.Instant) -> Transition? {
        recordFailure(kind: Self.classify(error), message: error.localizedDescription, probe: probe, now: now)
    }

    mutating func recordFailure(kind: FailureKind, message: String, probe: Bool, now: ContinuousClock.Instant) -> Transition? {
        if case .suspended = state { return nil }
        switch kind {
        case .ignored:
            recordNeutral(probe: probe)
            return nil
        case .content:
            // The service is reachable; only this sentence failed.
            return recordSuccess(probe: probe)
        case .rejected:
            let rejections = consecutiveRejections + 1
            let transition = recordSuccess(probe: probe)
            consecutiveRejections = rejections
            guard rejections >= policy.rejectionThreshold else { return transition }
            return suspend(message)
        case .configuration:
            return suspend(message)
        case let .pause(reason, immediate, retryAfter):
            switch state {
            case .closed:
                consecutiveFailures += 1
                guard immediate || retryAfter != nil || consecutiveFailures >= policy.failureThreshold else { return nil }
                return trip(reason, retryAfter: retryAfter, now: now)
            case .halfOpen(_, true) where probe:
                return trip(reason, retryAfter: retryAfter, now: now)
            case .open, .halfOpen, .suspended:
                // A late result from a request started before the trip.
                return nil
            }
        }
    }

    // MARK: - Network path

    /// The system's network path changed. Pass only for services that need the network (not localhost or on-device).
    mutating func networkChanged(available: Bool, now: ContinuousClock.Instant) -> Transition? {
        if available {
            // Connectivity is back: probe with the next sentence instead of waiting out the cool-down. Rate limits, server
            // errors and on-device problems don't depend on the connection, so their cool-downs stay.
            switch state {
            case let .open(reason, _) where Self.dependsOnConnectivity(reason):
                state = .halfOpen(reason, probing: false)
                trips = 0
            case let .halfOpen(reason, _) where Self.dependsOnConnectivity(reason):
                trips = 0
            default:
                break
            }
            return nil
        }
        switch state {
        case .open(.offline, _), .suspended:
            return nil
        case .closed, .open, .halfOpen:
            consecutiveFailures = 0
            state = .open(.offline, until: now + policy.offlineRecheck)
            return .paused(.offline, retryAfter: nil)
        }
    }

    private static func dependsOnConnectivity(_ reason: PauseReason) -> Bool {
        switch reason {
        case .offline, .timedOut, .unreachable: true
        case .serverError, .rateLimited, .unavailable: false
        }
    }

    // MARK: - Transitions

    private mutating func trip(_ reason: PauseReason, retryAfter: Duration?, now: ContinuousClock.Instant) -> Transition {
        trips += 1
        consecutiveFailures = 0
        let cooldown = retryAfter.map { min(max($0, policy.minRetryAfter), policy.maxRetryAfter) } ?? backoff()
        state = .open(reason, until: now + cooldown)
        return .paused(reason, retryAfter: cooldown)
    }

    private func backoff() -> Duration {
        let doublings = min(max(trips - 1, 0), 16)
        return min(policy.baseCooldown * (1 << doublings), policy.maxCooldown)
    }

    private mutating func suspend(_ message: String) -> Transition {
        state = .suspended(message)
        consecutiveFailures = 0
        consecutiveRejections = 0
        return .suspended(message)
    }

    private mutating func close() {
        state = .closed
        trips = 0
    }

    // MARK: - Classification

    /// `date` is the wall-clock time, used to turn a reset date into a wait.
    static func classify(_ error: Error, date: Date = Date()) -> FailureKind {
        if #available(macOS 27.0, *), let error = error as? LanguageModelError {
            return classify(error, date: date)
        }
        switch error {
        case is CancellationError, is LLMTranslator.Abandoned:
            return .ignored
        case let error as LLMError:
            return classify(error)
        case let error as URLError:
            return classify(error)
        case let error as LanguageModelSession.GenerationError:
            return classify(error)
        default:
            return .pause(.serverError, immediate: false, retryAfter: nil)
        }
    }

    static func classify(_ error: LLMError) -> FailureKind {
        switch error {
        case let .http(status, _, retryAfter):
            return classify(status: status, retryAfter: retryAfter.map { .milliseconds(Int(($0 * 1000).rounded())) })
        case .refused, .invalidResponse:
            return .content
        case .invalidConfiguration:
            return .configuration
        case .unavailable:
            return .pause(.unavailable, immediate: true, retryAfter: nil)
        case .timedOut:
            return .pause(.timedOut, immediate: false, retryAfter: nil)
        }
    }

    static func classify(status: Int, retryAfter: Duration?) -> FailureKind {
        switch status {
        case 429:
            return .pause(.rateLimited, immediate: true, retryAfter: retryAfter)
        case 408:
            return .pause(.timedOut, immediate: false, retryAfter: retryAfter)
        case 409, 425:
            return .pause(.serverError, immediate: false, retryAfter: retryAfter)
        // 401/403: bad or missing key; 402: no credit left; 404/405: wrong URL or model.
        case 401, 402, 403, 404, 405:
            return .configuration
        case 400 ..< 500:
            return .rejected
        default:
            // 5xx, and errors reported inside a 200 stream (e.g. Anthropic's `overloaded_error`).
            return .pause(.serverError, immediate: false, retryAfter: retryAfter)
        }
    }

    static func classify(_ error: URLError) -> FailureKind {
        switch error.code {
        case .cancelled:
            return .ignored
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            return .pause(.offline, immediate: true, retryAfter: nil)
        case .timedOut:
            return .pause(.timedOut, immediate: false, retryAfter: nil)
        case .badURL, .unsupportedURL, .userAuthenticationRequired, .userCancelledAuthentication,
             .appTransportSecurityRequiresSecureConnection, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
             .clientCertificateRequired:
            return .configuration
        case .badServerResponse, .cannotParseResponse, .zeroByteResource, .cannotDecodeRawData, .cannotDecodeContentData:
            return .pause(.serverError, immediate: false, retryAfter: nil)
        default:
            // cannotFindHost, cannotConnectToHost (e.g. Ollama not running), dnsLookupFailed, networkConnectionLost,
            // secureConnectionFailed, …
            return .pause(.unreachable, immediate: false, retryAfter: nil)
        }
    }

    /// The on-device model's errors from macOS 27 on.
    @available(macOS 27.0, *)
    static func classify(_ error: LanguageModelError, date: Date) -> FailureKind {
        switch error {
        case let .rateLimited(details):
            let wait = details.resetDate.map { Duration.milliseconds(Int((max(0, $0.timeIntervalSince(date)) * 1000).rounded())) }
            return .pause(.rateLimited, immediate: true, retryAfter: wait)
        case .timeout:
            return .pause(.timedOut, immediate: false, retryAfter: nil)
        case .unsupportedLanguageOrLocale, .unsupportedCapability:
            return .configuration
        default:
            // Guardrails, refusals, context size, unsupported content: this sentence only.
            return .content
        }
    }

    /// The on-device model's errors on macOS 26.
    static func classify(_ error: LanguageModelSession.GenerationError) -> FailureKind {
        switch error {
        case .rateLimited, .concurrentRequests:
            return .pause(.rateLimited, immediate: true, retryAfter: nil)
        case .assetsUnavailable:
            return .pause(.unavailable, immediate: true, retryAfter: nil)
        case .unsupportedLanguageOrLocale:
            return .configuration
        default:
            // Guardrails, refusals, context window, decoding: this sentence only.
            return .content
        }
    }
}

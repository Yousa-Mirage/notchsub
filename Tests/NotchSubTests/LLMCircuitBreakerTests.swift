import Foundation
import FoundationModels
import Testing
@testable import NotchSub

private typealias Breaker = LLMCircuitBreaker

private let t0 = ContinuousClock.now

private func at(_ seconds: Double) -> ContinuousClock.Instant {
    t0 + .milliseconds(Int(seconds * 1000))
}

private let timeout = LLMError.timedOut
private let offline = URLError(.notConnectedToInternet)
private let refused = URLError(.cannotConnectToHost)

@Suite struct LLMCircuitBreakerTests {
    // MARK: Tripping

    @Test func closedRoutesToLLMAndSingleTimeoutDoesNotTrip() {
        var breaker = Breaker()
        #expect(breaker.route(now: at(0)) == .llm)
        #expect(breaker.recordFailure(timeout, probe: false, now: at(10)) == nil)
        #expect(breaker.state == .closed)
        #expect(breaker.route(now: at(10)) == .llm)
    }

    @Test func consecutiveTimeoutsTripWithBaseCooldown() {
        var breaker = Breaker()
        _ = breaker.recordFailure(timeout, probe: false, now: at(10))
        let transition = breaker.recordFailure(timeout, probe: false, now: at(20))
        #expect(transition == .paused(.timedOut, retryAfter: .seconds(15)))
        #expect(breaker.state == .open(.timedOut, until: at(35)))
        #expect(breaker.route(now: at(21)) == .fallback)
        #expect(breaker.route(now: at(34.9)) == .fallback)
    }

    @Test func successInBetweenResetsTheCount() {
        var breaker = Breaker()
        _ = breaker.recordFailure(timeout, probe: false, now: at(10))
        #expect(breaker.recordSuccess(probe: false) == nil)
        #expect(breaker.recordFailure(timeout, probe: false, now: at(20)) == nil)
        #expect(breaker.state == .closed)
    }

    @Test func offlineErrorTripsImmediately() {
        var breaker = Breaker()
        #expect(breaker.recordFailure(offline, probe: false, now: at(1)) == .paused(.offline, retryAfter: .seconds(15)))
        #expect(breaker.route(now: at(2)) == .fallback)
    }

    @Test func connectionRefusedTripsAfterThreshold() {
        // E.g. Ollama not running.
        var breaker = Breaker()
        #expect(breaker.recordFailure(refused, probe: false, now: at(1)) == nil)
        #expect(breaker.recordFailure(refused, probe: false, now: at(2)) == .paused(.unreachable, retryAfter: .seconds(15)))
    }

    @Test func serverErrorsTripAfterThreshold() {
        var breaker = Breaker()
        let error = LLMError.http(status: 502, message: "Bad Gateway")
        #expect(breaker.recordFailure(error, probe: false, now: at(1)) == nil)
        #expect(breaker.recordFailure(error, probe: false, now: at(2)) == .paused(.serverError, retryAfter: .seconds(15)))
    }

    // MARK: Rate limits

    @Test func rateLimitTripsImmediatelyAndHonorsRetryAfter() {
        var breaker = Breaker()
        let error = LLMError.http(status: 429, message: "Slow down", retryAfter: 42)
        #expect(breaker.recordFailure(error, probe: false, now: at(0)) == .paused(.rateLimited, retryAfter: .seconds(42)))
        #expect(breaker.route(now: at(41)) == .fallback)
        #expect(breaker.route(now: at(42)) == .probe)
    }

    @Test func rateLimitWithoutRetryAfterUsesBackoff() {
        var breaker = Breaker()
        #expect(breaker.recordFailure(LLMError.http(status: 429, message: ""), probe: false, now: at(0))
            == .paused(.rateLimited, retryAfter: .seconds(15)))
    }

    @Test func retryAfterIsClamped() {
        var breaker = Breaker()
        _ = breaker.recordFailure(LLMError.http(status: 429, message: "", retryAfter: 86400), probe: false, now: at(0))
        #expect(breaker.state == .open(.rateLimited, until: at(600)))

        var short = Breaker()
        _ = short.recordFailure(LLMError.http(status: 429, message: "", retryAfter: 0), probe: false, now: at(0))
        #expect(short.state == .open(.rateLimited, until: at(1)))
    }

    @Test func serviceUnavailableWithRetryAfterTripsImmediately() {
        var breaker = Breaker()
        #expect(breaker.recordFailure(LLMError.http(status: 503, message: "", retryAfter: 30), probe: false, now: at(0))
            == .paused(.serverError, retryAfter: .seconds(30)))
    }

    // MARK: Probing

    @Test func cooldownEndsWithASingleProbe() {
        var breaker = Breaker()
        _ = breaker.recordFailure(offline, probe: false, now: at(0))
        #expect(breaker.route(now: at(15)) == .probe)
        #expect(breaker.state == .halfOpen(.offline, probing: true))
        // Other sentences keep using Apple Translation while the probe runs.
        #expect(breaker.route(now: at(16)) == .fallback)
        #expect(breaker.route(now: at(17)) == .fallback)
    }

    @Test func probeSuccessCloses() {
        var breaker = Breaker()
        _ = breaker.recordFailure(offline, probe: false, now: at(0))
        _ = breaker.route(now: at(15))
        #expect(breaker.recordSuccess(probe: true) == .resumed)
        #expect(breaker.state == .closed)
        #expect(breaker.trips == 0)
        #expect(breaker.route(now: at(16)) == .llm)
    }

    @Test func probeFailureReopensWithDoublingBackoffUpToTheCap() {
        var breaker = Breaker()
        _ = breaker.recordFailure(offline, probe: false, now: at(0))
        var now = 15.0
        for expected in [30.0, 60, 120, 240, 300, 300] {
            #expect(breaker.route(now: at(now)) == .probe)
            #expect(breaker.recordFailure(timeout, probe: true, now: at(now)) == .paused(.timedOut, retryAfter: .seconds(expected)))
            #expect(breaker.route(now: at(now + expected - 1)) == .fallback)
            now += expected
        }
        // A success resets the backoff.
        #expect(breaker.route(now: at(now)) == .probe)
        #expect(breaker.recordSuccess(probe: true) == .resumed)
        _ = breaker.recordFailure(offline, probe: false, now: at(now))
        #expect(breaker.state == .open(.offline, until: at(now + 15)))
    }

    @Test func refusalOnProbeShowsTheServiceIsBack() {
        var breaker = Breaker()
        _ = breaker.recordFailure(offline, probe: false, now: at(0))
        _ = breaker.route(now: at(15))
        #expect(breaker.recordFailure(LLMError.refused(nil), probe: true, now: at(16)) == .resumed)
        #expect(breaker.state == .closed)
    }

    @Test func abandonedProbeLetsTheNextSentenceProbe() {
        var breaker = Breaker()
        _ = breaker.recordFailure(offline, probe: false, now: at(0))
        _ = breaker.route(now: at(15))
        #expect(breaker.recordFailure(LLMTranslator.Abandoned(), probe: true, now: at(16)) == nil)
        #expect(breaker.route(now: at(17)) == .probe)
    }

    @Test func lateFailuresWhileOpenAreIgnored() {
        var breaker = Breaker()
        _ = breaker.recordFailure(offline, probe: false, now: at(0))
        let before = breaker.state
        // Requests started before the trip report back; they must not extend the cool-down.
        #expect(breaker.recordFailure(timeout, probe: false, now: at(5)) == nil)
        #expect(breaker.state == before)
        #expect(breaker.trips == 1)
        // A non-probe failure while half-open is ignored too.
        _ = breaker.route(now: at(15))
        #expect(breaker.recordFailure(timeout, probe: false, now: at(16)) == nil)
        #expect(breaker.state == .halfOpen(.offline, probing: true))
    }

    @Test func lateSuccessWhileOpenResumes() {
        var breaker = Breaker()
        _ = breaker.recordFailure(offline, probe: false, now: at(0))
        #expect(breaker.recordSuccess(probe: false) == .resumed)
        #expect(breaker.route(now: at(1)) == .llm)
    }

    // MARK: Configuration errors

    @Test(arguments: [401, 402, 403, 404])
    func configurationErrorsSuspendWithoutRetrying(status: Int) {
        var breaker = Breaker()
        let error = LLMError.http(status: status, message: "nope")
        #expect(breaker.recordFailure(error, probe: false, now: at(0)) == .suspended(error.localizedDescription))
        // No probe, however long we wait.
        #expect(breaker.route(now: at(100_000)) == .fallback)
        #expect(breaker.networkChanged(available: true, now: at(100_001)) == nil)
        #expect(breaker.route(now: at(100_002)) == .fallback)
        // Later results change nothing.
        #expect(breaker.recordSuccess(probe: false) == nil)
        #expect(breaker.recordFailure(offline, probe: false, now: at(100_003)) == nil)
        #expect(breaker.networkChanged(available: false, now: at(100_004)) == nil)
        #expect(breaker.state == .suspended(error.localizedDescription))
    }

    @Test func invalidConfigurationSuspends() {
        var breaker = Breaker()
        let error = LLMError.invalidConfiguration("No API key entered")
        #expect(breaker.recordFailure(error, probe: false, now: at(0)) == .suspended(error.localizedDescription))
    }

    @Test func repeatedRejectionsSuspend() {
        var breaker = Breaker()
        let error = LLMError.http(status: 400, message: "Unsupported parameter: temperature")
        #expect(breaker.recordFailure(error, probe: false, now: at(0)) == nil)
        #expect(breaker.recordFailure(error, probe: false, now: at(1)) == nil)
        #expect(breaker.route(now: at(2)) == .llm)
        #expect(breaker.recordFailure(error, probe: false, now: at(3)) == .suspended(error.localizedDescription))
    }

    @Test func rejectionsSeparatedBySuccessDoNotSuspend() {
        var breaker = Breaker()
        let error = LLMError.http(status: 422, message: "")
        for second in 0 ..< 10 {
            #expect(breaker.recordFailure(error, probe: false, now: at(Double(second))) == nil)
            _ = breaker.recordSuccess(probe: false)
        }
        #expect(breaker.state == .closed)
    }

    @Test func refusalsNeverTrip() {
        var breaker = Breaker()
        for second in 0 ..< 10 {
            #expect(breaker.recordFailure(LLMError.refused(nil), probe: false, now: at(Double(second))) == nil)
        }
        #expect(breaker.state == .closed)
    }

    @Test func refusalResetsTheFailureCount() {
        var breaker = Breaker()
        _ = breaker.recordFailure(timeout, probe: false, now: at(0))
        _ = breaker.recordFailure(LLMError.refused(nil), probe: false, now: at(1))
        #expect(breaker.recordFailure(timeout, probe: false, now: at(2)) == nil)
    }

    // MARK: Network path

    @Test func networkLossPausesAtOnce() {
        var breaker = Breaker()
        #expect(breaker.networkChanged(available: false, now: at(0)) == .paused(.offline, retryAfter: nil))
        #expect(breaker.route(now: at(1)) == .fallback)
        // Repeated reports don't re-announce.
        #expect(breaker.networkChanged(available: false, now: at(2)) == nil)
        // If the report is wrong, probe anyway after a while.
        #expect(breaker.route(now: at(300)) == .probe)
    }

    @Test func networkRestoredProbesWithoutWaitingOutTheCooldown() {
        var breaker = Breaker()
        _ = breaker.recordFailure(timeout, probe: false, now: at(0))
        _ = breaker.recordFailure(timeout, probe: false, now: at(1))
        #expect(breaker.route(now: at(2)) == .fallback)
        #expect(breaker.networkChanged(available: true, now: at(3)) == nil)
        #expect(breaker.route(now: at(3)) == .probe)
        #expect(breaker.route(now: at(3)) == .fallback)
        #expect(breaker.recordSuccess(probe: true) == .resumed)
    }

    @Test func networkRestoredAfterOfflineProbes() {
        var breaker = Breaker()
        _ = breaker.networkChanged(available: false, now: at(0))
        _ = breaker.networkChanged(available: true, now: at(5))
        #expect(breaker.route(now: at(6)) == .probe)
    }

    @Test func networkRestoredResetsBackoff() {
        var breaker = Breaker()
        _ = breaker.recordFailure(offline, probe: false, now: at(0))
        _ = breaker.route(now: at(15))
        _ = breaker.recordFailure(offline, probe: true, now: at(15))  // 30 s cool-down
        _ = breaker.networkChanged(available: true, now: at(20))
        #expect(breaker.route(now: at(20)) == .probe)
        #expect(breaker.recordFailure(offline, probe: true, now: at(21)) == .paused(.offline, retryAfter: .seconds(15)))
    }

    @Test func networkRestoredDoesNotOverrideRateLimits() {
        var breaker = Breaker()
        _ = breaker.recordFailure(LLMError.http(status: 429, message: "", retryAfter: 60), probe: false, now: at(0))
        #expect(breaker.networkChanged(available: true, now: at(1)) == nil)
        #expect(breaker.route(now: at(2)) == .fallback)
        #expect(breaker.route(now: at(60)) == .probe)
    }

    @Test func networkLossDuringProbeReopens() {
        var breaker = Breaker()
        _ = breaker.recordFailure(offline, probe: false, now: at(0))
        _ = breaker.route(now: at(15))
        #expect(breaker.networkChanged(available: false, now: at(16)) == .paused(.offline, retryAfter: nil))
        // The probe then reports back as abandoned or failed: nothing changes.
        #expect(breaker.recordFailure(offline, probe: true, now: at(17)) == nil)
        #expect(breaker.state == .open(.offline, until: at(316)))
    }

    // MARK: Classification

    @Test(arguments: [
        (LLMError.timedOut as Error, LLMCircuitBreaker.FailureKind.pause(.timedOut, immediate: false, retryAfter: nil)),
        (LLMError.refused("x"), .content),
        (LLMError.invalidResponse("x"), .content),
        (LLMError.invalidConfiguration("x"), .configuration),
        (LLMError.unavailable("x"), .pause(.unavailable, immediate: true, retryAfter: nil)),
        (LLMError.http(status: 200, message: "Overloaded"), .pause(.serverError, immediate: false, retryAfter: nil)),
        (LLMError.http(status: 408, message: ""), .pause(.timedOut, immediate: false, retryAfter: nil)),
        (LLMError.http(status: 413, message: ""), .rejected),
        (LLMError.http(status: 429, message: "", retryAfter: 1.5), .pause(.rateLimited, immediate: true, retryAfter: .milliseconds(1500))),
        (LLMError.http(status: 529, message: ""), .pause(.serverError, immediate: false, retryAfter: nil)),
        (URLError(.cancelled), .ignored),
        (URLError(.notConnectedToInternet), .pause(.offline, immediate: true, retryAfter: nil)),
        (URLError(.networkConnectionLost), .pause(.unreachable, immediate: false, retryAfter: nil)),
        (URLError(.cannotFindHost), .pause(.unreachable, immediate: false, retryAfter: nil)),
        (URLError(.dnsLookupFailed), .pause(.unreachable, immediate: false, retryAfter: nil)),
        (URLError(.timedOut), .pause(.timedOut, immediate: false, retryAfter: nil)),
        (URLError(.appTransportSecurityRequiresSecureConnection), .configuration),
        (URLError(.serverCertificateUntrusted), .configuration),
        (URLError(.badServerResponse), .pause(.serverError, immediate: false, retryAfter: nil)),
        (CancellationError(), .ignored),
        (LLMTranslator.Abandoned(), .ignored),
        (NSError(domain: "other", code: 1), .pause(.serverError, immediate: false, retryAfter: nil)),
    ])
    func classification(error: Error, expected: LLMCircuitBreaker.FailureKind) {
        #expect(Breaker.classify(error) == expected)
    }

    @Test func onDeviceModelErrorsAreClassified() {
        let context = LanguageModelSession.GenerationError.Context(debugDescription: "test")
        #expect(Breaker.classify(LanguageModelSession.GenerationError.rateLimited(context))
            == .pause(.rateLimited, immediate: true, retryAfter: nil))
        #expect(Breaker.classify(LanguageModelSession.GenerationError.assetsUnavailable(context))
            == .pause(.unavailable, immediate: true, retryAfter: nil))
        #expect(Breaker.classify(LanguageModelSession.GenerationError.unsupportedLanguageOrLocale(context)) == .configuration)
        #expect(Breaker.classify(LanguageModelSession.GenerationError.guardrailViolation(context)) == .content)
        #expect(Breaker.classify(LanguageModelSession.GenerationError.exceededContextWindowSize(context)) == .content)

        if #available(macOS 27.0, *) {
            let now = Date(timeIntervalSince1970: 1_000)
            let limited = LanguageModelError.rateLimited(.init(resetDate: now + 20, debugDescription: "test"))
            #expect(Breaker.classify(limited, date: now) == .pause(.rateLimited, immediate: true, retryAfter: .seconds(20)))
            #expect(Breaker.classify(LanguageModelError.timeout(.init(debugDescription: "test")), date: now)
                == .pause(.timedOut, immediate: false, retryAfter: nil))
        }
    }

    @Test func urlErrorBridgedFromNSErrorIsClassified() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        #expect(Breaker.classify(error) == .pause(.offline, immediate: true, retryAfter: nil))
    }
}

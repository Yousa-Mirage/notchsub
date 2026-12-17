import Testing
@testable import NotchSub

@Suite struct SilentStartDetectorTests {
    private func tick(_ now: Double, callbacks: Int = 100, peak: Float = 0) -> CaptureWatchdog.Tick {
        .init(now: now, callbacks: callbacks, peak: peak)
    }

    @Test func digitalSilenceWhileAnotherAppPlaysSuggestsADeniedPermission() {
        var detector = SilentStartDetector(timeout: 8, now: 0)
        detector.captureStarted(at: 0)
        for second in 1 ... 7 {
            #expect(detector.tick(tick(Double(second)), outputRunning: { true }) == .none)
        }
        #expect(detector.tick(tick(8), outputRunning: { true }) == .suspectDenied)
        // Told once.
        #expect(detector.tick(tick(9), outputRunning: { true }) == .none)
        // Sound arrives: withdraw it, and never suspect again.
        #expect(detector.tick(tick(10, peak: 0.01), outputRunning: { true }) == .heard)
        #expect(detector.hasHeardSound)
        for second in 11 ... 40 {
            #expect(detector.tick(tick(Double(second)), outputRunning: { true }) == .none)
        }
    }

    @Test func silenceWithNothingPlayingIsExpected() {
        var detector = SilentStartDetector(timeout: 8, now: 0)
        detector.captureStarted(at: 0)
        for second in 1 ... 20 {
            #expect(detector.tick(tick(Double(second)), outputRunning: { false }) == .none)
        }
        // Playback starts (it is seen at the tick ending the interval 20…21): the timeout counts from then.
        for second in 21 ... 27 {
            #expect(detector.tick(tick(Double(second)), outputRunning: { true }) == .none)
        }
        #expect(detector.tick(tick(28), outputRunning: { true }) == .suspectDenied)
    }

    @Test func noCallbacksCountAsSilenceToo() {
        var detector = SilentStartDetector(timeout: 2, now: 0)
        detector.captureStarted(at: 0)
        #expect(detector.tick(tick(1, callbacks: 0), outputRunning: { true }) == .none)
        #expect(detector.tick(tick(2, callbacks: 0), outputRunning: { true }) == .suspectDenied)
    }

    @Test func theOutputIsNotQueriedOnceSoundWasHeard() {
        var detector = SilentStartDetector(timeout: 2, now: 0)
        detector.captureStarted(at: 0)
        _ = detector.tick(tick(1, peak: 0.2), outputRunning: { true })
        var asked = false
        _ = detector.tick(tick(2), outputRunning: {
            asked = true
            return true
        })
        #expect(!asked)
    }

    @Test func aNewListeningRunMayTellAgain() {
        var detector = SilentStartDetector(timeout: 2, now: 0)
        detector.captureStarted(at: 0)
        _ = detector.tick(tick(1), outputRunning: { true })
        #expect(detector.tick(tick(2), outputRunning: { true }) == .suspectDenied)
        detector.listeningStarted()
        detector.captureStarted(at: 10)
        #expect(detector.tick(tick(11), outputRunning: { true }) == .none)
        #expect(detector.tick(tick(12), outputRunning: { true }) == .suspectDenied)
    }
}

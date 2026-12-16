import Foundation
import Testing
@testable import NotchSub

@Suite struct CaptureWatchdogTests {
    private static let tunables = CaptureTunables(
        watchdogInterval: 1, silenceLevel: 1e-5, silenceTimeout: 10, stallTimeout: 3,
        rebuildBackoff: 20, rebuildBackoffMax: 60
    )

    /// Drives a watchdog with one tick per second.
    private struct Driver {
        var watchdog = CaptureWatchdog(tunables: CaptureWatchdogTests.tunables, now: 0)
        var now: TimeInterval = 0
        /// How often the "is another app playing" signal was read.
        var outputQueries = 0

        /// Advances `seconds` ticks; returns the non-`.none` actions with their tick time.
        mutating func run(
            _ seconds: Int, callbacks: Int = 100, peak: Float = 0, outputRunning: Bool = true
        ) -> [(TimeInterval, CaptureWatchdog.Action)] {
            var actions: [(TimeInterval, CaptureWatchdog.Action)] = []
            for _ in 0 ..< seconds {
                now += 1
                var queried = 0
                let action = watchdog.tick(.init(now: now, callbacks: callbacks, peak: peak)) {
                    queried += 1
                    return outputRunning
                }
                outputQueries += queried
                if action != .none { actions.append((now, action)) }
            }
            return actions
        }

        /// The caller rebuilt the capture.
        mutating func restarted() {
            watchdog.captureStarted(at: now)
        }
    }

    @Test func silenceWithNothingPlayingIsNormal() {
        var driver = Driver()
        #expect(driver.run(600, peak: 0, outputRunning: false).isEmpty)
        // Not even callbacks: a capture idling while nothing plays is not worth a rebuild either.
        #expect(driver.run(600, callbacks: 0, outputRunning: false).isEmpty)
    }

    @Test func soundNeverTriggersAndSkipsTheOutputQuery() {
        var driver = Driver()
        #expect(driver.run(600, peak: 0.05).isEmpty)
        #expect(driver.outputQueries == 0)
    }

    @Test func silenceWhileAnotherAppPlaysRebuildsAfterTheTimeout() {
        var driver = Driver()
        let actions = driver.run(10, peak: 0)
        #expect(actions.count == 1)
        #expect(actions.first?.0 == 10)
        #expect(actions.first?.1 == .rebuild(.silent, notify: false))
    }

    @Test func nearZeroLevelCountsAsSilence() {
        var driver = Driver()
        #expect(driver.run(10, peak: 1e-6).map(\.1) == [.rebuild(.silent, notify: false)])
    }

    @Test func playbackPausingResetsTheSilentStretch() {
        var driver = Driver()
        #expect(driver.run(8, peak: 0).isEmpty)
        // The other app stops its output for a moment: the stretch starts over.
        #expect(driver.run(1, peak: 0, outputRunning: false).isEmpty)
        #expect(driver.run(9, peak: 0).isEmpty)
        #expect(driver.run(1, peak: 0).map(\.1) == [.rebuild(.silent, notify: false)])
    }

    @Test func audibleSoundResetsTheSilentStretch() {
        var driver = Driver()
        #expect(driver.run(9, peak: 0).isEmpty)
        #expect(driver.run(1, peak: 0.01).isEmpty)
        #expect(driver.run(9, peak: 0).isEmpty)
        #expect(driver.run(1, peak: 0).count == 1)
    }

    @Test func missingCallbacksAreDetectedSooner() {
        var driver = Driver()
        let actions = driver.run(5, callbacks: 0)
        #expect(actions.count == 1)
        #expect(actions.first?.0 == 3)
        #expect(actions.first?.1 == .rebuild(.stalled, notify: true))
    }

    @Test func rebuildsBackOffAndNotifyOnce() {
        var driver = Driver()
        var times: [TimeInterval] = []
        var notified = 0
        for _ in 0 ..< 400 {
            for (time, action) in driver.run(1, peak: 0) {
                guard case let .rebuild(_, notify) = action else { continue }
                times.append(time)
                if notify { notified += 1 }
                driver.restarted()
            }
        }
        // Silence timeout 10 s; then each rebuild waits for the backoff (20, 40, 60, 60 … s) and a fresh 10 s stretch.
        #expect(Array(times.prefix(5)) == [10, 30, 70, 130, 190])
        // Silent rebuilds never notify (indistinguishable from a quiet meeting).
        #expect(notified == 0)
        #expect(driver.watchdog.rebuilds == times.count)
    }

    @Test func stallsNotifyOnce() {
        var driver = Driver()
        var notified = 0
        for _ in 0 ..< 200 {
            for (_, action) in driver.run(1, callbacks: 0) {
                guard case let .rebuild(reason, notify) = action else { continue }
                #expect(reason == .stalled)
                if notify { notified += 1 }
                driver.restarted()
            }
        }
        #expect(notified == 1)
    }

    @Test func soundAfterANotifiedRebuildRecoversAndResetsTheBackoff() {
        var driver = Driver()
        #expect(driver.run(5, callbacks: 0).map(\.1) == [.rebuild(.stalled, notify: true)])
        driver.restarted()
        #expect(driver.run(1, peak: 0.02).map(\.1) == [.recovered])
        #expect(driver.watchdog.rebuilds == 0)
        // Recovered only once.
        #expect(driver.run(5, peak: 0.02).isEmpty)
        // A later stall notifies again, without waiting for the old backoff.
        let actions = driver.run(5, callbacks: 0)
        #expect(actions.map(\.1) == [.rebuild(.stalled, notify: true)])
    }

    @Test func restartBeginsANewStretch() {
        var driver = Driver()
        #expect(driver.run(9, peak: 0).isEmpty)
        driver.restarted()
        #expect(driver.run(9, peak: 0).isEmpty)
        #expect(driver.run(1, peak: 0).count == 1)
    }

    @Test func backoffDoublesUpToTheMaximum() {
        let watchdog = CaptureWatchdog(tunables: Self.tunables, now: 0)
        #expect([1, 2, 3, 4, 10].map(watchdog.backoff(afterRebuilds:)) == [20, 40, 60, 60, 60])
    }

    @Test func startDelaysDouble() {
        var tunables = CaptureTunables()
        tunables.restartAttempts = 4
        #expect(tunables.startDelays(initial: 2) == [2, 4, 8, 16])
        tunables.restartAttempts = 0
        #expect(tunables.startDelays(initial: 3) == [3])
    }
}

@Suite struct CaptureLevelMeterTests {
    @Test func drainsCallbacksAndPeak() {
        let meter = CaptureLevelMeter()
        #expect(meter.drain() == (0, 0))
        meter.record(0.01)
        meter.record(0.2)
        meter.record(0.05)
        let drained = meter.drain()
        #expect(drained.callbacks == 3)
        #expect(drained.peak == 0.2)
        #expect(meter.drain() == (0, 0))
    }
}

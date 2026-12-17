import Testing
@testable import NotchSub

@Suite struct LevelCoalescerTests {
    @Test func letsAtMostOneValuePerInterval() {
        // Times that are exact in binary floating point: 16 values per second, 128 callbacks in one second.
        var coalescer = LevelCoalescer(minimumInterval: 1.0 / 16)
        var published: [Float] = []
        for index in 0 ..< 128 {
            if let value = coalescer.offer(Float(index) / 1000, at: Double(index) / 128) { published.append(value) }
        }
        #expect(published.count == 16)
        #expect(published.first == 0)
    }

    @Test func skipsUnchangedValues() {
        var coalescer = LevelCoalescer(minimumInterval: 0.05)
        #expect(coalescer.offer(0.1, at: 0) == 0.1)
        #expect(coalescer.offer(0.1, at: 1) == nil)
        #expect(coalescer.offer(0.2, at: 1.01) == 0.2)
    }

    @Test func aHeldBackChangeGoesOutWithTheNextCallback() {
        var coalescer = LevelCoalescer(minimumInterval: 0.05)
        #expect(coalescer.offer(0.1, at: 0) == 0.1)
        #expect(coalescer.offer(0.3, at: 0.02) == nil)
        #expect(coalescer.offer(0.3, at: 0.06) == 0.3)
    }

    @Test func quantizedStepsPublishOnlyWhenTheStepChanges() {
        // Five meter steps.
        var coalescer = LevelCoalescer(minimumInterval: 0) { ($0 * 5).rounded(.down) / 5 }
        let published = [0.01, 0.05, 0.15, 0.21, 0.25, 0.39, 0.41].compactMap { level in
            coalescer.offer(Float(level), at: 0)
        }
        #expect(published == [0, 0.2, 0.4])
    }

    @Test func silenceResetsToZeroOnceAndLetsTheNextRunStartAtOnce() {
        var coalescer = LevelCoalescer(minimumInterval: 0.05)
        #expect(coalescer.silence() == nil)
        #expect(coalescer.offer(0.3, at: 10) == 0.3)
        #expect(coalescer.silence() == 0)
        #expect(coalescer.silence() == nil)
        #expect(coalescer.offer(0.3, at: 10.01) == 0.3)
    }
}

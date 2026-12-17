import Testing
@testable import NotchSub

@Suite struct LevelMeterScaleTests {
    @Test func silenceLightsNothing() {
        #expect(LevelMeterScale.litBars(0) == 0)
        #expect(LevelMeterScale.quantize(0) == 0)
        #expect(LevelMeterScale.quantize(-1) == 0)
    }

    @Test func loudLevelsLightEveryBar() {
        #expect(LevelMeterScale.litBars(1) == LevelMeterScale.bars)
        #expect(LevelMeterScale.litBars(0.5) == LevelMeterScale.bars)
    }

    @Test func quantizingKeepsTheStepAndCollapsesItsLevels() {
        // Sweep the RMS range: each level's representative lights the same bars, and all levels of a step share it.
        var representatives: [Int: Float] = [:]
        for step in 0 ... 2000 {
            let level = Float(step) / 2000 * 0.3
            let quantized = LevelMeterScale.quantize(level)
            let lit = LevelMeterScale.litBars(level)
            #expect(LevelMeterScale.litBars(quantized) == lit)
            if let previous = representatives[lit] { #expect(previous == quantized) }
            representatives[lit] = quantized
        }
        #expect(representatives.count == LevelMeterScale.bars + 1)
    }
}

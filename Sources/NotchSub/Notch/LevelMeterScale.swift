import Foundation

/// How the notch's level meter turns an RMS level into lit bars. The capture quantizes its level stream with
/// `quantize`, so the store (and the view) only changes when the number of lit bars changes.
enum LevelMeterScale {
    static let bars = 5

    /// The meter's position (0...1) for an RMS level: a square root curve, so quiet speech still moves it.
    static func normalized(_ level: Float) -> Float {
        min(1, (max(0, level)).squareRoot() * 2.2)
    }

    /// Number of lit bars (0...`bars`): bar `i` is lit when the position is above `i / bars`.
    static func litBars(_ level: Float) -> Int {
        let position = normalized(level) * Float(bars)
        return min(bars, Int(position.rounded(.up)))
    }

    /// A representative level for the meter step `level` falls in (0 for silence), so every level of a step maps
    /// to the same value.
    @Sendable static func quantize(_ level: Float) -> Float {
        let lit = litBars(level)
        guard lit > 0 else { return 0 }
        // The middle of the step (away from its edges, where rounding could tip it into the next one), back on
        // the RMS scale.
        let position = (Float(lit) - 0.5) / Float(bars)
        return (position / 2.2) * (position / 2.2)
    }
}

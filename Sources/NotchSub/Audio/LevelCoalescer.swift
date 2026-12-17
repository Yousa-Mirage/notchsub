import Foundation

/// Thins out a stream of audio levels for the UI: lets a value through at most once per `minimumInterval`, and only
/// when it differs from the last one let through (after `quantize`, e.g. to the steps a meter can show).
///
/// Capture callbacks arrive ~100 times per second and nearly every raw RMS value differs, so without this each one
/// would become a main-actor update. Callbacks keep coming while capturing, so a change held back by the interval
/// goes out with the next callback after it.
struct LevelCoalescer {
    var minimumInterval: TimeInterval
    var quantize: @Sendable (Float) -> Float

    private var lastValue: Float?
    private var lastTime = -TimeInterval.infinity

    init(minimumInterval: TimeInterval = 1.0 / 20, quantize: @escaping @Sendable (Float) -> Float = { $0 }) {
        self.minimumInterval = minimumInterval
        self.quantize = quantize
    }

    /// The value to publish for `level` measured at `time` (seconds, any monotonic origin), or `nil` to skip it.
    mutating func offer(_ level: Float, at time: TimeInterval) -> Float? {
        let value = quantize(level)
        guard value != lastValue, time - lastTime >= minimumInterval else { return nil }
        lastValue = value
        lastTime = time
        return value
    }

    /// The capture stopped: returns 0 if the last published value was not 0 (regardless of the interval), and lets
    /// the first level of the next run through at once.
    mutating func silence() -> Float? {
        lastTime = -.infinity
        guard let lastValue, lastValue != 0 else { return nil }
        self.lastValue = 0
        return 0
    }
}

import Foundation

/// A locked sample buffer written from the audio queue and read by the transcription loop.
///
/// Readers can poll (`snapshot()`, `totalCount()`) or sleep until enough audio has arrived (`waitUntilTotal(reaches:)`).
final class SampleBuffer: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let target: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var samples: [Float] = []
    /// Total number of samples appended so far (used to tell whether new audio has arrived).
    private var totalAppended = 0
    private let maxSamples: Int
    /// Readers sleeping in `waitUntilTotal(reaches:)`.
    private var waiters: [Waiter] = []

    init(maxSeconds: Double = 30, sampleRate: Double = SystemAudioCapture.targetSampleRate) {
        maxSamples = Int(maxSeconds * sampleRate)
    }

    func append(_ newSamples: [Float]) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            samples.append(contentsOf: newSamples)
            totalAppended += newSamples.count
            if samples.count > maxSamples {
                samples.removeFirst(samples.count - maxSamples)
            }
            return takeReadyWaiters()
        }
        for continuation in ready { continuation.resume() }
    }

    /// Suspends until `totalCount()` reaches `target` or the task is cancelled, so a reader can sleep instead of polling.
    /// Returns at once if the target has already been reached.
    func waitUntilTotal(reaches target: Int) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready = lock.withLock { () -> Bool in
                    // A cancellation that came before the waiter was registered found nothing to resume.
                    if totalAppended >= target || Task.isCancelled { return true }
                    waiters.append(Waiter(id: id, target: target, continuation: continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> Waiter? in
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index)
            }
            waiter?.continuation.resume()
        }
    }

    /// Removes and returns the waiters whose target has been reached. Call with the lock held.
    private func takeReadyWaiters() -> [CheckedContinuation<Void, Never>] {
        guard !waiters.isEmpty else { return [] }
        var ready: [CheckedContinuation<Void, Never>] = []
        waiters.removeAll { waiter in
            guard waiter.target <= totalAppended else { return false }
            ready.append(waiter.continuation)
            return true
        }
        return ready
    }

    /// Total number of samples appended so far (`clear()` does not reset it), used to convert to absolute time.
    func totalCount() -> Int {
        lock.withLock { totalAppended }
    }

    func snapshot() -> (samples: [Float], total: Int) {
        lock.withLock { (samples, totalAppended) }
    }

    /// Drops the first `count` samples (the confirmed speech).
    func dropFirst(_ count: Int) {
        lock.withLock { samples.removeFirst(min(max(count, 0), samples.count)) }
    }

    func clear() {
        lock.withLock { samples.removeAll(keepingCapacity: true) }
    }
}

/// Simple energy-based voice activity detector. Sufficient because system audio is digital and clean.
enum EnergyVAD {
    static let frameLength = 480 // 30 ms @ 16 kHz
    static let threshold: Float = 0.006

    private static func frameEnergies(_ samples: [Float]) -> [Float] {
        guard samples.count >= frameLength else { return [] }
        return stride(from: 0, to: samples.count - frameLength + 1, by: frameLength).map { start in
            var sum: Float = 0
            for i in start ..< start + frameLength { sum += samples[i] * samples[i] }
            return sqrt(sum / Float(frameLength))
        }
    }

    /// Is there at least ~150 ms of voiced audio?
    static func hasVoice(_ samples: [Float]) -> Bool {
        frameEnergies(samples).filter { $0 > threshold }.count >= 5
    }

    /// Center (sample index) of the lowest-energy ~90 ms window within the [from, to] second range.
    static func quietestPoint(
        in samples: [Float],
        from: Double,
        to: Double,
        sampleRate: Double = SystemAudioCapture.targetSampleRate
    ) -> Int {
        let energies = frameEnergies(samples)
        let window = 3
        let first = max(0, Int(from * sampleRate) / frameLength)
        let last = min(energies.count - window, Int(to * sampleRate) / frameLength)
        guard first <= last else { return Int(max(0, from) * sampleRate) }
        var best = first
        var bestEnergy = Float.greatestFiniteMagnitude
        for start in first ... last {
            let energy = energies[start ..< start + window].reduce(0, +)
            if energy < bestEnergy {
                bestEnergy = energy
                best = start
            }
        }
        return (best + window / 2) * frameLength + frameLength / 2
    }

    /// Duration of the trailing uninterrupted silence (seconds).
    static func trailingSilence(_ samples: [Float], sampleRate: Double = SystemAudioCapture.targetSampleRate) -> Double {
        let energies = frameEnergies(samples)
        var silentFrames = 0
        for energy in energies.reversed() {
            if energy > threshold { break }
            silentFrames += 1
        }
        return Double(silentFrames * frameLength) / sampleRate
    }
}

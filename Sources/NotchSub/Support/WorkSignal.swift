import Foundation

/// Lets a main-actor loop sleep until there is work, instead of polling.
///
/// `signal()` wakes every waiting loop; a signal sent while no loop waits is kept, so the next `wait()` returns at
/// once and a job queued just before the loop goes to sleep is not missed. A cancelled task stops waiting.
@MainActor
final class WorkSignal {
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var pending = false

    /// Number of loops currently waiting (for tests).
    var waiterCount: Int { waiters.count }

    func signal() {
        guard !waiters.isEmpty else {
            pending = true
            return
        }
        let woken = waiters.values
        waiters.removeAll()
        for continuation in woken { continuation.resume() }
    }

    /// Suspends until `signal()` is called (or was called since the last wait) or the task is cancelled.
    func wait() async {
        if pending {
            pending = false
            return
        }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelWait(id) }
        }
    }

    private func cancelWait(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }
}

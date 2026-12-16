import Foundation

/// A first-come, first-served async mutex. `WhisperEngine` holds it around each inference so two pipelines
/// (system audio and microphone) sharing one model never run WhisperKit concurrently.
///
/// A waiter whose task is cancelled leaves the queue and throws `CancellationError`.
actor TranscriptionGate {
    private var busy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    /// Waits until the gate is free and takes it. Every successful `acquire()` must be paired with `release()`.
    func acquire() async throws {
        guard busy else {
            busy = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enqueue(id, continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func enqueue(_ id: UUID, _ continuation: CheckedContinuation<Void, Error>) {
        // Cancelled before it could wait (the cancellation handler found nothing to remove).
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
        } else {
            waiters.append((id, continuation))
        }
    }

    /// Hands the gate to the longest-waiting caller, or frees it.
    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    /// Runs `body` while holding the gate.
    func withGate<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        do {
            let result = try await body()
            release()
            return result
        } catch {
            release()
            throw error
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

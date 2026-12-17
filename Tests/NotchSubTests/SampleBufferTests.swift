import Foundation
import Testing
@testable import NotchSub

@Suite struct SampleBufferTests {
    @Test func waitReturnsAtOnceWhenTheTargetWasReached() async {
        let buffer = SampleBuffer()
        buffer.append([Float](repeating: 0, count: 100))
        await buffer.waitUntilTotal(reaches: 100)
        await buffer.waitUntilTotal(reaches: 0)
        #expect(buffer.totalCount() == 100)
    }

    @Test func waitResumesOnlyOnceEnoughSamplesArrived() async throws {
        let buffer = SampleBuffer()
        let woke = Flag()
        let waiter = Task {
            await buffer.waitUntilTotal(reaches: 300)
            woke.set()
        }
        try await Task.sleep(for: .milliseconds(20))
        buffer.append([Float](repeating: 0, count: 200))
        try await Task.sleep(for: .milliseconds(20))
        #expect(!woke.isSet)
        buffer.append([Float](repeating: 0, count: 100))
        await waiter.value
        #expect(woke.isSet)
    }

    @Test func clearingDoesNotWakeOrResetTheTarget() async throws {
        let buffer = SampleBuffer()
        buffer.append([Float](repeating: 0, count: 50))
        let woke = Flag()
        let waiter = Task {
            await buffer.waitUntilTotal(reaches: 100)
            woke.set()
        }
        try await Task.sleep(for: .milliseconds(20))
        buffer.clear()
        buffer.dropFirst(10)
        try await Task.sleep(for: .milliseconds(20))
        #expect(!woke.isSet)
        buffer.append([Float](repeating: 0, count: 50))
        await waiter.value
        #expect(woke.isSet)
    }

    @Test func cancellationEndsTheWait() async {
        let buffer = SampleBuffer()
        let waiter = Task { await buffer.waitUntilTotal(reaches: 1_000_000) }
        waiter.cancel()
        await waiter.value
        // A wait that starts in an already cancelled task returns too.
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await buffer.waitUntilTotal(reaches: 1_000_000)
        }
        await cancelled.value
    }

    @Test func severalWaitersWakeInAnyOrder() async {
        let buffer = SampleBuffer()
        await withTaskGroup(of: Void.self) { group in
            for target in [10, 20, 30] {
                group.addTask { await buffer.waitUntilTotal(reaches: target) }
            }
            group.addTask {
                for _ in 0 ..< 3 {
                    try? await Task.sleep(for: .milliseconds(5))
                    buffer.append([Float](repeating: 0, count: 10))
                }
            }
        }
        #expect(buffer.totalCount() == 30)
    }
}

/// A thread-safe one-way flag for tests.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

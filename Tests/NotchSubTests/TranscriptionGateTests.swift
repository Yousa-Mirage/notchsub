import Foundation
import Testing
@testable import NotchSub

@Suite struct TranscriptionGateTests {
    /// Counts how many bodies run at the same time.
    private actor Probe {
        var running = 0
        var maxRunning = 0
        var order: [Int] = []
        func enter(_ index: Int) {
            running += 1
            maxRunning = max(maxRunning, running)
            order.append(index)
        }
        func leave() { running -= 1 }
    }

    @Test func runsOneBodyAtATime() async throws {
        let gate = TranscriptionGate()
        let probe = Probe()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0 ..< 6 {
                group.addTask {
                    try await gate.acquire()
                    await probe.enter(index)
                    try? await Task.sleep(for: .milliseconds(10))
                    await probe.leave()
                    await gate.release()
                }
            }
            try await group.waitForAll()
        }
        #expect(await probe.maxRunning == 1)
        #expect(await probe.order.count == 6)
    }

    @Test func cancelledWaiterLeavesTheQueue() async throws {
        let gate = TranscriptionGate()
        try await gate.acquire()
        let waiter = Task { try await gate.acquire() }
        try await Task.sleep(for: .milliseconds(20))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        // The cancelled waiter did not take the gate: after release, a new caller gets it immediately.
        await gate.release()
        try await gate.acquire()
        await gate.release()
    }

    @Test func releaseHandsTheGateOverInArrivalOrder() async throws {
        let gate = TranscriptionGate()
        let probe = Probe()
        try await gate.acquire()
        var tasks: [Task<Void, Error>] = []
        for index in 0 ..< 3 {
            tasks.append(Task {
                try await gate.acquire()
                await probe.enter(index)
                await probe.leave()
                await gate.release()
            })
            // Let each waiter enqueue before the next one starts.
            try await Task.sleep(for: .milliseconds(20))
        }
        await gate.release()
        for task in tasks { try await task.value }
        #expect(await probe.order == [0, 1, 2])
    }
}

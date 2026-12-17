import Testing
@testable import NotchSub

@MainActor
@Suite struct WorkSignalTests {
    @Test func aSignalSentBeforeWaitingIsKept() async {
        let signal = WorkSignal()
        signal.signal()
        await signal.wait()
        #expect(signal.waiterCount == 0)
    }

    @Test func waitSleepsUntilSignalled() async {
        let signal = WorkSignal()
        var woke = false
        let waiter = Task { @MainActor in
            await signal.wait()
            woke = true
        }
        while signal.waiterCount == 0 { await Task.yield() }
        #expect(!woke)
        signal.signal()
        await waiter.value
        #expect(woke)
        #expect(signal.waiterCount == 0)
    }

    @Test func signalWakesEveryWaiter() async {
        let signal = WorkSignal()
        let first = Task { @MainActor in await signal.wait() }
        let second = Task { @MainActor in await signal.wait() }
        while signal.waiterCount < 2 { await Task.yield() }
        signal.signal()
        await first.value
        await second.value
        // Waking waiting loops does not leave a signal behind for the next wait.
        let third = Task { @MainActor in await signal.wait() }
        while signal.waiterCount == 0 { await Task.yield() }
        third.cancel()
        await third.value
    }

    @Test func cancellationEndsTheWait() async {
        let signal = WorkSignal()
        let waiter = Task { @MainActor in await signal.wait() }
        while signal.waiterCount == 0 { await Task.yield() }
        waiter.cancel()
        await waiter.value
        #expect(signal.waiterCount == 0)
    }
}

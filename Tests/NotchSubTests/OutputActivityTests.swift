import Foundation
import Testing
@testable import NotchSub

@Suite struct OutputActivityTests {
    @Test func countsOtherProcessesRunningOutput() {
        let processes = [
            OutputActivity.AudioProcess(pid: 10, bundleID: "us.zoom.xos", isRunningOutput: true),
            OutputActivity.AudioProcess(pid: 11, bundleID: "com.apple.Music", isRunningOutput: false),
            // NotchSub itself runs the output device through its aggregate device.
            OutputActivity.AudioProcess(pid: 42, bundleID: "com.notchsub.app", isRunningOutput: true),
        ]
        #expect(OutputActivity.playing(processes, ownPID: 42).map(\.pid) == [10])
        #expect(OutputActivity.playing(processes, ownPID: 10).map(\.pid) == [42])
    }

    @Test func readsTheSystemWithoutListingItself() {
        // Smoke test against the real audio system: never reports the test process itself.
        let own = "pid \(getpid())"
        #expect(!OutputActivity.playingProcessNames().contains(own))
        _ = OutputActivity.isOtherProcessPlaying()
    }
}

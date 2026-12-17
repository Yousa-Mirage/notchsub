import CoreGraphics
import Testing
@testable import NotchSub

@Suite struct HoverTrackingTests {
    @Test func pollsOnlyWhileActiveWithTheNotchClosed() {
        #expect(HoverTracking.needsPolling(appIsActive: true, isExpanded: false))
        #expect(!HoverTracking.needsPolling(appIsActive: true, isExpanded: true))
        #expect(!HoverTracking.needsPolling(appIsActive: false, isExpanded: false))
        #expect(!HoverTracking.needsPolling(appIsActive: false, isExpanded: true))
    }
}

@MainActor
@Suite struct NotchStateTests {
    @Test func theCollapsedNotchGrowsWingsWhileAMeetingIsOpen() {
        let state = NotchState()
        let idle = state.collapsedSize
        let withWings: CGFloat = idle.width + 2 * NotchState.indicatorWing
        #expect(state.hotZoneExtraWidth == 0)
        for phase in [ListeningPhase.listening, .paused] {
            state.activity = phase
            #expect(state.collapsedSize.width == withWings)
            #expect(state.collapsedSize.height == idle.height)
            #expect(state.hotZoneExtraWidth == NotchState.indicatorWing)
        }
        state.activity = .idle
        #expect(state.collapsedSize == idle)
    }
}

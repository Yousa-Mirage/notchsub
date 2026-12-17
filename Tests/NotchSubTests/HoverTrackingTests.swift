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

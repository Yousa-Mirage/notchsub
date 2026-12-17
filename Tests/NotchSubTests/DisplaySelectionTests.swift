import CoreGraphics
import Testing
@testable import NotchSub

/// Test screens: the built-in notch screen at the origin, an external screen to its right, and another external screen above the built-in one.
private enum Fixture {
    static let builtIn = DisplayInfo(
        uuid: "BUILTIN", name: "Built-in Retina Display",
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
        notchSize: CGSize(width: 185, height: 37), isMain: false
    )
    static let right = DisplayInfo(
        uuid: "RIGHT", name: "DELL U2720Q",
        frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1415),
        notchSize: nil, isMain: true
    )
    static let above = DisplayInfo(
        uuid: "ABOVE", name: "LG UltraFine",
        frame: CGRect(x: 0, y: 982, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 0, y: 982, width: 1920, height: 1080), // menu bar hidden
        notchSize: nil, isMain: false
    )
    static let all = [builtIn, right, above]
}

@Suite struct DisplayModeStorageTests {
    @Test(arguments: [DisplayMode.auto, .followMouse, .fixed("37D8832A-2D66-02CA-B9F7-8F30A301B230")])
    func roundTrip(_ mode: DisplayMode) {
        #expect(DisplayMode(storageValue: mode.storageValue) == mode)
    }

    @Test(arguments: [nil, "", "bogus", "fixed:", "fixed", "Auto"] as [String?])
    func invalidFallsBackToAuto(_ value: String?) {
        #expect(DisplayMode(storageValue: value) == .auto)
    }
}

@Suite struct DisplayResolverTests {
    let mouse = CGPoint(x: 100, y: 100)

    @Test func autoPrefersNotch() {
        #expect(DisplayResolver.resolve(.auto, displays: Fixture.all, mouse: mouse)?.uuid == "BUILTIN")
    }

    @Test func autoWithoutNotchUsesMainThenFirst() {
        #expect(DisplayResolver.resolve(.auto, displays: [Fixture.above, Fixture.right], mouse: mouse)?.uuid == "RIGHT")
        var notMain = Fixture.right
        notMain.isMain = false
        #expect(DisplayResolver.resolve(.auto, displays: [Fixture.above, notMain], mouse: mouse)?.uuid == "ABOVE")
    }

    @Test func noDisplays() {
        for mode in [DisplayMode.auto, .followMouse, .fixed("RIGHT")] {
            #expect(DisplayResolver.resolve(mode, displays: [], mouse: mouse) == nil)
        }
    }

    @Test func fixedConnected() {
        #expect(DisplayResolver.resolve(.fixed("ABOVE"), displays: Fixture.all, mouse: mouse)?.uuid == "ABOVE")
    }

    @Test func fixedDisconnectedFallsBackToAuto() {
        let displays = [Fixture.builtIn, Fixture.above]
        #expect(DisplayResolver.resolve(.fixed("RIGHT"), displays: displays, mouse: mouse)?.uuid == "BUILTIN")
        // Lid closed: only the external screen remains
        #expect(DisplayResolver.resolve(.fixed("BUILTIN"), displays: [Fixture.right], mouse: mouse)?.uuid == "RIGHT")
    }

    @Test func followMouseUsesScreenUnderMouse() {
        let point = CGPoint(x: 2000, y: 700)
        #expect(DisplayResolver.resolve(.followMouse, displays: Fixture.all, mouse: point)?.uuid == "RIGHT")
    }

    @Test func followMouseTopEdge() {
        // Mouse at the top row of the built-in screen: y == maxY == the minY of the external screen above, which should count as the built-in screen.
        let point = CGPoint(x: 756, y: 982)
        #expect(DisplayResolver.resolve(.followMouse, displays: Fixture.all, mouse: point)?.uuid == "BUILTIN")
        // The top edge of the topmost screen must also be selectable
        let top = CGPoint(x: 960, y: 2062)
        #expect(DisplayResolver.resolve(.followMouse, displays: Fixture.all, mouse: top)?.uuid == "ABOVE")
    }

    @Test func followMouseKeepsCurrentWhileConnected() {
        let point = CGPoint(x: 2000, y: 700)
        let resolved = DisplayResolver.resolve(.followMouse, displays: Fixture.all, mouse: point, current: "ABOVE")
        #expect(resolved?.uuid == "ABOVE")
        // The current screen was unplugged: fall back to the screen under the mouse
        let fallback = DisplayResolver.resolve(.followMouse, displays: [Fixture.builtIn, Fixture.right], mouse: point, current: "ABOVE")
        #expect(fallback?.uuid == "RIGHT")
    }

    @Test func followMouseOutsideAllScreensFallsBackToAuto() {
        let point = CGPoint(x: -500, y: -500)
        #expect(DisplayResolver.resolve(.followMouse, displays: Fixture.all, mouse: point)?.uuid == "BUILTIN")
    }
}

@Suite struct NotchGeometryTests {
    @Test func notchScreen() {
        let geometry = NotchGeometry(display: Fixture.builtIn)
        #expect(geometry.hasNotch)
        #expect(geometry.notchSize == CGSize(width: 185, height: 37))
        #expect(geometry.screenFrame == Fixture.builtIn.frame)
    }

    @Test func fakeNotchUsesMenuBarHeight() {
        let geometry = NotchGeometry(display: Fixture.right)
        #expect(!geometry.hasNotch)
        #expect(geometry.notchSize == CGSize(width: 180, height: 25))
    }

    @Test func fakeNotchWithHiddenMenuBar() {
        let geometry = NotchGeometry(display: Fixture.above)
        #expect(geometry.notchSize == CGSize(width: 180, height: 24))
    }

    @Test func hotZoneIncludesTopEdge() {
        let geometry = NotchGeometry(display: Fixture.right)
        let midX = Fixture.right.frame.midX
        #expect(geometry.hotZoneContains(CGPoint(x: midX, y: 1440)))
        #expect(geometry.hotZoneContains(CGPoint(x: midX, y: 1430)))
        #expect(!geometry.hotZoneContains(CGPoint(x: midX, y: 1400)))
        #expect(!geometry.hotZoneContains(CGPoint(x: midX + 200, y: 1440)))
    }

    @Test func theCollapsedNotchsWingsWidenTheHotZone() {
        let geometry = NotchGeometry(display: Fixture.right)
        let edge = Fixture.right.frame.midX + geometry.notchSize.width / 2 + 10
        let onWing = CGPoint(x: edge + 15, y: 1440)
        #expect(!geometry.hotZoneContains(onWing))
        #expect(geometry.hotZoneContains(onWing, extraWidth: NotchState.indicatorWing))
    }
}

@Suite struct DisplayChoiceTests {
    @Test func listsConnectedScreensAndMarksNotch() {
        let choices = DisplayChoice.screens(Fixture.all, selected: .auto, savedName: "")
        #expect(choices.map(\.mode) == [.fixed("BUILTIN"), .fixed("RIGHT"), .fixed("ABOVE")])
        #expect(choices[0].title == "Built-in Retina Display (Notch)")
        #expect(choices[1].title == "DELL U2720Q")
    }

    @Test func numbersScreensWithSameName() {
        var twin = Fixture.right
        twin.uuid = "TWIN"
        let choices = DisplayChoice.screens([Fixture.right, twin], selected: .auto, savedName: "")
        #expect(choices.map(\.title) == ["DELL U2720Q 1", "DELL U2720Q 2"])
    }

    @Test func keepsDisconnectedFixedScreen() {
        let choices = DisplayChoice.screens([Fixture.builtIn], selected: .fixed("RIGHT"), savedName: "DELL U2720Q")
        #expect(choices.last == DisplayChoice(mode: .fixed("RIGHT"), title: "DELL U2720Q (Not Connected)"))
        // A connected pinned screen is not listed twice
        let connected = DisplayChoice.screens(Fixture.all, selected: .fixed("RIGHT"), savedName: "DELL U2720Q")
        #expect(connected.count == 3)
    }
}

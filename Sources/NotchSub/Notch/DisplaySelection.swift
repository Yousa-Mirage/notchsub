import AppKit

/// Which screen the subtitle panel is shown on.
enum DisplayMode: Hashable, Sendable {
    /// Prefer a screen with a notch, otherwise the main screen (the original behavior).
    case auto
    /// Follow the screen the mouse is on while expanded; the notch position on every screen can be hovered/clicked to expand.
    case followMouse
    /// Pinned to a specific screen, identified by display UUID. Falls back as `auto` when that screen is offline and returns to it once reconnected.
    case fixed(String)

    /// String stored in UserDefaults: "auto", "followMouse", "fixed:<UUID>".
    var storageValue: String {
        switch self {
        case .auto: "auto"
        case .followMouse: "followMouse"
        case let .fixed(uuid): "fixed:" + uuid
        }
    }

    /// Parses `storageValue`; any unrecognized value is treated as `auto`.
    init(storageValue: String?) {
        switch storageValue {
        case "followMouse": self = .followMouse
        case let value? where value.hasPrefix("fixed:") && value.count > "fixed:".count:
            self = .fixed(String(value.dropFirst("fixed:".count)))
        default: self = .auto
        }
    }
}

/// Description of one screen. Decoupled from NSScreen so the screen-selection logic can be unit tested.
struct DisplayInfo: Equatable, Sendable {
    /// UUID from `CGDisplayCreateUUIDFromDisplayID`. Stable across plugging/unplugging (CGDirectDisplayID is not).
    var uuid: String
    var name: String
    var frame: CGRect
    var visibleFrame: CGRect
    /// Notch size; nil when there is no notch.
    var notchSize: CGSize?
    var isMain: Bool

    var hasNotch: Bool { notchSize != nil }
}

/// Picks a screen for the display mode. A pure function that doesn't touch NSScreen.
enum DisplayResolver {
    /// - Parameters:
    ///   - mouse: Mouse position (global coordinates, same as `NSEvent.mouseLocation`).
    ///   - current: UUID of the screen the panel is currently on. In `followMouse` mode the panel stays put as long as this screen is online,
    ///     so a collapsed or expanding panel doesn't jump around with the mouse; pass nil to re-pick by mouse (when expanding).
    static func resolve(
        _ mode: DisplayMode, displays: [DisplayInfo], mouse: CGPoint, current: String? = nil
    ) -> DisplayInfo? {
        switch mode {
        case .auto:
            return automatic(displays)
        case .followMouse:
            if let current, let display = displays.first(where: { $0.uuid == current }) { return display }
            return display(at: mouse, in: displays) ?? automatic(displays)
        case let .fixed(uuid):
            return displays.first { $0.uuid == uuid } ?? automatic(displays)
        }
    }

    /// Prefer a screen with a notch, then the main screen, then the first screen.
    static func automatic(_ displays: [DisplayInfo]) -> DisplayInfo? {
        displays.first(where: \.hasNotch) ?? displays.first(where: \.isMain) ?? displays.first
    }

    /// The screen the mouse is on.
    ///
    /// `NSEvent.mouseLocation`'s y equals `frame.maxY` on the topmost row of the screen and is slightly greater than `frame.minY` on the bottom row,
    /// so look first with x ∈ [minX, maxX), y ∈ (minY, maxY] (so two vertically adjacent screens sharing an edge are not mixed up),
    /// and widen to closed intervals if nothing is found.
    static func display(at point: CGPoint, in displays: [DisplayInfo]) -> DisplayInfo? {
        displays.first { d in
            point.x >= d.frame.minX && point.x < d.frame.maxX && point.y > d.frame.minY && point.y <= d.frame.maxY
        } ?? displays.first { $0.frame.containsClosed(point) }
    }
}

extension NotchGeometry {
    /// Width of the "fake notch" on screens without a notch.
    static let fakeNotchWidth: CGFloat = 180
    /// Minimum height of the fake notch; used when the menu bar is hidden.
    static let fallbackBarHeight: CGFloat = 24

    init(display: DisplayInfo) {
        if let notch = display.notchSize {
            self.init(screenFrame: display.frame, notchSize: notch, hasNotch: true)
            return
        }
        // Screen without a notch: a fake notch the height of the menu bar. With the menu bar hidden, visibleFrame reaches the top of the screen, the difference is 0, and it falls back to 24.
        let menuBar = display.frame.maxY - display.visibleFrame.maxY
        self.init(
            screenFrame: display.frame,
            notchSize: CGSize(width: Self.fakeNotchWidth, height: max(menuBar, Self.fallbackBarHeight)),
            hasNotch: false
        )
    }

    /// Whether the point lies inside the hot zone. Includes the top edge: when the mouse is at the topmost row of the screen, y equals `frame.maxY`.
    /// - Parameter extraWidth: widens the zone by this much on each side (the collapsed notch's wings).
    func hotZoneContains(_ point: CGPoint, extraWidth: CGFloat = 0) -> Bool {
        hotZone.insetBy(dx: -extraWidth, dy: 0).containsClosed(point)
    }
}

extension CGRect {
    /// Closed-interval version of `contains` (includes the right and top edges).
    func containsClosed(_ point: CGPoint) -> Bool {
        point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }
}

// MARK: - NSScreen

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Screen identifier used for persistence. In rare cases no UUID is available, so fall back to the display ID.
    var displayUUID: String {
        guard let id = displayID else { return "unknown" }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return "id-\(id)" }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// Notch size; nil when there is no notch.
    var notchSize: CGSize? {
        guard safeAreaInsets.top > 0, let left = auxiliaryTopLeftArea, let right = auxiliaryTopRightArea else {
            return nil
        }
        return CGSize(width: frame.width - left.width - right.width, height: safeAreaInsets.top)
    }
}

extension DisplayInfo {
    @MainActor
    init(screen: NSScreen) {
        self.init(
            uuid: screen.displayUUID,
            name: screen.localizedName,
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            notchSize: screen.notchSize,
            isMain: screen == NSScreen.main
        )
    }

    /// All screens currently online.
    @MainActor
    static func connected() -> [DisplayInfo] {
        NSScreen.screens.map(DisplayInfo.init(screen:))
    }
}

extension AppSettings {
    /// Switches the display mode; when a fixed screen is chosen, also records the screen name so the UI can still show it after the screen disconnects.
    func selectDisplay(_ mode: DisplayMode, among displays: [DisplayInfo]) {
        if case let .fixed(uuid) = mode, let display = displays.first(where: { $0.uuid == uuid }) {
            fixedDisplayName = display.name
        }
        displayMode = mode
    }
}

import AppKit
import SwiftUI

/// Positions the panel, tracks the mouse, and opens/closes the pane.
@MainActor
final class NotchWindowController {
    let state = NotchState()
    var onExpand: (() -> Void)?
    var onCollapse: (() -> Void)?
    /// While this returns `true`, clicking outside does not close the pane.
    var shouldStayOpen: () -> Bool = { false }
    /// The current display mode (wired to the settings by AppDelegate). Call `relayout()` after changing it.
    var displayMode: () -> DisplayMode = { .auto }

    private let panel = NotchPanel()
    private var timer: Timer?
    private var clickMonitor: Any?
    /// Cache of online screens, refreshed on every layout; hover detection runs 30 times per second, so there is no need to ask NSScreen each time.
    private var displays: [DisplayInfo] = []
    /// UUID of the screen the panel is currently on.
    private var currentDisplay: String?
    private var fontSize = 17.0
    private var showOriginal = true

    init<Content: View>(content: (NotchState) -> Content) {
        let hosting = FirstMouseHostingView(rootView: content(state))
        hosting.sizingOptions = []
        panel.contentView = hosting

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layout() }
        }
    }

    func show(fontSize: Double, showOriginal: Bool) {
        updateSize(fontSize: fontSize, showOriginal: showOriginal)
        panel.orderFrontRegardless()
        startTracking()
    }

    func updateSize(fontSize: Double, showOriginal: Bool) {
        self.fontSize = fontSize
        self.showOriginal = showOriginal
        layout()
    }

    /// Re-lays out immediately after the display mode changes.
    func relayout() {
        layout()
    }

    /// Picks a screen for the display mode and places the panel. Also called when screens are plugged/unplugged or the resolution changes: if the current screen disappears, move to the fallback screen,
    /// and move back once the fixed screen is reconnected.
    /// - Parameter followingMouse: In `followMouse` mode, pick the screen by mouse position (when expanding); otherwise stay on the current screen.
    private func layout(followingMouse: Bool = false) {
        displays = DisplayInfo.connected()
        guard let display = DisplayResolver.resolve(
            displayMode(), displays: displays, mouse: NSEvent.mouseLocation,
            current: followingMouse ? nil : currentDisplay
        ) else { return }
        place(on: display)
    }

    private func place(on display: DisplayInfo) {
        currentDisplay = display.uuid
        let geometry = NotchGeometry(display: display)
        if state.geometry != geometry { state.geometry = geometry }
        // The expanded size depends on the notch size, so recompute after switching screens.
        state.expandedSize = NotchState.expandedSize(
            notch: geometry.notchSize, fontSize: fontSize, showOriginal: showOriginal
        )
        let size = state.expandedSize
        let screen = geometry.screenFrame
        panel.setFrame(
            CGRect(x: screen.midX - size.width / 2, y: screen.maxY - size.height, width: size.width, height: size.height),
            display: true
        )
    }

    // MARK: - Mouse tracking

    private func startTracking() {
        // Click to open: while the panel is closed, clicks go to the menu bar, and the global monitor catches them.
        // (Monitoring mouse clicks does not require accessibility permission.)
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleClick(at: NSEvent.mouseLocation) }
        }

        // Slightly enlarge the notch on hover to show that it is clickable.
        timer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHover() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// In `followMouse` mode the notch position on every screen is a hot zone: returns the screen whose hot zone contains the point. In other modes only the current screen has a hot zone.
    private func otherHotZoneDisplay(at point: CGPoint) -> DisplayInfo? {
        guard displayMode() == .followMouse else { return nil }
        return displays.first { $0.uuid != currentDisplay && NotchGeometry(display: $0).hotZoneContains(point) }
    }

    private func updateHover() {
        let mouse = NSEvent.mouseLocation
        var hovering = false
        if !state.isExpanded {
            if state.geometry.hotZoneContains(mouse) {
                hovering = true
            } else if let display = otherHotZoneDisplay(at: mouse) {
                // Follow mouse: first move the collapsed notch to this screen so the hover effect is visible.
                place(on: display)
                hovering = true
            }
        }
        if state.isHovering != hovering { state.isHovering = hovering }
    }

    private func handleClick(at point: CGPoint) {
        if !state.isExpanded {
            if state.geometry.hotZoneContains(point) || otherHotZoneDisplay(at: point) != nil { expand() }
        } else if let display = otherHotZoneDisplay(at: point) {
            // Follow mouse: when expanding, clicking the notch on another screen moves the panel there.
            place(on: display)
        } else if !panel.frame.contains(point), !shouldStayOpen() {
            collapse(userInitiated: false)
        }
    }

    func expand() {
        guard !state.isExpanded else { return }
        layout(followingMouse: true)
        state.isHovering = false
        state.isExpanded = true
        panel.ignoresMouseEvents = false
        onExpand?()
    }

    func collapse(userInitiated: Bool) {
        guard state.isExpanded else { return }
        state.isExpanded = false
        panel.ignoresMouseEvents = true
        onCollapse?()
    }

    func toggle() {
        state.isExpanded ? collapse(userInitiated: true) : expand()
    }
}

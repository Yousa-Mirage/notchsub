import AppKit
import SwiftUI

/// Positions the panel, tracks the mouse, and opens/closes the pane.
@MainActor
final class NotchWindowController {
    let state = NotchState()
    /// The pane opened (by a click on the notch, the menu, or `expand()`).
    var onExpand: (() -> Void)?
    /// While this returns `true`, clicking outside does not close the pane.
    var shouldStayOpen: () -> Bool = { false }
    /// The display mode, font size and original-text visibility decide where the panel goes and how large it is.
    private let settings: AppSettings
    /// Lays the panel out again when those settings change.
    private var layoutObserver: ChangeObserver<[String]>?

    private let panel = NotchPanel()
    /// Hover polling, only while NotchSub itself is the active app (see `HoverTracking`).
    private var timer: Timer?
    private var clickMonitor: Any?
    private var moveMonitors: [Any] = []
    /// Cache of online screens, refreshed on every layout; hover detection runs on every mouse move, so there is no need to ask NSScreen each time.
    private var displays: [DisplayInfo] = []
    /// UUID of the screen the panel is currently on.
    private var currentDisplay: String?

    init<Content: View>(settings: AppSettings, content: (NotchState) -> Content) {
        self.settings = settings
        let hosting = FirstMouseHostingView(rootView: content(state))
        hosting.sizingOptions = []
        panel.contentView = hosting
        // Escape only hides the pane; listening goes on.
        panel.onEscape = { [weak self] in self?.collapse() }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.layout()
                self?.updateHover()
            }
        }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateHoverPolling() }
            }
        }
        layoutObserver = ChangeObserver({
            [settings.displayMode.storageValue, "\(settings.fontSize)", "\(settings.showOriginal)"]
        }) { [weak self] _ in
            self?.layout()
            // The notch may have moved or resized under a resting pointer.
            self?.updateHover()
        }
    }

    func show() {
        layout()
        panel.orderFrontRegardless()
        startTracking()
    }

    /// Picks a screen for the display mode and places the panel. Also called when screens are plugged/unplugged or the resolution changes: if the current screen disappears, move to the fallback screen,
    /// and move back once the fixed screen is reconnected.
    /// - Parameter followingMouse: In `followMouse` mode, pick the screen by mouse position (when expanding); otherwise stay on the current screen.
    private func layout(followingMouse: Bool = false) {
        displays = DisplayInfo.connected()
        guard let display = DisplayResolver.resolve(
            settings.displayMode, displays: displays, mouse: NSEvent.mouseLocation,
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
            notch: geometry.notchSize, fontSize: settings.fontSize, showOriginal: settings.showOriginal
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

        // Slightly enlarge the notch on hover to show that it is clickable. Hover follows mouse-move events instead of
        // a 30 Hz timer, so nothing runs while the mouse rests. Like clicks, mouse moves can be monitored without
        // accessibility permission. The global monitor sees moves while another app is active (the usual case for an
        // accessory app); the local one sees those delivered to NotchSub.
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        moveMonitors.forEach(NSEvent.removeMonitor)
        moveMonitors = [
            NSEvent.addGlobalMonitorForEvents(matching: moves) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateHover() }
            },
            NSEvent.addLocalMonitorForEvents(matching: moves) { [weak self] event in
                MainActor.assumeIsolated { self?.updateHover() }
                return event
            },
        ].compactMap { $0 }
        updateHoverPolling()
        updateHover()
    }

    /// While NotchSub is the active app (one of its windows is key), the window server sends mouse moves only to
    /// windows that ask for them, so neither monitor sees every move; poll at 30 Hz then, as before.
    private func updateHoverPolling() {
        let poll = HoverTracking.needsPolling(appIsActive: NSApp.isActive, isExpanded: state.isExpanded)
        guard poll != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard poll else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHover() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// In `followMouse` mode the notch position on every screen is a hot zone: returns the screen whose hot zone contains the point. In other modes only the current screen has a hot zone.
    private func otherHotZoneDisplay(at point: CGPoint) -> DisplayInfo? {
        guard settings.displayMode == .followMouse else { return nil }
        return displays.first { $0.uuid != currentDisplay && NotchGeometry(display: $0).hotZoneContains(point) }
    }

    private func updateHover() {
        let mouse = NSEvent.mouseLocation
        var hovering = false
        if !state.isExpanded {
            if state.geometry.hotZoneContains(mouse, extraWidth: state.hotZoneExtraWidth) {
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
            if state.geometry.hotZoneContains(point, extraWidth: state.hotZoneExtraWidth) || otherHotZoneDisplay(at: point) != nil {
                expand()
            }
        } else if let display = otherHotZoneDisplay(at: point) {
            // Follow mouse: when expanding, clicking the notch on another screen moves the panel there.
            place(on: display)
        } else if !panel.frame.contains(point), !shouldStayOpen() {
            collapse()
        }
    }

    func expand() {
        guard !state.isExpanded else { return }
        layout(followingMouse: true)
        state.isHovering = false
        state.isExpanded = true
        panel.ignoresMouseEvents = false
        panel.acceptsKey = true
        updateHoverPolling()
        onExpand?()
    }

    /// Hides the pane. Listening is not affected: the collapsed notch shows that a meeting is open.
    func collapse() {
        guard state.isExpanded else { return }
        state.isExpanded = false
        panel.ignoresMouseEvents = true
        // If a click made the pane key, it stays key until the user clicks another window (AppKit can't hand the
        // keyboard back to another app's window); it can't become key again until it reopens.
        panel.acceptsKey = false
        updateHoverPolling()
        // The mouse may rest on the notch after it closes: show the hover state without waiting for a move.
        updateHover()
    }

    /// Shows the meeting state on the collapsed notch (its wings appear or go).
    func setActivity(_ activity: ListeningPhase) {
        guard state.activity != activity else { return }
        state.activity = activity
        // The hot zone changed under a resting pointer.
        updateHover()
    }
}

/// When hover has to be polled instead of following mouse-move events.
enum HoverTracking {
    /// Polling is needed only while NotchSub is the active app (its own windows get the mouse moves, and only if they
    /// ask for them) and the notch is closed (an open pane shows no hover state).
    static func needsPolling(appIsActive: Bool, isExpanded: Bool) -> Bool {
        appIsActive && !isExpanded
    }
}

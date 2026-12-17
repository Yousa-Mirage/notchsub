import AppKit
import SwiftUI

/// Borderless panel sitting above the menu bar, centered exactly on the notch.
final class NotchPanel: NSPanel {
    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    }

    /// Never key: a click into the notch must not take the keyboard from the app the user is in (e.g. the meeting
    /// app's chat). This is also why Escape can't hide the pane.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // Prevent the system from pushing the window down so it can sit above the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// So that the first click on an inactive panel also reaches the buttons.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Notch dimensions of a screen.
struct NotchGeometry: Equatable {
    var screenFrame: CGRect
    var notchSize: CGSize
    var hasNotch: Bool

    /// Region that triggers expansion on mouse hover.
    var hotZone: CGRect {
        CGRect(
            x: screenFrame.midX - notchSize.width / 2 - 10,
            y: screenFrame.maxY - notchSize.height,
            width: notchSize.width + 20,
            height: notchSize.height
        )
    }
}

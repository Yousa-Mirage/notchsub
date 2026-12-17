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

    /// Set while the pane is open: then a click into it makes it the key window (without activating NotchSub), so
    /// it gets Escape. Closed, it never takes the keyboard from the app the user is in.
    var acceptsKey = false
    /// Escape was pressed while the panel was key.
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == Self.escapeKeyCode, let onEscape {
            onEscape()
            return
        }
        super.sendEvent(event)
    }

    /// `kVK_Escape`.
    static let escapeKeyCode: UInt16 = 0x35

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

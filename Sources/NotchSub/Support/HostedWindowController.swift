import AppKit
import SwiftUI

/// A window that hosts a SwiftUI view. It is created on the first `show()`, kept after closing,
/// and brought back in place (and, with an autosave name, at its saved frame) on the next one.
@MainActor
final class HostedWindowController {
    private var window: NSWindow?
    private let title: String
    private let styleMask: NSWindow.StyleMask
    private let size: NSSize?
    private let autosaveName: String?
    private let makeView: () -> AnyView?

    /// `makeView` returning nil (e.g. the database failed to open) leaves the window unopened.
    init<Content: View>(
        title: String,
        styleMask: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable],
        size: NSSize? = nil,
        autosaveName: String? = nil,
        makeView: @escaping () -> Content?
    ) {
        self.title = title
        self.styleMask = styleMask
        self.size = size
        self.autosaveName = autosaveName
        self.makeView = { makeView().map { AnyView($0) } }
    }

    func show() {
        if window == nil {
            guard let view = makeView() else { return }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = title
            window.styleMask = styleMask
            window.isReleasedWhenClosed = false
            if let size { window.setContentSize(size) }
            window.center()
            if let autosaveName { window.setFrameAutosaveName(autosaveName) }
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }
}

import AppKit
import SwiftUI

/// The tabs of the Settings window, in toolbar order.
enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case subtitles
    case speech
    case translation
    case meetings
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .subtitles: String(localized: "Subtitles")
        case .speech: String(localized: "Speech Recognition")
        case .translation: String(localized: "settings.tab.translation", defaultValue: "Translation")
        case .meetings: String(localized: "Meetings")
        case .about: String(localized: "About")
        }
    }

    /// SF Symbol of the toolbar item.
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .subtitles: "captions.bubble"
        case .speech: "waveform"
        case .translation: "translate"
        case .meetings: "person.2.wave.2"
        case .about: "info.circle"
        }
    }
}

/// The Settings window: a toolbar with one item per tab (like System Settings' panes in older macOS and most Mac
/// apps), each tab a scrolling grouped form. The window has a fixed size; tabs taller than it scroll.
@MainActor
final class SettingsWindowController: NSObject {
    /// Content size of every tab.
    static let contentSize = NSSize(width: 600, height: 560)

    private var window: NSWindow?
    private var tabController: NSTabViewController?
    private let makeTab: (SettingsTab) -> AnyView

    init(makeTab: @escaping (SettingsTab) -> AnyView) {
        self.makeTab = makeTab
    }

    /// Opens the window (at `tab`, or the tab shown last).
    func show(_ tab: SettingsTab? = nil) {
        if window == nil { makeWindow() }
        if let tab, let index = SettingsTab.allCases.firstIndex(of: tab) {
            tabController?.selectedTabViewItemIndex = index
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        tabs.transitionOptions = []
        for tab in SettingsTab.allCases {
            let hosting = NSHostingController(rootView: makeTab(tab))
            // The window keeps one size for every tab; the forms scroll.
            hosting.sizingOptions = []
            hosting.preferredContentSize = Self.contentSize
            hosting.view.frame.size = Self.contentSize
            hosting.title = tab.title
            let item = NSTabViewItem(viewController: hosting)
            item.label = tab.title
            item.identifier = tab.rawValue
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.setContentSize(Self.contentSize)
        window.center()
        tabController = tabs
        self.window = window
    }
}

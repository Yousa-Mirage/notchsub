import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = AppSettings.shared
    private lazy var controller = ListeningController(settings: settings)
    private var notch: NotchWindowController!
    private var settingsWindow: HostedWindowController!
    private var historyWindow: HostedWindowController!
    private var llmServicesWindow: HostedWindowController!
    private var glossaryWindow: HostedWindowController!
    private var llmServices: LLMServicesModel?
    private var statusItem: NSStatusItem!
    private var listenMenuItem: NSMenuItem!
    private var displayMenu: DisplayMenu!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = controller
        let settings = settings

        llmServices = controller.catalog.map { LLMServicesModel(catalog: $0) { settings.target.code } }
        llmServices?.onChange = { controller.translationEngineChanged() }
        let llmServices = llmServices
        llmServicesWindow = HostedWindowController(
            title: String(localized: "LLM Services"), size: NSSize(width: 820, height: 600), autosaveName: "LLMServices"
        ) {
            llmServices.map { LLMServicesView(model: $0) }
        }

        glossaryWindow = HostedWindowController(
            title: String(localized: "Glossary"), styleMask: [.titled, .closable, .resizable],
            size: NSSize(width: 680, height: 420), autosaveName: "Glossary"
        ) {
            controller.database.map { GlossaryView(database: $0) { controller.translationEngineChanged() } }
        }

        settingsWindow = HostedWindowController(title: String(localized: "NotchSub Settings"), styleMask: [.titled, .closable]) { [weak self] in
            SettingsView(
                settings: settings,
                store: controller.store,
                translator: controller.translator,
                catalog: controller.catalog,
                actions: SettingsActions(
                    languagesChanged: { controller.languagesChanged() },
                    translationEngineChanged: { controller.translationEngineChanged() },
                    modelChanged: { controller.loadModel() },
                    appearanceChanged: { self?.notch.relayout() },
                    openLLMServices: { self?.llmServicesWindow.show() },
                    openGlossary: { self?.glossaryWindow.show() }
                )
            )
        }

        historyWindow = HostedWindowController(
            title: String(localized: "Meeting Records"), size: NSSize(width: 900, height: 600), autosaveName: "MeetingHistory"
        ) {
            controller.database.map { database in
                let model = MeetingHistoryModel(database: database, summaries: controller.summaries) { controller.activeSessionId }
                model.start()
                return MeetingHistoryView(model: model)
            }
        }

        notch = NotchWindowController { [unowned self] state in
            NotchRootView(
                state: state,
                store: controller.store,
                settings: settings,
                translator: controller.translator,
                actions: NotchActions(
                    togglePause: { controller.toggleListening() },
                    openSettings: { [weak self] in self?.settingsWindow.show() },
                    // Collapsing stops listening (`onCollapse`).
                    collapse: { [weak self] in self?.notch.collapse() },
                    clear: { controller.store.clearAll() }
                )
            )
        }
        notch.onExpand = { controller.startListening() }
        // Every way of collapsing the pane stops listening: the close button, the notch itself, the menu, and a click
        // outside (which collapses only when `shouldStayOpen` allows it).
        notch.onCollapse = { if controller.store.wantsListening { controller.stopListening() } }
        notch.shouldStayOpen = { settings.keepOpenWhileListening && controller.store.wantsListening }
        notch.displayMode = { settings.displayMode }
        notch.fontSize = { settings.fontSize }
        notch.showOriginal = { settings.showOriginal }
        notch.show()

        setupStatusItem()
        controller.bootstrap()
        // Development: e.g. `open NotchSub.app --args --open` starts with the pane open.
        let launchActions: [String: () -> Void] = [
            "--open": { [notch] in notch?.expand() },
            "--history": { [historyWindow] in historyWindow?.show() },
            "--llm": { [llmServicesWindow] in llmServicesWindow?.show() },
            "--settings": { [settingsWindow] in settingsWindow?.show() },
        ]
        for argument in CommandLine.arguments { launchActions[argument]?() }
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: "NotchSub")

        let menu = NSMenu()
        menu.autoenablesItems = false
        func addItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            return item
        }
        listenMenuItem = addItem(String(localized: "Start Subtitles"), #selector(toggleListening))
        displayMenu = DisplayMenu(settings: settings) { [weak self] in self?.notch.relayout() }
        menu.addItem(displayMenu.item)
        addItem(String(localized: "Meeting Records…"), #selector(openHistory)).isEnabled = controller.database != nil
        _ = addItem(String(localized: "Settings…"), #selector(openSettings), key: ",")
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Quit NotchSub"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        statusItem.menu = menu
    }

    @objc private func toggleListening() {
        if controller.store.wantsListening {
            controller.stopListening()
            // Already stopped, so `onCollapse` doesn't stop again.
            notch.collapse()
        } else {
            // Expanding starts listening (`onExpand`); when the pane is already open (paused), start here.
            notch.expand()
            if !controller.store.wantsListening { controller.startListening() }
        }
    }

    @objc private func openHistory() {
        historyWindow.show()
    }

    @objc private func openSettings() {
        settingsWindow.show()
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        listenMenuItem.title = controller.store.wantsListening ? String(localized: "Stop Subtitles") : String(localized: "Start Subtitles")
    }
}

import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private lazy var services = AppServices()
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
        let services = services
        let settings = services.settings
        let store = services.store
        let listening = services.listening
        let translation = services.translation

        llmServices = services.catalog.map { LLMServicesModel(catalog: $0) { settings.target.code } }
        llmServices?.onChange = { translation.reconfigure() }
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
            services.database.map { GlossaryView(database: $0) { translation.reconfigure() } }
        }

        settingsWindow = HostedWindowController(title: String(localized: "NotchSub Settings"), styleMask: [.titled, .closable]) { [weak self] in
            SettingsView(
                settings: settings,
                store: store,
                translator: services.translator,
                catalog: services.catalog,
                models: services.models,
                speechAssets: services.speechAssets,
                actions: SettingsActions(
                    openLLMServices: { self?.llmServicesWindow.show() },
                    openGlossary: { self?.glossaryWindow.show() }
                )
            )
        }

        historyWindow = HostedWindowController(
            title: String(localized: "Meeting Records"), size: NSSize(width: 900, height: 600), autosaveName: "MeetingHistory"
        ) {
            services.database.map { database in
                let model = MeetingHistoryModel(database: database, summaries: services.summaries) { services.activeSessionId }
                model.start()
                return MeetingHistoryView(model: model)
            }
        }

        notch = NotchWindowController(settings: settings) { [unowned self] state in
            NotchRootView(
                state: state,
                store: store,
                settings: settings,
                translator: services.translator,
                actions: NotchActions(
                    togglePause: { listening.toggleListening() },
                    openSettings: { [weak self] in self?.settingsWindow.show() },
                    // Collapsing stops listening (`onCollapse`).
                    collapse: { [weak self] in self?.notch.collapse() },
                    clear: { store.clearAll() },
                    perform: { [weak self] action in self?.perform(action) }
                )
            )
        }
        notch.onExpand = { listening.startListening() }
        // Every way of collapsing the pane stops listening: the close button, the notch itself, the menu, and a click
        // outside (which collapses only when `shouldStayOpen` allows it).
        notch.onCollapse = { if store.wantsListening { listening.stopListening() } }
        notch.shouldStayOpen = { settings.keepOpenWhileListening && store.wantsListening }
        notch.show()

        NSApp.mainMenu = MainMenu.make(settingsTarget: self, settingsAction: #selector(openSettings))
        setupStatusItem()
        services.start()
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
        displayMenu = DisplayMenu(settings: services.settings)
        menu.addItem(displayMenu.item)
        addItem(String(localized: "Meeting Records…"), #selector(openHistory)).isEnabled = services.database != nil
        _ = addItem(String(localized: "Settings…"), #selector(openSettings), key: ",")
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Quit NotchSub"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        statusItem.menu = menu
    }

    @objc private func toggleListening() {
        if services.store.wantsListening {
            services.listening.stopListening()
            // Already stopped, so `onCollapse` doesn't stop again.
            notch.collapse()
        } else {
            // Expanding starts listening (`onExpand`); when the pane is already open (paused), start here.
            notch.expand()
            if !services.store.wantsListening { services.listening.startListening() }
        }
    }

    /// Performs the action of a notice in the notch.
    private func perform(_ action: NoticeAction) {
        switch action {
        case .openSystemAudioSettings:
            NSWorkspace.shared.open(SystemAudioPermission.settingsURL)
        case .openMicrophoneSettings:
            NSWorkspace.shared.open(MicrophonePermission.settingsURL)
        case .setUpSpeechRecognition:
            settingsWindow.show()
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
        listenMenuItem.title = services.store.wantsListening ? String(localized: "Stop Subtitles") : String(localized: "Start Subtitles")
    }
}

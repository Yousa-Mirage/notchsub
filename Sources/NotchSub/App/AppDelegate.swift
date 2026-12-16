import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = AppSettings.shared
    private lazy var controller = AppController(settings: settings)
    private var notch: NotchWindowController!
    private var settingsWindow: SettingsWindowController!
    private var historyWindow: MeetingHistoryWindowController!
    private var llmServicesWindow: LLMServicesWindowController!
    private var glossaryWindow: GlossaryWindowController!
    private var llmServices: LLMServicesModel?
    private var statusItem: NSStatusItem!
    private var listenMenuItem: NSMenuItem!
    private var displayMenu: DisplayMenu!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = controller
        let settings = settings

        llmServices = controller.profileStore.map(LLMServicesModel.init(store:))
        llmServices?.onChange = { controller.translationEngineChanged() }
        let llmServices = llmServices
        llmServicesWindow = LLMServicesWindowController {
            llmServices.map { AnyView(LLMServicesView(model: $0, targetCode: settings.target.code)) }
        }

        glossaryWindow = GlossaryWindowController {
            controller.database.map { AnyView(GlossaryView(database: $0) { controller.translationEngineChanged() }) }
        }

        settingsWindow = SettingsWindowController { [weak self] in
            AnyView(SettingsView(
                settings: settings,
                store: controller.store,
                translator: controller.translator,
                llmServices: llmServices,
                onLanguagesChanged: { controller.languagesChanged() },
                onTranslationEngineChanged: { controller.translationEngineChanged() },
                openLLMServices: { self?.llmServicesWindow.show() },
                openGlossary: { self?.glossaryWindow.show() },
                onModelChanged: { controller.loadModel() },
                onAppearanceChanged: { self?.notch.updateSize(fontSize: settings.fontSize, showOriginal: settings.showOriginal) }
            ))
        }

        historyWindow = MeetingHistoryWindowController {
            controller.database.map { database in
                MeetingHistoryModel(database: database) { controller.activeSessionId }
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
                    collapse: { [weak self] in
                        controller.stopListening()
                        self?.notch.collapse(userInitiated: true)
                    },
                    clear: { controller.store.clearAll() }
                )
            )
        }
        notch.onExpand = { controller.startListening() }
        notch.onCollapse = {
            if !(settings.keepOpenWhileListening && controller.store.wantsListening) {
                controller.stopListening()
            }
        }
        notch.shouldStayOpen = { settings.keepOpenWhileListening && controller.store.wantsListening }
        notch.displayMode = { settings.displayMode }
        notch.show(fontSize: settings.fontSize, showOriginal: settings.showOriginal)

        setupStatusItem()
        controller.bootstrap()
        // Development: `open NotchSub.app --args --open` starts with the pane open.
        if CommandLine.arguments.contains("--open") { notch.expand() }
        if CommandLine.arguments.contains("--history") { historyWindow.show() }
        if CommandLine.arguments.contains("--llm") { llmServicesWindow.show() }
        if CommandLine.arguments.contains("--settings") { settingsWindow.show() }
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: "NotchSub")

        let menu = NSMenu()
        listenMenuItem = NSMenuItem(title: L("Start Subtitles"), action: #selector(toggleListening), keyEquivalent: "")
        listenMenuItem.target = self
        menu.addItem(listenMenuItem)
        displayMenu = DisplayMenu(settings: settings) { [weak self] in self?.notch.relayout() }
        menu.addItem(displayMenu.item)
        let historyItem = NSMenuItem(title: L("Meeting Records…"), action: #selector(openHistory), keyEquivalent: "")
        historyItem.target = self
        historyItem.isEnabled = controller.database != nil
        menu.autoenablesItems = false
        menu.addItem(historyItem)
        let settingsItem = NSMenuItem(title: L("Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: L("Quit NotchSub"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        statusItem.menu = menu
    }

    @objc private func toggleListening() {
        if controller.store.wantsListening {
            controller.stopListening()
            notch.collapse(userInitiated: false)
        } else {
            notch.expand()
            controller.startListening()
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
        listenMenuItem.title = controller.store.wantsListening ? L("Stop Subtitles") : L("Start Subtitles")
    }
}

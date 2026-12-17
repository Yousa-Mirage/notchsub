import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private lazy var services = AppServices()
    private var notch: NotchWindowController!
    private var settingsWindow: SettingsWindowController!
    private var historyWindow: HostedWindowController!
    private var llmServicesWindow: HostedWindowController!
    private var glossaryWindow: HostedWindowController!
    private var welcomeWindow: HostedWindowController!
    private var welcome: WelcomeModel!
    private var llmServices: LLMServicesModel?
    private var statusItem: NSStatusItem!
    /// Start Subtitles / Pause / Resume.
    private var listenMenuItem: NSMenuItem!
    private var endMeetingMenuItem: NSMenuItem!
    /// Show Subtitles / Hide Subtitles, while a meeting is open.
    private var showHideMenuItem: NSMenuItem!
    private var displayMenu: DisplayMenu!
    /// Follows the meeting state on the collapsed notch and the menu bar icon.
    private var phaseObserver: ChangeObserver<ListeningPhase>?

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
            title: String(localized: "AI Services"), size: NSSize(width: 820, height: 600), autosaveName: "LLMServices"
        ) {
            llmServices.map { LLMServicesView(model: $0) }
        }

        glossaryWindow = HostedWindowController(
            title: String(localized: "Glossary"), styleMask: [.titled, .closable, .resizable],
            size: NSSize(width: 680, height: 420), autosaveName: "Glossary"
        ) {
            services.database.map { GlossaryView(database: $0) { translation.reconfigure() } }
        }

        let settingsContext = SettingsContext(
            settings: settings,
            store: store,
            translator: services.translator,
            catalog: services.catalog,
            models: services.models,
            speechAssets: services.speechAssets,
            hasDatabase: services.database != nil,
            actions: SettingsActions(
                openLLMServices: { [weak self] in self?.llmServicesWindow.show() },
                openGlossary: { [weak self] in self?.glossaryWindow.show() },
                openWelcome: { [weak self] in self?.showWelcome(at: .languages) },
                openMeetingRecords: { [weak self] in self?.historyWindow.show() },
                backUpMeetingRecords: { [weak self] in self?.backUpMeetingRecords() }
            )
        )
        settingsWindow = SettingsWindowController { tab in
            AnyView(SettingsView(tab: tab, context: settingsContext))
        }

        historyWindow = HostedWindowController(
            title: String(localized: "Meeting Records"), size: NSSize(width: 900, height: 600), autosaveName: "MeetingHistory"
        ) {
            services.database.map { database in
                let model = MeetingHistoryModel(
                    database: database, summaries: services.summaries, profiles: { services.catalog?.profiles ?? [] }
                ) { services.activeSessionId }
                model.start()
                return MeetingHistoryView(model: model)
            }
        }

        let welcome = WelcomeModel(
            settings: settings, translator: services.translator, models: services.models, speechAssets: services.speechAssets
        )
        welcome.startSubtitles = { [weak self] in
            self?.welcomeWindow.close()
            self?.startSubtitles()
        }
        self.welcome = welcome
        welcomeWindow = HostedWindowController(
            title: String(localized: "Welcome to NotchSub"), styleMask: [.titled, .closable]
        ) {
            WelcomeView(model: welcome)
        }

        notch = NotchWindowController(settings: settings) { [unowned self] state in
            NotchRootView(
                state: state,
                store: store,
                settings: settings,
                translator: services.translator,
                aiAvailable: services.catalog != nil,
                actions: NotchActions(
                    togglePause: { listening.togglePause() },
                    endMeeting: { [weak self] in self?.endMeeting() },
                    openSettings: { [weak self] tab in self?.settingsWindow.show(tab) },
                    hide: { [weak self] in self?.notch.collapse() },
                    clear: { store.clearAll() },
                    perform: { [weak self] action in self?.perform(action) }
                )
            )
        }
        // Opening the pane when no meeting is open starts one; a paused meeting waits for Resume. Hiding the pane
        // (its button, the notch itself, the menu, or a click outside) doesn't affect listening.
        notch.onExpand = { if store.phase == .idle { listening.startListening() } }
        // While listening, a click outside (e.g. into the meeting app) keeps the subtitles in view unless the user
        // turned that off.
        notch.shouldStayOpen = { settings.keepOpenWhileListening && store.wantsListening }
        notch.show()

        NSApp.mainMenu = MainMenu.make(settingsTarget: self, settingsAction: #selector(openSettings))
        setupStatusItem()
        phaseChanged(store.phase)
        phaseObserver = ChangeObserver({ store.phase }) { [weak self] phase in self?.phaseChanged(phase) }
        services.start()
        showWelcomeIfNeeded()
        // Development: e.g. `open NotchSub.app --args --open` starts with the pane open.
        var launchActions: [String: () -> Void] = [
            "--welcome": { [weak self] in self?.showWelcome(at: .languages) },
            "--open": { [notch] in notch?.expand() },
            "--history": { [historyWindow] in historyWindow?.show() },
            "--llm": { [llmServicesWindow] in llmServicesWindow?.show() },
            "--settings": { [settingsWindow] in settingsWindow?.show() },
        ]
        // `--settings-speech` etc. open Settings at that tab.
        for tab in SettingsTab.allCases {
            launchActions["--settings-\(tab.rawValue)"] = { [settingsWindow] in settingsWindow?.show(tab) }
        }
        for argument in CommandLine.arguments { launchActions[argument]?() }
    }

    // MARK: - Welcome

    /// The first launch opens the welcome window. Installs from before it existed (with meeting records or a
    /// downloaded model) are marked as set up without showing it.
    private func showWelcomeIfNeeded() {
        let settings = services.settings
        guard !settings.setupCompleted else { return }
        if services.isExistingInstall {
            settings.setupCompleted = true
        } else {
            showWelcome(at: .languages)
        }
    }

    private func showWelcome(at step: WelcomeModel.Step) {
        welcome.step = step
        welcomeWindow.show()
    }

    // MARK: - Meeting

    /// Opens the pane and starts (or resumes) listening.
    private func startSubtitles() {
        notch.expand()
        // Expanding starts listening only when idle (`onExpand`); also resume a paused meeting.
        if services.store.phase != .listening { services.listening.startListening() }
    }

    private func endMeeting() {
        services.listening.endMeeting()
        notch.collapse()
    }

    private func phaseChanged(_ phase: ListeningPhase) {
        notch.setActivity(phase)
        updateStatusIcon(phase)
    }

    /// Quitting while a meeting is open ends it (without the summary) and waits briefly for the record to be
    /// written. A crash instead leaves the session open; `closeUnfinishedSessions()` closes it at the next launch.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard services.listening.hasOpenMeeting || services.recorder?.currentSession != nil else { return .terminateNow }
        services.listening.endMeetingForQuit()
        guard let recorder = services.recorder else { return .terminateNow }
        Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await recorder.flush() }
                // Don't hold up quitting if the disk stalls.
                group.addTask { try? await Task.sleep(for: .seconds(3)) }
                await group.next()
                group.cancelAll()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        let menu = NSMenu()
        menu.autoenablesItems = false
        func addItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            return item
        }
        listenMenuItem = addItem(String(localized: "Start Subtitles"), #selector(listenMenuSelected))
        endMeetingMenuItem = addItem(String(localized: "End Meeting"), #selector(endMeetingMenuSelected))
        showHideMenuItem = addItem(String(localized: "Show Subtitles"), #selector(showHideMenuSelected))
        menu.addItem(.separator())
        displayMenu = DisplayMenu(settings: services.settings)
        menu.addItem(displayMenu.item)
        addItem(String(localized: "Meeting Records…"), #selector(openHistory)).isEnabled = services.database != nil
        _ = addItem(String(localized: "Getting Started…"), #selector(openWelcome))
        _ = addItem(String(localized: "Settings…"), #selector(openSettings), key: ",")
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Quit NotchSub"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        statusItem.menu = menu
    }

    /// The menu bar icon follows the meeting state.
    private func updateStatusIcon(_ phase: ListeningPhase) {
        let (symbol, description) = switch phase {
        case .idle: ("captions.bubble", String(localized: "NotchSub"))
        case .listening: ("captions.bubble.fill", String(localized: "NotchSub — listening"))
        case .paused: ("pause.circle", String(localized: "NotchSub — paused"))
        }
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
    }

    /// Start Subtitles (idle), Pause (listening) or Resume (paused).
    @objc private func listenMenuSelected() {
        switch services.store.phase {
        case .idle:
            startSubtitles()
        case .listening:
            services.listening.pauseListening()
        case .paused:
            services.listening.startListening()
        }
    }

    @objc private func endMeetingMenuSelected() {
        endMeeting()
    }

    @objc private func showHideMenuSelected() {
        if notch.state.isExpanded { notch.collapse() } else { notch.expand() }
    }

    @objc private func openHistory() {
        historyWindow.show()
    }

    @objc private func openSettings() {
        settingsWindow.show()
    }

    @objc private func openWelcome() {
        showWelcome(at: .languages)
    }

    private func backUpMeetingRecords() {
        guard let database = services.database else { return }
        do {
            try MeetingHistoryModel.backUp(database)
        } catch {
            NSAlert(error: error).runModal()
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
            showWelcome(at: .speech)
        }
    }

}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        let phase = services.store.phase
        listenMenuItem.title = switch phase {
        case .idle: String(localized: "Start Subtitles")
        case .listening: String(localized: "Pause")
        // "Resume" alone is the model download button's key (translated "resume download").
        case .paused: String(localized: "meeting.resume", defaultValue: "Resume")
        }
        endMeetingMenuItem.isHidden = phase == .idle
        showHideMenuItem.isHidden = phase == .idle
        showHideMenuItem.title = notch.state.isExpanded ? String(localized: "Hide Subtitles") : String(localized: "Show Subtitles")
    }
}

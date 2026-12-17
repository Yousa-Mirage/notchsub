import AppKit

/// The application's main menu. NotchSub is an accessory app, so the menu bar never shows it, but AppKit still
/// looks up key equivalents in it while one of NotchSub's windows is key: without it ⌘C, ⌘V, ⌘X, ⌘A and ⌘Z do
/// nothing in text fields (pasting an API key) and ⌘W doesn't close a window.
///
/// The standard items send their usual actions up the responder chain (`copy:`, `performClose:`, …); only
/// Settings… goes to `target`.
@MainActor
enum MainMenu {
    static func make(settingsTarget target: AnyObject, settingsAction: Selector) -> NSMenu {
        let main = NSMenu()
        main.addItem(submenu(appMenu(settingsTarget: target, settingsAction: settingsAction)))
        main.addItem(submenu(editMenu()))
        main.addItem(submenu(windowMenu()))
        return main
    }

    private static func submenu(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private static func appMenu(settingsTarget target: AnyObject, settingsAction: Selector) -> NSMenu {
        let menu = NSMenu(title: "NotchSub")
        menu.addItem(
            withTitle: String(localized: "About NotchSub"),
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        menu.addItem(.separator())
        let settings = menu.addItem(withTitle: String(localized: "Settings…"), action: settingsAction, keyEquivalent: ",")
        settings.target = target
        menu.addItem(.separator())
        menu.addItem(
            withTitle: String(localized: "Quit NotchSub"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"
        )
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Edit"))
        menu.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = menu.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        menu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        menu.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return menu
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Window"))
        menu.addItem(withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        return menu
    }
}

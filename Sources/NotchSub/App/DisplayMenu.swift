import AppKit

/// The "Show on ▸" submenu in the menu bar. Rebuilt from the currently online screens each time before it opens, checking the current setting.
@MainActor
final class DisplayMenu: NSObject, NSMenuDelegate {
    let item = NSMenuItem(title: String(localized: "Show On"), action: nil, keyEquivalent: "")
    private let settings: AppSettings
    private let onChange: () -> Void
    private var displays: [DisplayInfo] = []

    /// - Parameter onChange: Called after the user changes the option (to re-lay out immediately).
    init(settings: AppSettings, onChange: @escaping () -> Void) {
        self.settings = settings
        self.onChange = onChange
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.submenu = menu
        menuNeedsUpdate(menu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        displays = DisplayInfo.connected()
        let selected = settings.displayMode
        menu.removeAllItems()
        for choice in DisplayChoice.general {
            menu.addItem(makeItem(choice, selected: selected))
        }
        menu.addItem(.separator())
        for choice in DisplayChoice.screens(displays, selected: selected, savedName: settings.fixedDisplayName) {
            menu.addItem(makeItem(choice, selected: selected))
        }
    }

    private func makeItem(_ choice: DisplayChoice, selected: DisplayMode) -> NSMenuItem {
        let item = NSMenuItem(title: choice.title, action: #selector(select(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = choice.mode.storageValue
        item.state = choice.mode == selected ? .on : .off
        return item
    }

    @objc private func select(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        settings.selectDisplay(DisplayMode(storageValue: value), among: displays)
        onChange()
    }
}

import AppKit
import Testing
@testable import NotchSub

@MainActor
@Suite struct MainMenuTests {
    private final class Target: NSObject {
        @objc func openSettings() {}
    }

    /// Every item of the menu and its submenus.
    private func items(of menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in [item] + (item.submenu.map(items) ?? []) }
    }

    @Test func standardShortcutsHaveTheirActions() throws {
        let target = Target()
        let menu = MainMenu.make(settingsTarget: target, settingsAction: #selector(Target.openSettings))
        let all = items(of: menu)
        func item(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem? {
            all.first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers }
        }
        let expected: [(String, NSEvent.ModifierFlags, String)] = [
            ("z", .command, "undo:"),
            ("z", [.command, .shift], "redo:"),
            ("x", .command, "cut:"),
            ("c", .command, "copy:"),
            ("v", .command, "paste:"),
            ("a", .command, "selectAll:"),
            ("w", .command, "performClose:"),
            ("m", .command, "performMiniaturize:"),
            ("q", .command, "terminate:"),
            (",", .command, "openSettings"),
        ]
        for (key, modifiers, action) in expected {
            let found = try #require(item(key, modifiers), "no item for \(key)")
            #expect(found.action.map(NSStringFromSelector) == action)
        }
        #expect(item(",")?.target === target)
        #expect(all.contains { $0.action == #selector(NSApplication.orderFrontStandardAboutPanel(_:)) })
        // App, Edit and Window menus.
        #expect(menu.items.count == 3)
        #expect(menu.items.allSatisfy { $0.submenu != nil })
    }
}

import AppKit
import Combine
import SwiftUI

/// Display-location options shared by the Settings page and the menu bar.
struct DisplayChoice: Identifiable, Equatable {
    let mode: DisplayMode
    let title: String
    var id: String { mode.storageValue }

    /// Auto, follow mouse.
    static var general: [DisplayChoice] {
        [
            DisplayChoice(mode: .auto, title: String(localized: "Automatic")),
            DisplayChoice(mode: .followMouse, title: String(localized: "Follow Mouse")),
        ]
    }

    /// Every online screen (notch screens marked), plus the selected fixed screen if it is not connected.
    static func screens(_ displays: [DisplayInfo], selected: DisplayMode, savedName: String) -> [DisplayChoice] {
        var choices = displays.map { display in
            // Two screens of the same model have the same name; add an index to tell them apart.
            var name = display.name
            let sameName = displays.filter { $0.name == display.name }
            if sameName.count > 1, let index = sameName.firstIndex(of: display) { name += " \(index + 1)" }
            return DisplayChoice(mode: .fixed(display.uuid), title: display.hasNotch ? String(localized: "\(name) (Notch)") : name)
        }
        if case let .fixed(uuid) = selected, !displays.contains(where: { $0.uuid == uuid }) {
            let name = savedName.isEmpty ? String(localized: "Unknown Display") : savedName
            choices.append(DisplayChoice(mode: selected, title: String(localized: "\(name) (Not Connected)")))
        }
        return choices
    }
}

/// The "Display" picker under Appearance in Settings.
struct DisplayPicker: View {
    var settings: AppSettings
    @State private var displays = DisplayInfo.connected()

    var body: some View {
        Picker("Display", selection: Binding(
            get: { settings.displayMode },
            set: { settings.selectDisplay($0, among: displays) }
        )) {
            ForEach(DisplayChoice.general) { Text($0.title).tag($0.mode) }
            Divider()
            ForEach(DisplayChoice.screens(displays, selected: settings.displayMode, savedName: settings.fixedDisplayName)) {
                Text($0.title).tag($0.mode)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            displays = DisplayInfo.connected()
        }
    }
}

import AppKit
import Combine
import SwiftUI

/// 设置页和菜单栏共用的显示位置选项。
struct DisplayChoice: Identifiable, Equatable {
    let mode: DisplayMode
    let title: String
    var id: String { mode.storageValue }

    /// 自动、跟随鼠标。
    static var general: [DisplayChoice] {
        [
            DisplayChoice(mode: .auto, title: L("Automatic")),
            DisplayChoice(mode: .followMouse, title: L("Follow Mouse")),
        ]
    }

    /// 在线的每块屏（标出刘海屏），再加上已选中但未连接的固定屏。
    static func screens(_ displays: [DisplayInfo], selected: DisplayMode, savedName: String) -> [DisplayChoice] {
        var choices = displays.map { display in
            // 两块同型号的屏名字相同，加序号区分。
            var name = display.name
            let sameName = displays.filter { $0.name == display.name }
            if sameName.count > 1, let index = sameName.firstIndex(of: display) { name += " \(index + 1)" }
            return DisplayChoice(mode: .fixed(display.uuid), title: display.hasNotch ? L("%@ (Notch)", name) : name)
        }
        if case let .fixed(uuid) = selected, !displays.contains(where: { $0.uuid == uuid }) {
            let name = savedName.isEmpty ? L("Unknown Display") : savedName
            choices.append(DisplayChoice(mode: selected, title: L("%@ (Not Connected)", name)))
        }
        return choices
    }
}

/// 设置页"外观"里的"显示器"选择。
struct DisplayPicker: View {
    var settings: AppSettings
    @State private var displays = DisplayInfo.connected()

    var body: some View {
        Picker(L("Display"), selection: Binding(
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

import AppKit

/// 字幕面板显示在哪块屏幕上。
enum DisplayMode: Hashable, Sendable {
    /// 有刘海的屏优先，否则用主屏（原有行为）。
    case auto
    /// 展开时跟随鼠标所在的屏；每块屏的刘海位置都能悬停/点击展开。
    case followMouse
    /// 固定在某块屏上，按显示器 UUID 识别。该屏不在线时按 `auto` 回退，接回后自动回到这块屏。
    case fixed(String)

    /// 存进 UserDefaults 的字符串："auto"、"followMouse"、"fixed:<UUID>"。
    var storageValue: String {
        switch self {
        case .auto: "auto"
        case .followMouse: "followMouse"
        case let .fixed(uuid): "fixed:" + uuid
        }
    }

    /// 解析 `storageValue`；无法识别的值一律当作 `auto`。
    init(storageValue: String?) {
        switch storageValue {
        case "followMouse": self = .followMouse
        case let value? where value.hasPrefix("fixed:") && value.count > "fixed:".count:
            self = .fixed(String(value.dropFirst("fixed:".count)))
        default: self = .auto
        }
    }
}

/// 一块屏幕的描述。和 NSScreen 解耦，选屏逻辑因此可以单元测试。
struct DisplayInfo: Equatable, Sendable {
    /// `CGDisplayCreateUUIDFromDisplayID` 得到的 UUID。插拔后不变（CGDirectDisplayID 会变）。
    var uuid: String
    var name: String
    var frame: CGRect
    var visibleFrame: CGRect
    /// 刘海尺寸；没有刘海时为 nil。
    var notchSize: CGSize?
    var isMain: Bool

    var hasNotch: Bool { notchSize != nil }
}

/// 按显示模式选屏。纯函数，不碰 NSScreen。
enum DisplayResolver {
    /// - Parameters:
    ///   - mouse: 鼠标位置（全局坐标，同 `NSEvent.mouseLocation`）。
    ///   - current: 面板当前所在屏的 UUID。`followMouse` 模式下只要这块屏还在线就留在原处，
    ///     免得收起状态或展开中的面板随鼠标乱跳；传 nil 表示按鼠标重新选（展开时）。
    static func resolve(
        _ mode: DisplayMode, displays: [DisplayInfo], mouse: CGPoint, current: String? = nil
    ) -> DisplayInfo? {
        switch mode {
        case .auto:
            return automatic(displays)
        case .followMouse:
            if let current, let display = displays.first(where: { $0.uuid == current }) { return display }
            return display(at: mouse, in: displays) ?? automatic(displays)
        case let .fixed(uuid):
            return displays.first { $0.uuid == uuid } ?? automatic(displays)
        }
    }

    /// 有刘海的屏优先，其次主屏，再其次第一块屏。
    static func automatic(_ displays: [DisplayInfo]) -> DisplayInfo? {
        displays.first(where: \.hasNotch) ?? displays.first(where: \.isMain) ?? displays.first
    }

    /// 鼠标所在的屏。
    ///
    /// `NSEvent.mouseLocation` 的 y 在屏幕最上一行等于 `frame.maxY`，在最下一行略大于 `frame.minY`，
    /// 所以先按 x ∈ [minX, maxX)、y ∈ (minY, maxY] 找（上下相邻的两块屏共用一条边时不会选错），
    /// 找不到再放宽到闭区间。
    static func display(at point: CGPoint, in displays: [DisplayInfo]) -> DisplayInfo? {
        displays.first { d in
            point.x >= d.frame.minX && point.x < d.frame.maxX && point.y > d.frame.minY && point.y <= d.frame.maxY
        } ?? displays.first { $0.frame.containsClosed(point) }
    }
}

extension NotchGeometry {
    /// 无刘海屏上"假刘海"的宽度。
    static let fakeNotchWidth: CGFloat = 180
    /// 假刘海的最小高度；菜单栏隐藏时就用这个高度。
    static let fallbackBarHeight: CGFloat = 24

    init(display: DisplayInfo) {
        if let notch = display.notchSize {
            self.init(screenFrame: display.frame, notchSize: notch, hasNotch: true)
            return
        }
        // 无刘海屏：菜单栏高度的假刘海。菜单栏隐藏时 visibleFrame 顶到屏幕顶端，差值为 0，回落到 24。
        let menuBar = display.frame.maxY - display.visibleFrame.maxY
        self.init(
            screenFrame: display.frame,
            notchSize: CGSize(width: Self.fakeNotchWidth, height: max(menuBar, Self.fallbackBarHeight)),
            hasNotch: false
        )
    }

    /// 点是否落在热区内。包含上边缘：鼠标顶到屏幕最上一行时 y 等于 `frame.maxY`。
    func hotZoneContains(_ point: CGPoint) -> Bool {
        hotZone.containsClosed(point)
    }
}

extension CGRect {
    /// 闭区间版本的 `contains`（包含右边和上边）。
    func containsClosed(_ point: CGPoint) -> Bool {
        point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }
}

// MARK: - NSScreen

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// 持久化用的屏幕标识。极少数情况下拿不到 UUID，退而用 display ID。
    var displayUUID: String {
        guard let id = displayID else { return "unknown" }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return "id-\(id)" }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// 刘海尺寸；没有刘海时为 nil。
    var notchSize: CGSize? {
        guard safeAreaInsets.top > 0, let left = auxiliaryTopLeftArea, let right = auxiliaryTopRightArea else {
            return nil
        }
        return CGSize(width: frame.width - left.width - right.width, height: safeAreaInsets.top)
    }
}

extension DisplayInfo {
    @MainActor
    init(screen: NSScreen) {
        self.init(
            uuid: screen.displayUUID,
            name: screen.localizedName,
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            notchSize: screen.notchSize,
            isMain: screen == NSScreen.main
        )
    }

    /// 当前在线的所有屏幕。
    @MainActor
    static func connected() -> [DisplayInfo] {
        NSScreen.screens.map(DisplayInfo.init(screen:))
    }
}

extension AppSettings {
    /// 切换显示模式；选固定屏时一并记下屏幕名字，屏幕断开后界面仍能显示它。
    func selectDisplay(_ mode: DisplayMode, among displays: [DisplayInfo]) {
        if case let .fixed(uuid) = mode, let display = displays.first(where: { $0.uuid == uuid }) {
            fixedDisplayName = display.name
        }
        displayMode = mode
    }
}

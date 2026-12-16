import AppKit
import SwiftUI

/// Paneli konumlandırır, fareyi izler ve bölmeyi açıp kapatır.
@MainActor
final class NotchWindowController {
    let state = NotchState()
    var onExpand: (() -> Void)?
    var onCollapse: (() -> Void)?
    /// `true` döndüğü sürece dışarı tıklanınca bölme kapanmaz.
    var shouldStayOpen: () -> Bool = { false }
    /// 当前的显示模式（由 AppDelegate 接到设置上）。改了之后调用 `relayout()`。
    var displayMode: () -> DisplayMode = { .auto }

    private let panel = NotchPanel()
    private var timer: Timer?
    private var clickMonitor: Any?
    /// 在线屏幕的缓存，每次布局时刷新；悬停检测每秒 30 次，不必每次都问 NSScreen。
    private var displays: [DisplayInfo] = []
    /// 面板当前所在屏的 UUID。
    private var currentDisplay: String?
    private var fontSize = 17.0
    private var showOriginal = true

    init<Content: View>(content: (NotchState) -> Content) {
        let hosting = FirstMouseHostingView(rootView: content(state))
        hosting.sizingOptions = []
        panel.contentView = hosting

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layout() }
        }
    }

    func show(fontSize: Double, showOriginal: Bool) {
        updateSize(fontSize: fontSize, showOriginal: showOriginal)
        panel.orderFrontRegardless()
        startTracking()
    }

    func updateSize(fontSize: Double, showOriginal: Bool) {
        self.fontSize = fontSize
        self.showOriginal = showOriginal
        layout()
    }

    /// 显示模式改变后立即重新布局。
    func relayout() {
        layout()
    }

    /// 按显示模式选屏并摆放面板。屏幕插拔、分辨率变化时也会调用：当前屏消失就换到回退屏，
    /// 固定的屏接回来就移回去。
    /// - Parameter followingMouse: `followMouse` 模式下改按鼠标位置选屏（展开时），否则留在当前屏。
    private func layout(followingMouse: Bool = false) {
        displays = DisplayInfo.connected()
        guard let display = DisplayResolver.resolve(
            displayMode(), displays: displays, mouse: NSEvent.mouseLocation,
            current: followingMouse ? nil : currentDisplay
        ) else { return }
        place(on: display)
    }

    private func place(on display: DisplayInfo) {
        currentDisplay = display.uuid
        let geometry = NotchGeometry(display: display)
        if state.geometry != geometry { state.geometry = geometry }
        // 展开尺寸取决于刘海尺寸，换屏后要重算。
        state.expandedSize = NotchState.expandedSize(
            notch: geometry.notchSize, fontSize: fontSize, showOriginal: showOriginal
        )
        let size = state.expandedSize
        let screen = geometry.screenFrame
        panel.setFrame(
            CGRect(x: screen.midX - size.width / 2, y: screen.maxY - size.height, width: size.width, height: size.height),
            display: true
        )
    }

    // MARK: - Fare takibi

    private func startTracking() {
        // Tıklayarak açma: panel kapalıyken tıklamalar menü çubuğuna gider, global izleyici yakalar.
        // (Fare tıklamalarını izlemek erişilebilirlik izni gerektirmez.)
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleClick(at: NSEvent.mouseLocation) }
        }

        // Üzerine gelince çentiği hafifçe büyüt: tıklanabilir olduğunu belli et.
        timer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHover() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// `followMouse` 模式下每块屏的刘海位置都是热区：返回热区包含该点的屏。其他模式只有当前屏有热区。
    private func otherHotZoneDisplay(at point: CGPoint) -> DisplayInfo? {
        guard displayMode() == .followMouse else { return nil }
        return displays.first { $0.uuid != currentDisplay && NotchGeometry(display: $0).hotZoneContains(point) }
    }

    private func updateHover() {
        let mouse = NSEvent.mouseLocation
        var hovering = false
        if !state.isExpanded {
            if state.geometry.hotZoneContains(mouse) {
                hovering = true
            } else if let display = otherHotZoneDisplay(at: mouse) {
                // 跟随鼠标：先把收起的刘海挪到这块屏上，悬停效果才看得见。
                place(on: display)
                hovering = true
            }
        }
        if state.isHovering != hovering { state.isHovering = hovering }
    }

    private func handleClick(at point: CGPoint) {
        if !state.isExpanded {
            if state.geometry.hotZoneContains(point) || otherHotZoneDisplay(at: point) != nil { expand() }
        } else if let display = otherHotZoneDisplay(at: point) {
            // 跟随鼠标：展开时点另一块屏的刘海，把面板挪过去。
            place(on: display)
        } else if !panel.frame.contains(point), !shouldStayOpen() {
            collapse(userInitiated: false)
        }
    }

    func expand() {
        guard !state.isExpanded else { return }
        layout(followingMouse: true)
        state.isHovering = false
        state.isExpanded = true
        panel.ignoresMouseEvents = false
        onExpand?()
    }

    func collapse(userInitiated: Bool) {
        guard state.isExpanded else { return }
        state.isExpanded = false
        panel.ignoresMouseEvents = true
        onCollapse?()
    }

    func toggle() {
        state.isExpanded ? collapse(userInitiated: true) : expand()
    }
}

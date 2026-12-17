import CoreGraphics
import Observation

@MainActor
@Observable
final class NotchState {
    var isExpanded = false
    var isHovering = false
    var geometry = NotchGeometry(screenFrame: .zero, notchSize: CGSize(width: 180, height: 32), hasNotch: false)
    var expandedSize = CGSize(width: 640, height: 200)
    /// The meeting state; while a meeting is open the collapsed notch grows wings that show it
    /// (`CollapsedActivityIndicator`).
    var activity: ListeningPhase = .idle

    /// Width of each wing of the collapsed notch while a meeting is open.
    nonisolated static let indicatorWing: CGFloat = 22

    /// Extra width on each side of the hot zone, so the wings are clickable too.
    var hotZoneExtraWidth: CGFloat { activity == .idle ? 0 : Self.indicatorWing }

    /// Radius of the concave "ear" at the top corners.
    var earRadius: CGFloat { isExpanded ? 14 : 6 }

    var collapsedSize: CGSize {
        let grow: CGFloat = isHovering ? 1 : 0
        let wings: CGFloat = activity == .idle ? 0 : 2 * Self.indicatorWing
        return CGSize(width: geometry.notchSize.width + 12 + wings + grow * 16, height: geometry.notchSize.height + grow * 5)
    }

    var currentSize: CGSize { isExpanded ? expandedSize : collapsedSize }

    /// Computes the height of the subtitle area from the font size.
    static func expandedSize(notch: CGSize, fontSize: Double, showOriginal: Bool) -> CGSize {
        let translationLine = fontSize * 1.3
        let originalLine = showOriginal ? fontSize * 0.78 * 1.3 + 2 : 0
        let entry = translationLine * 1.6 + originalLine + 6 // translation averages ~1.6 lines
        let body = entry * 3
        let header: CGFloat = 26
        let height = notch.height + header + body + 22
        let width = max(notch.width + 360, min(820, 520 + fontSize * 12))
        return CGSize(width: width.rounded(), height: height.rounded())
    }
}

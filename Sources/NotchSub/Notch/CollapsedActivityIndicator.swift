import SwiftUI

/// What the collapsed notch shows on its two "wings" while a meeting is open: a privacy signal that system audio
/// is being captured (a red dot and the level), or that the meeting is paused. Nothing when idle.
struct CollapsedActivityIndicator: View {
    let phase: ListeningPhase
    /// Whether audio is actually captured (listening may still wait for the engine).
    let isCapturing: Bool
    let level: Float
    /// The collapsed notch's width, wings included.
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            leading
                .frame(width: NotchState.indicatorWing)
            Spacer(minLength: 0)
            trailing
                .frame(width: NotchState.indicatorWing)
        }
        .padding(.horizontal, 2)
        .frame(width: width, height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder
    private var leading: some View {
        switch phase {
        case .listening:
            ListeningDot(isCapturing: isCapturing)
        case .paused:
            Image(systemName: "pause.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Color.orange)
        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if phase == .listening, isCapturing {
            MiniLevelMeter(level: level)
        }
    }

    private var accessibilityText: String {
        switch phase {
        case .listening: String(localized: "NotchSub is listening to your Mac’s audio")
        case .paused: String(localized: "NotchSub is paused")
        case .idle: ""
        }
    }
}

/// A red dot, like a recording light; dimmed while the capture is still starting. It doesn't animate, so a
/// meeting-long indicator costs no redraws.
private struct ListeningDot: View {
    let isCapturing: Bool

    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: 7, height: 7)
            .opacity(isCapturing ? 1 : 0.4)
            .shadow(color: .red.opacity(isCapturing ? 0.7 : 0), radius: 3)
    }
}

/// Three small bars following the capture level.
private struct MiniLevelMeter: View {
    let level: Float

    var body: some View {
        let lit = LevelMeterScale.litBars(level)
        HStack(spacing: 1.5) {
            ForEach(0 ..< 3, id: \.self) { index in
                Capsule()
                    .fill(Color.white.opacity(lit > index * 2 ? 0.85 : 0.25))
                    .frame(width: 2, height: 4 + CGFloat(index) * 2.5)
            }
        }
        .animation(.linear(duration: 0.08), value: lit)
    }
}

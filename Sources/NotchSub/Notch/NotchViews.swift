import SwiftUI

/// Notch shape with its top edge flush to the screen, concave top corners, and rounded bottom corners.
struct NotchShape: Shape {
    var earRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(earRadius, bottomRadius) }
        set { earRadius = newValue.first; bottomRadius = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let e = earRadius, b = min(bottomRadius, h / 2)
        var path = Path()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addQuadCurve(to: CGPoint(x: e, y: e), control: CGPoint(x: e, y: 0))
        path.addLine(to: CGPoint(x: e, y: h - b))
        path.addQuadCurve(to: CGPoint(x: e + b, y: h), control: CGPoint(x: e, y: h))
        path.addLine(to: CGPoint(x: w - e - b, y: h))
        path.addQuadCurve(to: CGPoint(x: w - e, y: h - b), control: CGPoint(x: w - e, y: h))
        path.addLine(to: CGPoint(x: w - e, y: e))
        path.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w - e, y: 0))
        path.closeSubpath()
        return path
    }
}

struct NotchActions {
    /// Start when idle, pause while listening, resume when paused.
    var togglePause: () -> Void
    /// End the meeting and save it to Meeting Records.
    var endMeeting: () -> Void
    /// Opens Settings, at a tab or (`nil`) the one shown last.
    var openSettings: (SettingsTab?) -> Void
    /// Hide the pane; listening goes on.
    var hide: () -> Void
    /// Clear the lines on screen (the meeting record is kept).
    var clear: () -> Void
    /// Performs a notice's action (its button in the header).
    var perform: (NoticeAction) -> Void
}

struct NotchRootView: View {
    let state: NotchState
    let store: SubtitleStore
    let settings: AppSettings
    let translator: AppleTranslator
    /// AI services can be set up (the meeting records database opened).
    var aiAvailable = true
    let actions: NotchActions

    var body: some View {
        let size = state.currentSize
        ZStack(alignment: .top) {
            NotchShape(earRadius: state.earRadius, bottomRadius: state.isExpanded ? 24 : 10)
                .fill(Color.black)
                .frame(width: size.width, height: size.height)
                .shadow(color: .black.opacity(state.isExpanded ? 0.35 : 0), radius: 12, y: 4)

            if !state.isExpanded, state.activity != .idle {
                CollapsedActivityIndicator(
                    phase: state.activity, isCapturing: store.isCapturing, level: store.level,
                    width: size.width, height: state.geometry.notchSize.height
                )
                .transition(.opacity)
            }

            if state.isExpanded {
                ExpandedContent(store: store, settings: settings, translator: translator, aiAvailable: aiAvailable, actions: actions)
                    .padding(.top, state.geometry.notchSize.height + 4)
                    .padding(.horizontal, state.earRadius + 18)
                    .padding(.bottom, 14)
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))

                // When open, clicking the notch itself hides the pane.
                Color.clear
                    .frame(width: state.geometry.notchSize.width, height: state.geometry.notchSize.height)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: actions.hide)
                    .accessibilityElement()
                    .accessibilityLabel(Text("Hide subtitles"))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { actions.hide() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(alignment: .topLeading) { TranslationHost(translator: translator) }
        .animation(.spring(response: 0.42, dampingFraction: 0.8), value: state.isExpanded)
        .animation(.easeInOut(duration: 0.2), value: state.expandedSize)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: state.isHovering)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: state.activity)
        .environment(\.colorScheme, .dark)
    }
}

private struct ExpandedContent: View {
    let store: SubtitleStore
    let settings: AppSettings
    let translator: AppleTranslator
    let aiAvailable: Bool
    let actions: NotchActions

    var body: some View {
        VStack(spacing: 8) {
            HeaderBar(store: store, settings: settings, actions: actions)
            if let notice = store.primaryNotice {
                NoticeBanner(message: notice.message, action: notice.action, perform: actions.perform)
            } else if store.phase == .listening, let reason = store.llmTranslation.pauseDescription {
                // Not a problem to act on: Apple Translation stands in until the AI service answers again.
                NoticeBanner(message: reason, action: nil, perform: actions.perform)
            }
            SubtitleBody(
                store: store, settings: settings, translator: translator, aiAvailable: aiAvailable,
                openSettings: actions.openSettings
            )
        }
    }
}

// MARK: - Top bar

private struct HeaderBar: View {
    let store: SubtitleStore
    let settings: AppSettings
    let actions: NotchActions

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
                .shadow(color: statusColor.opacity(0.8), radius: store.isCapturing ? 4 : 0)
                .accessibilityHidden(true)
            Text(statusText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
                .help(statusText)
            if store.isCapturing {
                LevelMeter(level: store.level)
            }
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                // LLM translation: local shows a chip icon, network services show a cloud icon (text leaves this Mac).
                if let profile = store.llmTranslation.profile {
                    if let reason = store.llmTranslation.pauseDescription {
                        // Paused: Apple Translation is used until the service works again.
                        Image(systemName: profile.isLocal ? "cpu" : "icloud.slash")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.orange)
                            .help(reason)
                            .accessibilityLabel(Text(reason))
                    } else {
                        let description = profile.isLocal
                            ? String(localized: "Translating with \(profile.name) on \(profile.hostDescription)")
                            : String(localized: "Translating with \(profile.name) — sentences are sent to \(profile.hostDescription)")
                        Image(systemName: profile.isLocal ? "cpu" : "cloud.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .help(description)
                            .accessibilityLabel(Text(description))
                    }
                }
                Text(verbatim: "\(settings.source.short) → \(settings.target.short)")
                    .help(languagesDescription)
                    .accessibilityLabel(Text(languagesDescription))
            }
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.6))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(.white.opacity(0.1)))
            MeetingButtons(phase: store.phase, actions: actions)
        }
        .frame(height: 20)
    }

    private var statusColor: Color {
        if store.primaryNotice != nil { return .orange }
        if store.isCapturing { return .red }
        switch store.phase {
        case .idle: return .gray
        case .paused: return .orange
        case .listening:
            switch store.engineState {
            case .failed: return .orange
            default: return .yellow
            }
        }
    }

    /// "English → Chinese, Simplified".
    private var languagesDescription: String {
        String(localized: "\(settings.source.name) → \(settings.target.name)")
    }

    /// The meeting state. Problems are shown in full below the header (`NoticeBanner`).
    private var statusText: String {
        switch store.phase {
        case .idle:
            return String(localized: "Not listening")
        case .paused:
            return String(localized: "Paused — the meeting stays open")
        case .listening:
            switch store.engineState {
            case let .downloading(progress): return String(localized: "Downloading speech model \(Int(progress * 100))%")
            case .loading: return String(localized: "Preparing speech recognition (the first time can take a few minutes)…")
            case let .failed(message): return String(localized: "Speech recognition error: \(message)")
            case .idle, .ready: break
            }
            guard store.isCapturing else { return String(localized: "Starting…") }
            if case .resumed = store.llmTranslation { return String(localized: "Live — AI translation resumed") }
            return String(localized: "Live")
        }
    }
}

/// A problem, in full (up to three lines, the whole text in the tooltip), with what the user can do about it.
private struct NoticeBanner: View {
    let message: String
    let action: NoticeAction?
    let perform: (NoticeAction) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(message)
            if let action {
                NoticeActionButton(action: action, perform: perform)
            }
        }
        .foregroundStyle(Color.orange)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        .accessibilityElement(children: .contain)
    }
}

/// The action of the notice, e.g. "Open System Settings".
private struct NoticeActionButton: View {
    let action: NoticeAction
    let perform: (NoticeAction) -> Void
    @State private var hovering = false

    var body: some View {
        Button(action.title) { perform(action) }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.orange)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.orange.opacity(hovering ? 0.28 : 0.16)))
            .onHover { hovering = $0 }
    }
}

/// Pause/Resume (or Start), End Meeting, Clear, Settings and Hide.
private struct MeetingButtons: View {
    let phase: ListeningPhase
    let actions: NotchActions

    var body: some View {
        HStack(spacing: 10) {
            switch phase {
            case .idle:
                IconButton(symbol: "play.fill", help: String(localized: "Start subtitles"), action: actions.togglePause)
            case .listening:
                IconButton(symbol: "pause.fill", help: String(localized: "Pause (the meeting stays open)"), action: actions.togglePause)
            case .paused:
                IconButton(symbol: "play.fill", help: String(localized: "Resume the meeting"), action: actions.togglePause)
            }
            if phase != .idle {
                IconButton(symbol: "stop.fill", help: String(localized: "End the meeting and save it to Meeting Records"), action: actions.endMeeting)
            }
            IconButton(symbol: "trash", help: String(localized: "Clear the lines on screen (the meeting record is kept)"), action: actions.clear)
            IconButton(symbol: "gearshape.fill", help: String(localized: "Settings"), action: { actions.openSettings(nil) })
            IconButton(
                symbol: "chevron.up",
                help: phase == .listening ? String(localized: "Hide (subtitles keep running)") : String(localized: "Hide"),
                action: actions.hide
            )
        }
    }
}

private struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(hovering ? 1 : 0.6))
                .frame(width: 22, height: 20)
                .background(RoundedRectangle(cornerRadius: 5).fill(.white.opacity(hovering ? 0.14 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(Text(help))
        .onHover { hovering = $0 }
    }
}

private struct LevelMeter: View {
    let level: Float

    var body: some View {
        let lit = LevelMeterScale.litBars(level)
        HStack(spacing: 2) {
            ForEach(0 ..< LevelMeterScale.bars, id: \.self) { index in
                Capsule()
                    .fill(Color.white.opacity(index < lit ? 0.8 : 0.18))
                    .frame(width: 3, height: 4 + CGFloat(index) * 2)
            }
        }
        .animation(.linear(duration: 0.08), value: lit)
        .accessibilityHidden(true)
    }
}

// MARK: - Subtitles

private struct SubtitleBody: View {
    let store: SubtitleStore
    let settings: AppSettings
    let translator: AppleTranslator
    let aiAvailable: Bool
    let openSettings: (SettingsTab?) -> Void

    /// The other side's lines, plus the user's own ("me") lines when "Also show my speech" is on.
    private var lines: [SubtitleLine] {
        settings.showMySpeech ? store.lines : store.lines.filter { $0.channel == .remote }
    }

    private var isEmpty: Bool { lines.isEmpty && store.partialOriginal.isEmpty }

    var body: some View {
        VStack(spacing: 6) {
            if store.isCapturing, store.speakerEchoHint {
                SpeakerEchoHint()
            }
            Group {
                if isEmpty {
                    EmptyState(
                        isCapturing: store.isCapturing,
                        hint: hint,
                        openSettings: openSettings
                    )
                } else {
                    subtitles
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var subtitles: some View {
        let visible = Array(lines.suffix(store.partialOriginal.isEmpty ? 3 : 2))
        return VStack(spacing: 10) {
            if let hint {
                NoticePill(hint: hint) { openSettings(hint.tab) }
            }
            Spacer(minLength: 0)
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, line in
                let isLatest = store.partialOriginal.isEmpty && index == visible.count - 1
                SubtitleEntry(
                    original: line.original,
                    translation: line.translation,
                    needsTranslation: line.needsTranslation,
                    isPartial: false,
                    channel: line.channel,
                    settings: settings
                )
                .opacity(isLatest ? 1 : 0.55)
            }
            if !store.partialOriginal.isEmpty {
                SubtitleEntry(
                    original: store.partialOriginal,
                    translation: store.partialTranslation,
                    needsTranslation: store.partialNeedsTranslation,
                    isPartial: true,
                    channel: .remote,
                    settings: settings
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.easeOut(duration: 0.18), value: store.lines)
    }

    private var hint: TranslationHint? {
        TranslationHint.make(
            packStatus: translator.packStatus, usesAI: store.llmTranslation.profile != nil,
            aiAvailable: aiAvailable, targetName: settings.target.name
        )
    }
}

private struct EmptyState: View {
    let isCapturing: Bool
    let hint: TranslationHint?
    let openSettings: (SettingsTab?) -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: isCapturing ? "waveform" : "captions.bubble")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.3))
                .symbolEffect(.variableColor.iterative, isActive: isCapturing)
                .accessibilityHidden(true)
            Text(isCapturing ? String(localized: "Waiting for speech on your Mac…") : String(localized: "Subtitles will appear here"))
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.4))
            if let hint {
                NoticePill(hint: hint) { openSettings(hint.tab) }
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The translation hint and its button (the whole pill is the button).
private struct NoticePill: View {
    let hint: TranslationHint
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .accessibilityHidden(true)
                Text(hint.message)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(hint.actionTitle)
                    .fontWeight(.semibold)
                    .fixedSize()
            }
            .multilineTextAlignment(.leading)
            .font(.system(size: 11.5))
            .foregroundStyle(Color.orange)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(hovering ? 0.22 : 0.14)))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .help(hint.message)
        .onHover { hovering = $0 }
    }
}

/// Shown while the microphone channel is on and the Mac plays through its built-in speakers.
private struct SpeakerEchoHint: View {
    var body: some View {
        Label("Speakers in use: wear headphones so your mic doesn’t pick up the others", systemImage: "headphones")
            .font(.system(size: 11))
            .foregroundStyle(Color.orange.opacity(0.85))
            .lineLimit(1)
            .help(String(localized: "Speakers in use: wear headphones so your mic doesn’t pick up the others"))
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.orange.opacity(0.12)))
    }
}

private struct SubtitleEntry: View {
    let original: String
    let translation: String?
    let needsTranslation: Bool
    let isPartial: Bool
    var channel: SegmentChannel = .remote
    let settings: AppSettings

    /// Colour of the user's own lines, so they are easy to tell from the other side's.
    private static let meTint = Color(red: 0.55, green: 0.82, blue: 1)

    var body: some View {
        let size = settings.fontSize
        VStack(spacing: 3) {
            if channel == .me {
                // The user's own speech: labelled, tinted, slightly smaller, never translated.
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: SegmentChannel.me.speakerLabel)
                        .font(.system(size: max(10, size * 0.55), weight: .bold))
                        .foregroundStyle(Self.meTint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Self.meTint.opacity(0.18)))
                    Text(original)
                        .font(.system(size: size * 0.85, weight: .medium))
                        .foregroundStyle(Self.meTint.opacity(0.9))
                }
            } else if needsTranslation {
                Text(translation ?? "…")
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(.white.opacity(isPartial ? 0.75 : (translation == nil ? 0.4 : 1)))
                if settings.showOriginal {
                    Text(original)
                        .font(.system(size: size * 0.78))
                        .italic(isPartial)
                        .foregroundStyle(.white.opacity(isPartial ? 0.4 : 0.55))
                }
            } else {
                Text(original)
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(.white.opacity(isPartial ? 0.75 : 1))
            }
        }
        .lineLimit(2)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, alignment: .center)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - LLM translation status

extension LLMTranslationStatus {
    /// Why Apple Translation is used instead of the LLM, for the status line; `nil` while the LLM translates (or is off).
    var pauseDescription: String? {
        switch self {
        case .off, .active, .resumed:
            return nil
        case .suspended:
            return String(localized: "AI translation stopped — using Apple Translation")
        case let .paused(profile, reason):
            let host = profile.hostDescription
            switch reason {
            case .offline: return String(localized: "No network — AI translation paused, using Apple Translation")
            case .timedOut: return String(localized: "\(profile.name) isn’t responding — using Apple Translation")
            case .unreachable: return String(localized: "Can’t reach \(host) — using Apple Translation")
            case .serverError: return String(localized: "\(host) is having problems — using Apple Translation")
            case .rateLimited: return String(localized: "\(host) is limiting requests — using Apple Translation")
            case .unavailable: return String(localized: "Apple Intelligence unavailable — using Apple Translation")
            }
        }
    }
}

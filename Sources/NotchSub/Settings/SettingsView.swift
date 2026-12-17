import AppKit
import SwiftUI

/// What the settings window asks the app to do. Setting changes need no action: the app observes the settings.
struct SettingsActions {
    var openLLMServices: () -> Void
    var openGlossary: () -> Void
    /// Reopens the welcome window.
    var openWelcome: () -> Void
    var openMeetingRecords: () -> Void
    var backUpMeetingRecords: () -> Void
}

/// Everything the Settings tabs read and change.
struct SettingsContext {
    let settings: AppSettings
    let store: SubtitleStore
    let translator: AppleTranslator
    /// The AI services; `nil` when the database can't be opened (only Apple Translation is available).
    let catalog: LLMProfileCatalog?
    let models: ModelManager
    let speechAssets: SpeechAssetManager
    /// The meeting records database opened.
    let hasDatabase: Bool
    let actions: SettingsActions
}

/// The content of one Settings tab (`SettingsWindowController` puts them in a toolbar-style tab view).
struct SettingsView: View {
    let tab: SettingsTab
    let context: SettingsContext

    var body: some View {
        Group {
            switch tab {
            case .general: GeneralSettingsTab(context: context)
            case .subtitles: SubtitlesSettingsTab(settings: context.settings)
            case .speech: SpeechSettingsTab(context: context)
            case .translation: TranslationSettingsTab(context: context)
            case .meetings: MeetingsSettingsTab(context: context)
            case .about: AboutSettingsTab(context: context)
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsWindowController.contentSize.width, height: SettingsWindowController.contentSize.height)
    }
}

/// A short secondary note under a setting.
struct SettingsNote: View {
    let text: String

    init(_ text: LocalizedStringResource) {
        self.text = String(localized: text)
    }

    /// An already localized text.
    init(verbatim text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

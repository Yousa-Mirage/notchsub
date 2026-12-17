import AppKit
import SwiftUI

/// Settings → About: version, links, what leaves this Mac, and where the data is.
struct AboutSettingsTab: View {
    let context: SettingsContext

    static let website = URL(string: "https://wutlu.github.io/notchsub/")!
    static let sourceCode = URL(string: "https://github.com/wutlu/notchsub")!

    var body: some View {
        let settings = context.settings
        let profiles = context.catalog?.profiles ?? []
        let translation = LLMProfileResolver.translationProfile(settings.translationEngine, in: profiles)
        let summary = LLMProfileResolver.summaryProfile(settings.summaryProfile, translation: settings.translationEngine, in: profiles)
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 64, height: 64)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "NotchSub").font(.title2.weight(.semibold))
                        Text(Self.versionText).foregroundStyle(.secondary).textSelection(.enabled)
                        Text("Live subtitles and translations for any audio on your Mac.")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                HStack {
                    Link("Website", destination: Self.website)
                    Link("Source Code", destination: Self.sourceCode)
                }
            }

            Section("Privacy") {
                SettingsNote("Speech recognition and Apple Translation run on this Mac. Audio never leaves it. NotchSub uses the microphone only if you turn on “Transcribe my microphone”.")
                if let translation {
                    TranslationPrivacyNote(profile: translation)
                }
                if let summary {
                    SummaryPrivacyNote(profile: summary)
                }
            }

            Section {
                LabeledContent("Meeting records") {
                    Text(verbatim: Self.abbreviated(AppPaths.support))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(AppPaths.support.path)
                }
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.open(AppPaths.support) }
                    Button("Show Whisper Models in Finder") { context.models.revealModelsFolder() }
                }
            } header: {
                Text("Data")
            } footer: {
                SettingsNote("Meeting records, audio and Whisper models stay in these folders until you delete them.")
            }
        }
    }

    /// "Version 0.1.0 (202610192144)".
    static var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "—"
        guard let build = info["CFBundleVersion"] as? String else { return String(localized: "Version \(version)") }
        return String(localized: "Version \(version) (\(build))")
    }

    /// The path with the home folder written as "~".
    static func abbreviated(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }
}

import SwiftUI

/// Where a profile sends sentences while translating: secondary for local services, orange for network ones.
struct TranslationPrivacyNote: View {
    let profile: LLMProfile

    var body: some View {
        Text(profile.isLocal
            ? String(localized: "Sentences stay on this Mac or your local network (\(profile.hostDescription)).")
            : String(localized: "Sentences are sent to \(profile.hostDescription) while translating."))
            .font(.callout)
            .foregroundStyle(profile.isLocal ? Color.secondary : Color.orange)
    }
}

/// Where summarizing sends the transcript: secondary for local services, orange for network ones.
struct SummaryPrivacyNote: View {
    let profile: LLMProfile

    var body: some View {
        Text(profile.isLocal
            ? String(localized: "The full transcript is sent to the model on this Mac or your local network (\(profile.hostDescription)).")
            : String(localized: "The full transcript of the meeting is sent to \(profile.hostDescription)."))
            .font(.callout)
            .foregroundStyle(profile.isLocal ? Color.secondary : Color.orange)
    }
}

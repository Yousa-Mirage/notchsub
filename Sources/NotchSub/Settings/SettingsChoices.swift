import Foundation

/// Which engine translates confirmed sentences. Stored as `AppleTranslator.engineID` ("apple") or the profile id.
enum TranslationEngineChoice: Hashable, Sendable {
    case apple
    case llm(UUID)

    var storageValue: String {
        switch self {
        case .apple: AppleTranslator.engineID
        case let .llm(id): id.uuidString
        }
    }

    /// Parses `storageValue`; anything that isn't a profile id means Apple Translation.
    init(storageValue: String?) {
        if let storageValue, let id = UUID(uuidString: storageValue) {
            self = .llm(id)
        } else {
            self = .apple
        }
    }

    /// The selected LLM profile; `nil` for Apple Translation.
    var profileID: UUID? {
        if case let .llm(id) = self { id } else { nil }
    }
}

/// Which LLM profile writes post-meeting summaries. Stored as "" (automatic), "none", or the profile id.
enum SummaryProfileChoice: Hashable, Sendable {
    /// Follow the translation profile when it is an LLM, else the first profile.
    case automatic
    /// No summaries.
    case none
    case profile(UUID)

    var storageValue: String {
        switch self {
        case .automatic: ""
        case .none: "none"
        case let .profile(id): id.uuidString
        }
    }

    /// Parses `storageValue`; anything unrecognized means automatic.
    init(storageValue: String?) {
        switch storageValue {
        case "none"?: self = .none
        case let value?: self = UUID(uuidString: value).map(Self.profile) ?? .automatic
        case nil: self = .automatic
        }
    }
}

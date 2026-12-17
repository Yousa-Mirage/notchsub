import Foundation

/// Whisper model options (folder names in the argmaxinc/whisperkit-coreml repo).
struct ModelOption: Identifiable, Hashable {
    static func find(_ variant: String) -> ModelOption? { all.first { $0.variant == variant } }

    let variant: String
    private let nameResource: LocalizedStringResource
    private let detailResource: LocalizedStringResource
    var id: String { variant }

    var name: String { String(localized: nameResource) }
    var detail: String { String(localized: detailResource) }

    init(variant: String, name: LocalizedStringResource, detail: LocalizedStringResource) {
        self.variant = variant
        nameResource = name
        detailResource = detail
    }

    static func == (lhs: ModelOption, rhs: ModelOption) -> Bool { lhs.variant == rhs.variant }
    func hash(into hasher: inout Hasher) { hasher.combine(variant) }

    static let all: [ModelOption] = [
        .init(variant: "openai_whisper-large-v3-v20240930_turbo_632MB",
              name: "Large v3 Turbo (compressed)",
              detail: "~630 MB · best quality/speed balance (recommended)"),
        .init(variant: "openai_whisper-large-v3-v20240930_turbo",
              name: "Large v3 Turbo (full)",
              detail: "~1.6 GB · highest quality"),
        .init(variant: "openai_whisper-small_216MB",
              name: "Small",
              detail: "~216 MB · fastest, lower quality"),
    ]

    static let `default` = all[0]
}

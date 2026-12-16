import Foundation

/// UI strings. Keys are English; translations live in `Resources/Localization/<lang>.lproj`
/// and are selected automatically based on the macOS system language.
func L(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

func L(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), locale: Locale.current, arguments: arguments)
}

let appName = "NotchSub"

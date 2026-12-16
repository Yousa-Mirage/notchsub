// Checks that the String Catalogs are complete; scripts/build-app.sh runs it after syncing the catalog with the code.
//
//   swift scripts/check-localizations.swift <catalog.xcstrings>...
//
// Fails (exit 1) when a string
// - has no translated zh-Hans or zh-Hant value (every plural variation counts),
// - is stale (no longer used by the code; delete it from the catalog), or
// - has a translation whose format placeholders (%@, %lld, …) don't match its key.
// English is the source language: keys are the English text, so English values are only required for
// strings with `extractionState: manual` (e.g. InfoPlist keys) or plural variations.

import Foundation

let requiredLanguages = ["zh-Hans", "zh-Hant"]

/// Format placeholders in order of appearance, positional indexes removed: "%1$@ and %2$lld" → ["%@", "%lld"].
func placeholders(_ text: String) -> [String] {
    let pattern = #/%(?:\d+\$)?(@|lld|ld|d|lf|f|%)/#
    return text.matches(of: pattern).compactMap { $0.output.1 == "%" ? nil : "%" + $0.output.1 }
}

/// Every value of a localization: one for a plain string, one per variation for plurals/devices.
func values(of localization: [String: Any]) -> [(state: String?, value: String)] {
    if let unit = localization["stringUnit"] as? [String: Any] {
        return [(unit["state"] as? String, unit["value"] as? String ?? "")]
    }
    guard let variations = localization["variations"] as? [String: Any] else { return [] }
    return variations.values.flatMap { cases -> [(state: String?, value: String)] in
        (cases as? [String: Any] ?? [:]).values.flatMap { values(of: $0 as? [String: Any] ?? [:]) }
    }
}

var problems: [String] = []

for path in CommandLine.arguments.dropFirst() {
    let name = URL(fileURLWithPath: path).lastPathComponent
    guard let data = FileManager.default.contents(atPath: path),
          let catalog = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let strings = catalog["strings"] as? [String: Any]
    else {
        problems.append("\(name): can't read the catalog")
        continue
    }
    for (key, entry) in strings.sorted(by: { $0.key < $1.key }) {
        let entry = entry as? [String: Any] ?? [:]
        if entry["shouldTranslate"] as? Bool == false { continue }
        if entry["extractionState"] as? String == "stale" {
            problems.append("\(name): “\(key)” is no longer used by the code; delete it")
            continue
        }
        let localizations = entry["localizations"] as? [String: Any] ?? [:]
        let isManual = entry["extractionState"] as? String == "manual"
        var languages = requiredLanguages
        if isManual || localizations["en"] != nil { languages.insert("en", at: 0) }
        for language in languages {
            let found = values(of: localizations[language] as? [String: Any] ?? [:])
            if found.isEmpty || found.contains(where: { $0.state != "translated" || $0.value.isEmpty }) {
                problems.append("\(name): “\(key)” needs a \(language) translation")
                continue
            }
            if !isManual, let mismatch = found.first(where: { placeholders($0.value) != placeholders(key) }) {
                problems.append("\(name): \(language) “\(mismatch.value)” has different placeholders than “\(key)”")
            }
        }
    }
}

if problems.isEmpty { exit(0) }
FileHandle.standardError.write(Data((problems.map { "✗ " + $0 } + [
    "Edit the catalog in Xcode (open Resources/*.xcstrings) or in a text editor, then rebuild.",
]).joined(separator: "\n").utf8 + Data("\n".utf8)))
exit(1)

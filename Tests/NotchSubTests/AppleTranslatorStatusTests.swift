import Foundation
import Testing
@testable import NotchSub

/// With "Detect automatically", the offline translation status is checked on a stand-in pair, which must never be
/// target → target (Apple reports that as unsupported, and translation would never run).
@Suite struct AppleTranslatorStatusTests {
    private func source(for target: String, preferred: String) -> String? {
        AppleTranslator.representativeSource(
            for: LanguageOption(code: target), preferred: Locale.Language(identifier: preferred)
        ).languageCode?.identifier
    }

    @Test func englishStandsInForMostTargets() {
        #expect(source(for: "zh-Hans", preferred: "zh-Hans") == "en")
        #expect(source(for: "ja", preferred: "en") == "en")
    }

    @Test func anEnglishTargetUsesTheUsersOwnLanguage() {
        #expect(source(for: "en", preferred: "zh-Hans") == "zh")
        #expect(source(for: "en", preferred: "ja") == "ja")
    }

    @Test func anEnglishTargetForAnEnglishUserFallsBackToChinese() {
        #expect(source(for: "en", preferred: "en") == "zh")
    }
}

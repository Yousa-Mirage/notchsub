import Foundation
import Testing
@testable import NotchSub

@MainActor
@Suite struct AppSettingsTests {
    private func scratchDefaults() -> UserDefaults {
        let name = "notchsub-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func microphoneIsOffByDefault() {
        let settings = AppSettings(defaults: scratchDefaults())
        #expect(settings.transcribeMicrophone == false)
        #expect(settings.showMySpeech == false)
    }

    @Test func microphoneSettingsPersist() {
        let defaults = scratchDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.transcribeMicrophone = true
        settings.showMySpeech = true
        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.transcribeMicrophone)
        #expect(reloaded.showMySpeech)
    }
}

import AppKit
import Testing
@testable import NotchSub

@Suite struct TranslationHintTests {
    private func hint(_ status: AppleTranslator.PackStatus, usesAI: Bool = false, aiAvailable: Bool = true) -> TranslationHint? {
        TranslationHint.make(packStatus: status, usesAI: usesAI, aiAvailable: aiAvailable, targetName: "Turkish")
    }

    @Test func missingLanguagesPointToTheDownload() throws {
        let missing = try #require(hint(.notInstalled))
        #expect(missing.message == "Turkish isn’t downloaded for offline translation")
        #expect(missing.actionTitle == "Download in Settings")
        #expect(missing.tab == .general)
        // The live text still needs Apple Translation, so the hint stays with an AI service.
        #expect(hint(.notInstalled, usesAI: true) == missing)
    }

    @Test func anUnsupportedPairSuggestsAnAIServiceNotADownload() throws {
        let unsupported = try #require(hint(.unsupported))
        #expect(unsupported.message == "Apple Translation can’t translate this language pair")
        #expect(unsupported.actionTitle == "Use an AI Service…")
        #expect(unsupported.tab == .translation)
        #expect(!unsupported.actionTitle.contains("Download"))
        // Without AI services (no database) only the languages can change.
        let noAI = try #require(hint(.unsupported, aiAvailable: false))
        #expect(noAI.actionTitle == "Change Languages…")
        #expect(noAI.tab == .general)
        // An AI service translates the sentences anyway.
        #expect(hint(.unsupported, usesAI: true) == nil)
    }

    @Test func nothingToSayWhenAppleCanTranslate() {
        #expect(hint(.installed) == nil)
        #expect(hint(.sameLanguage) == nil)
        #expect(hint(.unknown) == nil)
    }
}

@MainActor
@Suite struct NotchPanelTests {
    private func key(_ keyCode: UInt16, in panel: NSPanel) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode
        )!
    }

    @Test func escapeHidesThePane() {
        _ = NSApplication.shared
        let panel = NotchPanel()
        var escapes = 0
        panel.onEscape = { escapes += 1 }
        panel.sendEvent(key(NotchPanel.escapeKeyCode, in: panel))
        #expect(escapes == 1)
        // Other keys are not taken.
        panel.sendEvent(key(0x00, in: panel))
        #expect(escapes == 1)
    }

    @Test func thePaneTakesTheKeyboardOnlyWhileOpen() {
        _ = NSApplication.shared
        let panel = NotchPanel()
        #expect(!panel.canBecomeKey)
        panel.acceptsKey = true
        #expect(panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
    }
}

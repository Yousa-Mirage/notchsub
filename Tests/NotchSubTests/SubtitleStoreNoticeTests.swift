import Foundation
import Testing
@testable import NotchSub

@MainActor
@Suite struct SubtitleStoreNoticeTests {
    @Test func eachSourceKeepsOneNotice() {
        let store = SubtitleStore()
        store.post("first", from: .capture)
        store.post("second", from: .capture)
        #expect(store.notices.count == 1)
        #expect(store.primaryNotice?.message == "second")
        store.clear(.capture)
        #expect(store.primaryNotice == nil)
    }

    @Test func errorsOutrankWarningsAndTheLatestWins() {
        let store = SubtitleStore()
        store.post("silent", from: .captureSilence, severity: .warning)
        store.post("db", from: .database)
        store.post("tap", from: .capture)
        #expect(store.primaryNotice?.message == "tap")
        store.clear(.capture)
        #expect(store.primaryNotice?.message == "db")
        store.clear(.database)
        #expect(store.primaryNotice?.message == "silent")
        store.post("silent again", from: .captureSilence, severity: .warning)
        store.post("mic", from: .microphone, severity: .warning)
        #expect(store.primaryNotice?.message == "mic")
    }

    @Test func startingToListenClearsOnlyTheTransientNotices() {
        let store = SubtitleStore()
        for source in NoticeSource.allCases { store.post("\(source)", from: source) }
        store.clearTransientNotices()
        #expect(Set(store.notices.keys) == [.database, .llmConfiguration])
    }

    @Test func aNoticeKeepsItsActionUntilReplaced() {
        let store = SubtitleStore()
        store.post("no access", from: .microphone, action: .openMicrophoneSettings)
        #expect(store.primaryNotice?.action == .openMicrophoneSettings)
        store.post("stopped", from: .microphone)
        #expect(store.primaryNotice?.action == nil)
    }
}

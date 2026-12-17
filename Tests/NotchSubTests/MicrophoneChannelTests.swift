import Foundation
import GRDB
import Testing
@testable import NotchSub

@Suite struct ChannelClockTests {
    @Test func mapsChannelTimeOntoTheSessionTimeline() {
        // The microphone buffer was at 2 s when the system buffer was at 130 s.
        let clock = ChannelClock(sessionSeconds: 130, channelSeconds: 2)
        #expect(clock.offset == 128)
        #expect(clock.toSession(3.5) == 131.5)
        let segment = clock.toSession(TranscriptSegment(text: "Hi", language: "en", start: 3, end: 4.25, flags: [.repetitive]))
        #expect(segment.start == 131)
        #expect(segment.end == 132.25)
        #expect(segment.text == "Hi")
        #expect(segment.flags == [.repetitive])
    }

    @Test func anchorsOnFirstAudioAfterInvalidateAndPeriodically() {
        let anchor = ChannelClockAnchor(interval: 30)
        #expect(anchor.current == nil)
        var session = 50.0
        var evaluated = 0
        let now = { evaluated += 1; return session }

        anchor.update(channelSeconds: 0.1, sessionSeconds: now)
        #expect(anchor.current == ChannelClock(sessionSeconds: 50, channelSeconds: 0.1))
        // Within the interval nothing changes (and the session position is not even read).
        session = 60
        anchor.update(channelSeconds: 10, sessionSeconds: now)
        #expect(anchor.current?.offset == 49.9)
        #expect(evaluated == 1)
        // The system stream had a gap: re-anchor with the next audio.
        anchor.invalidate()
        session = 58
        anchor.update(channelSeconds: 10.1, sessionSeconds: now)
        #expect(anchor.current?.offset == 47.9)
        // Drift correction after `interval` seconds of microphone audio.
        session = 88.2
        anchor.update(channelSeconds: 40.1, sessionSeconds: now)
        #expect(anchor.current?.offset == 48.1)
        #expect(evaluated == 3)
    }
}

@MainActor
@Suite struct MicrophoneChannelTests {
    /// Never produces anything: the tests feed confirmed sentences directly.
    private final class SilentEngine: TranscriptionEngine, @unchecked Sendable {
        var engineID: String { "test" }
        func run(language: String?, events: TranscriptionEvents) async {}
    }

    private struct Fixture {
        var channel: MicrophoneChannel
        var recorder: MeetingRecorder
        var store: SubtitleStore
        var database: AppDatabase
        var settings: AppSettings
    }

    /// A session whose origin is the system buffer at 100 s; the microphone buffer was at 2 s when the system buffer was at 130 s.
    private func fixture() throws -> Fixture {
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database)
        let store = SubtitleStore()
        let settings = AppSettings(defaults: UserDefaults(suiteName: "notchsub-tests-\(UUID().uuidString)")!)
        settings.transcribeMicrophone = true
        let channel = MicrophoneChannel(settings: settings, store: store, recorder: recorder) { _ in SilentEngine() }
        recorder.begin(originSeconds: 100, sourceLanguage: "en", targetLanguage: "zh-Hans", asrEngine: "whisper", asrModel: nil)
        channel.clock.update(channelSeconds: 2, sessionSeconds: { 130 })
        return Fixture(channel: channel, recorder: recorder, store: store, database: database, settings: settings)
    }

    private func segment(_ text: String, _ start: Double, _ end: Double) -> TranscriptSegment {
        TranscriptSegment(text: text, language: "en", start: start, end: end)
    }

    private func segments(_ fixture: Fixture) async throws -> [SegmentRecord] {
        await fixture.recorder.flush()
        return try await fixture.database.writer.read { try SegmentRecord.order(Column("startMs")).fetchAll($0) }
    }

    @Test func meAndRemoteLandOnTheSameSessionTimeline() async throws {
        let f = try fixture()
        // The other side speaks at system-buffer time 131 s, the user answers at microphone time 4 s (= session 132 s).
        f.recorder.record(segment("Can you hear me?", 131, 131.8))
        f.channel.handleConfirmed(segment("Yes, I can hear you.", 4, 5.5))

        let records = try await segments(f)
        #expect(records.map(\.channel) == [.remote, .me])
        #expect(records.map(\.startMs) == [31000, 32000])
        #expect(records[1].endMs == 33500)
        #expect(records[1].flags.isEmpty)
        // Shown in the notch as a "me" line with the same id as the record.
        #expect(f.store.lines.map(\.channel) == [.me])
        #expect(f.store.lines.first?.id == records[1].id)
        #expect(f.store.lines.first?.needsTranslation == false)
    }

    @Test func echoOfAnEarlierRemoteSentenceIsFlaggedAndHidden() async throws {
        let f = try fixture()
        f.channel.noteRemote(segment("The deploy is scheduled for Monday.", 130, 132.5))
        f.channel.handleConfirmed(segment("The deploy is scheduled for Monday", 2.3, 4.6))

        let records = try await segments(f)
        #expect(records.map(\.channel) == [.me])
        #expect(records[0].flags == [.echo])
        #expect(f.store.lines.isEmpty)
    }

    @Test func echoFoundLaterIsFlaggedAfterwardsAndRemovedFromTheNotch() async throws {
        let f = try fixture()
        f.channel.handleConfirmed(segment("The deploy is scheduled for Monday.", 2.3, 4.6))
        #expect(f.store.lines.count == 1)
        f.channel.noteRemote(segment("The deploy is scheduled for Monday.", 130, 132.5))

        let records = try await segments(f)
        #expect(records[0].flags == [.echo])
        #expect(f.store.lines.isEmpty)
    }

    @Test func hallucinationFlagsAreKeptAndNotShown() async throws {
        let f = try fixture()
        var thanks = segment("Thank you.", 6, 7)
        thanks.flags = [.possibleHallucination]
        f.channel.handleConfirmed(thanks)

        let records = try await segments(f)
        #expect(records[0].flags == [.possibleHallucination])
        #expect(records[0].channel == .me)
        #expect(f.store.lines.isEmpty)
    }

    @Test func turningTheSettingOffWithdrawsTheMicrophoneNotice() async throws {
        let f = try fixture()
        f.store.post("The microphone failed.", from: .microphone)
        f.settings.transcribeMicrophone = false
        for _ in 0 ..< 100 where f.store.primaryNotice != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(f.store.primaryNotice == nil)
    }
}

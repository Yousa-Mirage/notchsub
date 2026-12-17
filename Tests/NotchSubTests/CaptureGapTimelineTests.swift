import AVFoundation
import Foundation
import GRDB
import Testing
@testable import NotchSub

/// The capture stops for sleep and starts again on wake (`SystemCaptureSession.suspend` / `resume`) within
/// the same session. Drives the real capture session (on a fake tap) with the real buffers, recorder and
/// microphone clock.
@MainActor
@Suite struct CaptureGapTimelineTests {
    private let rate = SystemAudioCapture.targetSampleRate

    private func samples(_ seconds: Double) -> [Float] {
        (0 ..< Int(seconds * rate)).map { 0.3 * sin(Float($0) * 2 * .pi * 440 / Float(rate)) }
    }

    @Test func sleepGapKeepsTheArchiveAndBothChannelsAligned() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchsub-gap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database, audioDirectory: directory)
        let capture = CaptureFixture(recorder: recorder)
        let system = capture.buffer
        let microphone = SampleBuffer()
        let clock = ChannelClockAnchor()
        let rate = rate
        let sessionSeconds = { Double(system.totalCount()) / rate }
        let feedSystem = { (seconds: Double) in capture.source.emit(samples(seconds)) }
        let feedMicrophone = { (seconds: Double) in
            microphone.append(samples(seconds))
            clock.update(channelSeconds: Double(microphone.totalCount()) / rate, sessionSeconds: sessionSeconds)
        }
        // As the app does: the session begins (or continues) at the system buffer's position just before the tap starts.
        capture.delegate.willStart = {
            recorder.begin(
                originSeconds: sessionSeconds(), sourceLanguage: "en", targetLanguage: nil,
                asrEngine: "whisper", asrModel: nil, archiveAudio: true
            )
        }

        // Listening starts: the session origin is the system buffer's position.
        #expect(capture.session.start())
        let session = try #require(recorder.currentSession)
        feedSystem(3)
        // The microphone starts 3 s in.
        clock.invalidate()
        feedMicrophone(1)
        feedSystem(3)
        recorder.record(TranscriptSegment(text: "Before sleep.", language: "en", start: 4, end: 5))

        // Sleep: both captures stop and their buffers are cleared; the session stays open.
        capture.session.suspend()
        microphone.clear()
        #expect(capture.store.wantsListening)

        // Wake: the start path begins again (ignored: the session is still open) and the microphone re-anchors.
        capture.session.resume()
        await capture.waitUntil { capture.store.isCapturing }
        #expect(capture.store.isCapturing)
        #expect(recorder.currentSession?.id == session.id)
        clock.invalidate()
        feedSystem(1)
        feedMicrophone(0.5)
        feedSystem(1)
        recorder.record(TranscriptSegment(text: "After wake.", language: "en", start: 6.5, end: 7.5))
        // Microphone buffer time 1.2 s was session time 6.7 s (it was at 1.5 s when the session was at 7 s).
        let mine = try #require(clock.current).toSession(TranscriptSegment(text: "Me.", language: "en", start: 1.2, end: 1.4))
        recorder.record(mine, channel: .me)
        recorder.end()
        await recorder.flush()

        let segments = try await database.writer.read { try SegmentRecord.order(Column("startMs")).fetchAll($0) }
        #expect(segments.map(\.original) == ["Before sleep.", "After wake.", "Me."])
        #expect(segments.map(\.startMs) == [4000, 6500, 6700])
        #expect(Set(segments.map(\.sessionId)) == [session.id])

        // The archive holds the 8 s that were captured, without the time asleep, so sentence times stay positions in it.
        let stored = try #require(try await database.writer.read { try MeetingSession.fetchOne($0) })
        let file = try AVAudioFile(forReading: try #require(stored.audioURL(in: directory)))
        let seconds = Double(file.length) / file.fileFormat.sampleRate
        #expect(seconds >= 8 && seconds < 8.25)
    }
}

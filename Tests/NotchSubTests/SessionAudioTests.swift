import AVFoundation
import Foundation
import GRDB
import Testing
@testable import NotchSub

@Suite struct SessionAudioTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchsub-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func tone(seconds: Double) -> [Float] {
        (0 ..< Int(seconds * 16000)).map { 0.3 * sin(Float($0) * 2 * .pi * 440 / 16000) }
    }

    @Test func archivesSessionAudioAlongsideSegments() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database, audioDirectory: directory)
        recorder.begin(originSeconds: 0, sourceLanguage: "en", targetLanguage: nil, asrEngine: "whisper", asrModel: nil, archiveAudio: true)
        for _ in 0 ..< 20 { recorder.appendAudio(tone(seconds: 0.1)) }
        recorder.record(TranscriptSegment(text: "Hello.", language: "en", start: 0.2, end: 1.5))
        recorder.end()
        await recorder.flush()

        let session = try #require(try await database.writer.read { try MeetingSession.fetchOne($0) })
        let url = try #require(session.audioURL(in: directory))
        #expect(session.audioPath == url.lastPathComponent)
        #expect(url.pathExtension == "aac")
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 16000)
        #expect(file.fileFormat.channelCount == 1)
        // ADTS does not record the encoder delay, so the decoded length is less than 0.2 s longer.
        let seconds = Double(file.length) / file.fileFormat.sampleRate
        #expect(seconds >= 2.0 && seconds < 2.25)
    }

    @Test func noArchiveWhenDisabled() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database, audioDirectory: directory)
        recorder.begin(originSeconds: 0, sourceLanguage: nil, targetLanguage: nil, asrEngine: "whisper", asrModel: nil)
        recorder.appendAudio(tone(seconds: 0.5))
        recorder.record(TranscriptSegment(text: "Hi.", language: "en", start: 0, end: 0.5))
        recorder.end()
        await recorder.flush()
        let session = try #require(try await database.writer.read { try MeetingSession.fetchOne($0) })
        #expect(session.audioPath == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func emptySessionRemovesItsAudio() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase.inMemory()
        let recorder = MeetingRecorder(database: database, audioDirectory: directory)
        recorder.begin(originSeconds: 0, sourceLanguage: nil, targetLanguage: nil, asrEngine: "whisper", asrModel: nil, archiveAudio: true)
        recorder.appendAudio(tone(seconds: 0.5))
        recorder.end()
        await recorder.flush()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func audioSurvivesAnUnfinishedSession() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase.inMemory()
        // Simulates a crash: the encoder wrote part of the audio, the file was never closed, and the session never ended.
        let url = directory.appendingPathComponent("crashed.aac")
        let writer = try SessionAudioWriter(url: url)
        for _ in 0 ..< 20 { writer.append(tone(seconds: 0.1)) }
        try await database.writer.write { db in
            try MeetingSession(
                id: UUID(), startedAt: Date(), endedAt: nil, title: nil, sourceLanguage: nil, targetLanguage: nil,
                asrEngine: "whisper", asrModel: nil, audioPath: "orphan.aac", notes: nil
            ).insert(db)
        }
        let orphan = directory.appendingPathComponent("orphan.aac")
        FileManager.default.createFile(atPath: orphan.path, contents: Data([0]))
        // Wait for the encoding queue to finish writing (without closing).
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { continuation.resume() }
        }

        let readable = try AVAudioFile(forReading: url)
        #expect(readable.length > 16000)
        try database.closeUnfinishedSessions(audioDirectory: directory)
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        _ = writer
    }
}

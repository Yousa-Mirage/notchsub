import AVFoundation
import Foundation
import Testing
@testable import NotchSub

@Suite struct SpeechLocaleResolverTests {
    /// A subset of `SpeechTranscriber.supportedLocales` on macOS 27.
    private let supported = [
        "de_DE", "en_AU", "en_CA", "en_GB", "en_IN", "en_US", "en_ZA", "fr_CA", "fr_FR",
        "pt_BR", "pt_PT", "yue_CN", "zh_CN", "zh_HK", "zh_TW",
    ].map(Locale.init(identifier:))

    private func resolve(_ code: String, region: String?) -> String? {
        SpeechLocaleResolver.resolve(code, preferredRegion: region, supported: supported)?.identifier
    }

    @Test func usesTheMacsRegionWhenTheLanguageIsSpokenThere() {
        #expect(resolve("en", region: "GB") == "en_GB")
        #expect(resolve("fr", region: "CA") == "fr_CA")
    }

    @Test func otherwiseUsesTheLanguagesMainRegion() {
        // Not supported.equivalentTo's arbitrary pick (en_ZA).
        #expect(resolve("en", region: "CN") == "en_US")
        #expect(resolve("en", region: nil) == "en_US")
        #expect(resolve("pt", region: "TR") == "pt_BR")
        #expect(resolve("zh", region: "US") == "zh_CN")
        #expect(resolve("yue", region: nil) == "yue_CN")
    }

    @Test func respectsAnExplicitRegionOrScript() {
        #expect(resolve("en-AU", region: "US") == "en_AU")
        #expect(resolve("zh-Hant", region: nil) == "zh_TW")
        #expect(resolve("zh-Hant", region: "HK") == "zh_HK")
        #expect(resolve("zh-Hans", region: "TW") == "zh_CN")
    }

    @Test func unsupportedLanguages() {
        #expect(resolve("tr", region: "TR") == nil)
        #expect(resolve("auto", region: nil) == nil)
        #expect(SpeechLocaleResolver.resolve("en", preferredRegion: "US", supported: []) == nil)
    }
}

@Suite struct SpeechTimelineTests {
    @Test func absoluteTime() {
        let timeline = SpeechTimeline(originSeconds: 12.5)
        #expect(timeline.absolute(0) == 12.5)
        #expect(timeline.absolute(1.25) == 13.75)
    }

    @Test func nothingNew() {
        #expect(SpeechFeedChunk(samples: [1, 2, 3], total: 103, next: 103, origin: 0) == nil)
        #expect(SpeechFeedChunk(samples: [], total: 50, next: 50, origin: 50) == nil)
    }

    @Test func forwardsOnlyNewSamples() throws {
        // The snapshot covers absolute indices 100..<110; 100..<104 were forwarded before.
        let chunk = try #require(SpeechFeedChunk(samples: Array(repeating: 0, count: 10), total: 110, next: 104, origin: 40))
        #expect(chunk.range == 4 ..< 10)
        #expect(chunk.startOffset == 64)
        #expect(!chunk.gapBefore)
    }

    @Test func firstSnapshot() throws {
        let chunk = try #require(SpeechFeedChunk(samples: Array(repeating: 0, count: 8), total: 108, next: 100, origin: 100))
        #expect(chunk.range == 0 ..< 8)
        #expect(chunk.startOffset == 0)
        #expect(!chunk.gapBefore)
    }

    @Test func detectsSamplesTheBufferDiscarded() throws {
        // Next to forward was 90, but the buffer now starts at 100.
        let chunk = try #require(SpeechFeedChunk(samples: Array(repeating: 0, count: 10), total: 110, next: 90, origin: 0))
        #expect(chunk.range == 0 ..< 10)
        #expect(chunk.startOffset == 100)
        #expect(chunk.gapBefore)
    }
}

@Suite struct SpeechResultMapperTests {
    private typealias Result = SpeechResultMapper.Result

    private func mapper() -> SpeechResultMapper {
        SpeechResultMapper(timeline: SpeechTimeline(originSeconds: 10), language: "en")
    }

    private func segment(_ text: String, _ start: Double, _ end: Double) -> TranscriptSegment {
        TranscriptSegment(text: text, language: "en", start: start, end: end)
    }

    @Test func volatileResultsArePartial() {
        var mapper = mapper()
        #expect(mapper.handle(Result(text: "Good", start: 0.5, end: 0.8, isFinal: false)) == [.partial(segment("Good", 10.5, 10.8))])
        #expect(mapper.handle(Result(text: " Good morning ", start: 0.5, end: 1.2, isFinal: false))
            == [.partial(segment("Good morning", 10.5, 11.2))])
    }

    @Test func finalResultsAreConfirmedAndClearThePartial() {
        var mapper = mapper()
        _ = mapper.handle(Result(text: "Good morning every", start: 0.5, end: 1.4, isFinal: false))
        #expect(mapper.handle(Result(text: "Good morning everyone.", start: 0.5, end: 1.6, isFinal: true))
            == [.confirmed(segment("Good morning everyone.", 10.5, 11.6)), .partial(nil)])
    }

    @Test func aLaterVolatileResultStaysAfterTheFinalOne() {
        var mapper = mapper()
        _ = mapper.handle(Result(text: "Let's", start: 2, end: 2.3, isFinal: false))
        #expect(mapper.handle(Result(text: "Good morning.", start: 0.5, end: 1.6, isFinal: true))
            == [.confirmed(segment("Good morning.", 10.5, 11.6)), .partial(segment("Let's", 12, 12.3))])
    }

    @Test func emptyResults() {
        var mapper = mapper()
        #expect(mapper.handle(Result(text: " ", start: 0, end: 0.2, isFinal: false)).isEmpty)
        _ = mapper.handle(Result(text: "Uh", start: 0, end: 0.2, isFinal: false))
        #expect(mapper.handle(Result(text: "", start: 0, end: 0.3, isFinal: false)) == [.partial(nil)])
        #expect(mapper.handle(Result(text: "", start: 0, end: 0.3, isFinal: true)) == [.partial(nil)])
    }

    @Test func endIsNeverBeforeStart() {
        var mapper = mapper()
        #expect(mapper.handle(Result(text: "Hi.", start: 1, end: 0.5, isFinal: true)).first == .confirmed(segment("Hi.", 11, 11)))
    }
}

@Suite struct AnalyzerAudioConverterTests {
    @Test func passesMatchingFormatThrough() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false))
        let converter = try AnalyzerAudioConverter(sampleRate: 16000, to: format)
        let buffer = try converter.convert([0, 0.5, -0.5])
        #expect(buffer.frameLength == 3)
        #expect(buffer.floatChannelData![0][1] == 0.5)
    }

    @Test func convertsToInt16() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false))
        let converter = try AnalyzerAudioConverter(sampleRate: 16000, to: format)
        let buffer = try converter.convert([0, 0.5, -0.5, 1])
        #expect(buffer.format.commonFormat == .pcmFormatInt16)
        #expect(buffer.frameLength == 4)
        let values = (0 ..< 4).map { Int(buffer.int16ChannelData![0][$0]) }
        #expect(values[0] == 0)
        #expect(abs(values[1] - 16384) <= 1)
        #expect(abs(values[2] + 16384) <= 1)
        #expect(values[3] >= 32766)
    }
}

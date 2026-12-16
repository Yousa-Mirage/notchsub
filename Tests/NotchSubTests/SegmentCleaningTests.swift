import Testing
import WhisperKit
@testable import NotchSub

@Suite struct SegmentCleaningTests {
    private func clean(_ text: String, noSpeech: Float = 0, logprob: Float = 0, compression: Float = 1) -> WhisperStreamingEngine.CleanSegment? {
        WhisperStreamingEngine.clean(TranscriptionSegment(
            start: 1, end: 2, text: text, avgLogprob: logprob, compressionRatio: compression, noSpeechProb: noSpeech
        ))
    }

    @Test func keepsNormalSpeechUnflagged() throws {
        let segment = try #require(clean(" Let's get started.<|endoftext|>"))
        #expect(segment.text == "Let's get started.")
        #expect(segment.flags.isEmpty)
        #expect(segment.start == 1 && segment.end == 2)
    }

    @Test(arguments: ["", "   ", "<|0.00|>", "[Music]", "(applause)", "♪ ♪", "...", "*laughs*"])
    func dropsContentFreeSegments(_ text: String) {
        #expect(clean(text) == nil)
    }

    @Test(arguments: ["Thank you.", "Bye!", "you", "Thanks for watching!"])
    func flagsCommonHallucinations(_ text: String) throws {
        let segment = try #require(clean(text))
        #expect(segment.flags == [.possibleHallucination])
    }

    @Test func flagsLowConfidenceAndRepetition() throws {
        #expect(try #require(clean("maybe words", noSpeech: 0.8, logprob: -1)).flags == [.lowConfidence])
        #expect(try #require(clean("la la la la", compression: 3)).flags == [.repetitive])
        // Only one item over the threshold does not count as low confidence.
        #expect(try #require(clean("quiet but sure", noSpeech: 0.8, logprob: -0.2)).flags.isEmpty)
    }
}

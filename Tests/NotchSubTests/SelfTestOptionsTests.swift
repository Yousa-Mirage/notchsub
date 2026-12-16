import Testing
@testable import NotchSub

@Suite struct SelfTestOptionsTests {
    @Test func defaults() throws {
        let options = try #require(SelfTest.Options.parse(["a.wav"]))
        #expect(options.path == "a.wav")
        #expect(options.variant == ModelOption.default.variant)
        #expect(options.language == "en")
        #expect(options.speed == 1)
        #expect(options.outPath == nil)
        #expect(options.engine == .whisper)
    }

    @Test func engine() throws {
        #expect(try #require(SelfTest.Options.parse(["a.wav", "--engine", "speech"])).engine == .speech)
        #expect(try #require(SelfTest.Options.parse(["a.wav", "--engine", "whisper", "--lang", "auto"])).engine == .whisper)
    }

    @Test func allFlags() throws {
        let options = try #require(SelfTest.Options.parse(
            ["a.wav", "--model", "small", "--lang", "auto", "--speed", "2.5", "--out", "x.tsv", "--db", "m.sqlite"]
        ))
        #expect(options.variant == "small")
        #expect(options.language == nil)
        #expect(options.speed == 2.5)
        #expect(options.outPath == "x.tsv")
        #expect(options.databasePath == "m.sqlite")
    }

    @Test func legacyPositionalVariant() throws {
        let options = try #require(SelfTest.Options.parse(["a.wav", "small", "--lang", "de"]))
        #expect(options.variant == "small")
        #expect(options.language == "de")
    }

    @Test(arguments: [
        [String](),
        ["--lang", "en"],
        ["a.wav", "--speed", "0"],
        ["a.wav", "--speed", "fast"],
        ["a.wav", "--lang"],
        ["a.wav", "--bogus", "1"],
        ["a.wav", "--engine", "apple"],
        ["a.wav", "--engine"],
    ])
    func rejectsInvalid(_ args: [String]) {
        #expect(SelfTest.Options.parse(args) == nil)
    }
}

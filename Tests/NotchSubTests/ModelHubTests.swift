import Foundation
import Testing
@testable import NotchSub

@Suite struct ModelHubTests {
    @Test func normalizesEndpoints() {
        #expect(ModelHub.normalizedEndpoint("") == "https://huggingface.co")
        #expect(ModelHub.normalizedEndpoint("  ") == "https://huggingface.co")
        #expect(ModelHub.normalizedEndpoint("hf-mirror.com") == "https://hf-mirror.com")
        #expect(ModelHub.normalizedEndpoint("https://hf-mirror.com/") == "https://hf-mirror.com")
        #expect(ModelHub.normalizedEndpoint("http://10.0.0.2:8080/") == "http://10.0.0.2:8080")
        #expect(ModelHub.normalizedEndpoint("ftp://example.com") == nil)
        #expect(ModelHub.normalizedEndpoint("https://") == nil)
        #expect(ModelHub.endpoint(from: "ftp://example.com") == "https://huggingface.co")
    }

    @Test func guessesTokenizerRepository() {
        #expect(ModelHub.tokenizerRepo(for: "openai_whisper-large-v3-v20240930_turbo_632MB") == "openai/whisper-large-v3")
        #expect(ModelHub.tokenizerRepo(for: "distil-whisper_distil-large-v3") == "openai/whisper-large-v3")
        #expect(ModelHub.tokenizerRepo(for: "openai_whisper-large-v2_949MB") == "openai/whisper-large-v2")
        #expect(ModelHub.tokenizerRepo(for: "openai_whisper-small_216MB") == "openai/whisper-small")
        #expect(ModelHub.tokenizerRepo(for: "openai_whisper-tiny.en") == "openai/whisper-tiny.en")
        #expect(ModelHub.tokenizerRepo(for: "my-custom-model") == nil)
    }
}

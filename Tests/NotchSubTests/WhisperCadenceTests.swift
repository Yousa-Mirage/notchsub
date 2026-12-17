import Testing
@testable import NotchSub

@Suite struct WhisperCadenceTests {
    private let cadence = WhisperCadence()

    @Test func fastInferencesKeepTheShortestStep() {
        #expect(cadence.requiredNewAudio(lastInferenceSeconds: 0, contended: false) == 0.35)
        #expect(cadence.requiredNewAudio(lastInferenceSeconds: 0.2, contended: false) == 0.35)
    }

    @Test func slowInferencesBackOffUpToTheMaximum() {
        #expect(abs(cadence.requiredNewAudio(lastInferenceSeconds: 0.5, contended: false) - 0.8) < 1e-9)
        #expect(cadence.requiredNewAudio(lastInferenceSeconds: 0.9, contended: false) == 1.0)
        #expect(cadence.requiredNewAudio(lastInferenceSeconds: 5, contended: false) == 1.0)
    }

    @Test func anotherPipelineWaitingBacksOffFully() {
        #expect(cadence.requiredNewAudio(lastInferenceSeconds: 0.1, contended: true) == 1.0)
    }

    private func input(
        new: Double, required: Double = 0.35, voice: Bool = true, silence: Double = 0, pending: Bool = true
    ) -> WhisperCadence.Input {
        WhisperCadence.Input(
            newSeconds: new, requiredSeconds: required, newAudioHasVoice: voice,
            trailingSilence: silence, hasPending: pending, finalizeSilence: 0.6
        )
    }

    @Test func waitsUntilTheRequiredAudioArrived() {
        #expect(cadence.decide(input(new: 0.5, required: 0.8)) == .wait)
        #expect(cadence.decide(input(new: 0.8, required: 0.8)) == .transcribe)
        #expect(cadence.decide(input(new: 0.8, required: 0.8, voice: false, pending: false)) == .transcribe)
    }

    @Test func anEndedSentenceIsConfirmedWithoutWaitingForTheCadence() {
        #expect(cadence.decide(input(new: 0.4, required: 1.0, voice: false, silence: 0.6)) == .transcribe)
        // But never on less than the shortest step.
        #expect(cadence.decide(input(new: 0.2, required: 1.0, voice: false, silence: 0.9)) == .wait)
        // Trailing silence without an open sentence does not hurry a round.
        #expect(cadence.decide(input(new: 0.4, required: 1.0, silence: 0.9, pending: false)) == .wait)
    }

    @Test func silenceAddedToAnOpenSentenceWaits() {
        #expect(cadence.decide(input(new: 0.9, required: 0.8, voice: false, silence: 0.4)) == .wait)
        // Once the silence is long enough the sentence is confirmed.
        #expect(cadence.decide(input(new: 1.1, required: 0.8, voice: false, silence: 0.6)) == .transcribe)
    }
}

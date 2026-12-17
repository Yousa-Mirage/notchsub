import SwiftUI

/// The done screen: how meetings work, and a button to start.
struct WelcomeDoneStep: View {
    let model: WelcomeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            WelcomeStepHeader(title: "You’re all set", detail: "Here is how NotchSub works:")
            VStack(alignment: .leading, spacing: 10) {
                Label("Click the notch, or the NotchSub icon in the menu bar, to start subtitles.", systemImage: "cursorarrow.click")
                Label("Pause stops listening but keeps the meeting open; Resume continues the same meeting.", systemImage: "pause.circle")
                Label("End Meeting saves the meeting to Meeting Records.", systemImage: "stop.circle")
                Label("You can hide the subtitles while they run: a red dot next to the notch shows that NotchSub is listening.", systemImage: "record.circle")
            }
            .fixedSize(horizontal: false, vertical: true)
            if !model.speechRecognitionReady {
                HStack {
                    Label("Speech recognition isn’t set up yet.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Button("Set Up") { model.step = .speech }
                }
            }
            HStack {
                Spacer()
                Button("Start Subtitles") { model.startSubtitles() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.speechRecognitionReady)
            }
            .padding(.top, 8)
        }
    }
}

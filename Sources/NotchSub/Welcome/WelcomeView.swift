import SwiftUI

/// The welcome window: three setup steps and a done screen, with Back and Continue at the bottom.
struct WelcomeView: View {
    @Bindable var model: WelcomeModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                content
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
        .frame(width: 580, height: 560)
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .languages: WelcomeLanguagesStep(model: model)
        case .speech: WelcomeSpeechStep(model: model)
        case .permissions: WelcomePermissionsStep(model: model)
        case .done: WelcomeDoneStep(model: model)
        }
    }

    private var footer: some View {
        HStack {
            if let index = WelcomeModel.Step.settingSteps.firstIndex(of: model.step) {
                Text("Step \(index + 1) of \(WelcomeModel.Step.settingSteps.count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            if model.step != .languages {
                Button("Back") { model.back() }
            }
            if model.step != .done {
                Button("Continue") { model.next() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// The title and introduction of a step.
struct WelcomeStepHeader: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.title2.weight(.semibold))
            Text(detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 8)
    }
}

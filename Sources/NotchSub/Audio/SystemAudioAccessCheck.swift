import Foundation
import Observation

/// Checks the System Audio Recording permission for the welcome window: starts a short-lived process tap (the
/// first start shows the macOS prompt) and listens until it hears something or `duration` has passed.
///
/// macOS can't be asked whether the permission is granted (see `SystemAudioPermission`), and a denied tap delivers
/// digital silence, which is also what an allowed tap hears while nothing plays. So the result is only certain when
/// sound arrives; silence while another app plays audio means access is most likely off.
@MainActor
@Observable
final class SystemAudioAccessCheck {
    enum State: Equatable {
        case notChecked
        case checking
        /// Sound arrived: NotchSub can hear the Mac.
        case allowed
        /// Only silence arrived. `otherAppPlaying`: another app was playing audio meanwhile (so access is most
        /// likely off); otherwise nothing could be confirmed.
        case silent(otherAppPlaying: Bool)
        /// The tap couldn't be started.
        case failed(String)
    }

    private(set) var state: State = .notChecked
    @ObservationIgnored private var task: Task<Void, Never>?

    /// How long to listen for sound.
    nonisolated static let duration: Duration = .seconds(10)

    func run(duration: Duration = SystemAudioAccessCheck.duration) {
        task?.cancel()
        state = .checking
        let capture = SystemAudioCapture()
        let meter = CaptureLevelMeter()
        capture.onLevel = { meter.record($0) }
        do {
            try capture.start()
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        task = Task { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: duration)
            var heard = false
            while !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(250))
                // Digital silence is exactly zero; anything above it is real sound.
                if meter.drain().peak > 0 {
                    heard = true
                    break
                }
            }
            capture.stop()
            guard let self, !Task.isCancelled else { return }
            state = heard ? .allowed : .silent(otherAppPlaying: OutputActivity.isOtherProcessPlaying())
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if state == .checking { state = .notChecked }
    }
}

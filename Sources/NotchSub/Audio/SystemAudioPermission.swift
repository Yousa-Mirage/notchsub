import Foundation

/// The "System Audio Recording" permission (Privacy & Security → Screen & System Audio Recording) that the process
/// tap needs.
///
/// macOS has no public API to read this permission: the TCC service behind it (`kTCCServiceAudioCapture`) is
/// queried only by private SPI, `AVAudioApplication.recordPermission` covers the microphone, and
/// `CGPreflightScreenCaptureAccess` covers screen recording. The prompt appears when a tap is first started; a
/// denied tap is created and runs normally but delivers only digital silence. So NotchSub infers it: see
/// `SilentStartDetector` (listening) and `SystemAudioAccessCheck` (the welcome window).
enum SystemAudioPermission {
    /// System Settings → Privacy & Security → Screen & System Audio Recording, scrolled to "System Audio Recording
    /// Only". `Privacy_AudioCapture` is the anchor System Settings' privacy extension registers for it (macOS 14.4+).
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!

    /// Shown when the tap is refused, or hears only digital silence although another app plays audio.
    static var deniedMessage: String {
        String(localized: "NotchSub can’t hear your Mac. Allow it in System Settings → Privacy & Security → Screen & System Audio Recording.")
    }
}

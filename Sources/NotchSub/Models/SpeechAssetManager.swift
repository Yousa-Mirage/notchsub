import Foundation
import Observation

/// State of the Apple speech assets for the "Manage Models" sheet: the asset for the current spoken language
/// and the locales NotchSub has reserved. Only these are shown; this is not a general asset browser.
@MainActor
@Observable
final class SpeechAssetManager {
    static let shared = SpeechAssetManager()

    /// Source-language code the state below belongs to; `nil` for automatic detection.
    private(set) var languageCode: String?
    /// Apple Speech locale for `languageCode`; `nil` if there is none (automatic or unsupported).
    private(set) var locale: Locale?
    /// `nil` while checking.
    private(set) var status: SpeechAssets.Status?
    /// Progress of a download started here.
    private(set) var downloadProgress: Double?
    /// Locales NotchSub has reserved (the system keeps their assets).
    private(set) var reservedLocales: [Locale] = []
    var maximumReservedLocales: Int { SpeechAssets.maximumReservedLocales }
    var errorMessage: String?
    /// Called after an asset was installed.
    var onInstalled: (() -> Void)?

    private var installTask: Task<Void, Never>?

    var isDownloading: Bool { installTask != nil }

    /// Re-reads the state for a source language (`nil` = automatic detection).
    func refresh(languageCode: String?) async {
        if languageCode != self.languageCode {
            self.languageCode = languageCode
            locale = nil
            status = nil
        }
        let locale = await SpeechAssets.locale(for: languageCode)
        let status: SpeechAssets.Status? = if let locale { await SpeechAssets.status(for: locale) } else { nil }
        let reserved = await SpeechAssets.reservedLocales
        // The language changed while checking.
        guard languageCode == self.languageCode else { return }
        self.locale = locale
        if !isDownloading { self.status = status }
        reservedLocales = reserved.sorted { $0.identifier < $1.identifier }
    }

    /// Reserves the current locale and downloads its asset if needed.
    func install() {
        guard let locale, installTask == nil else { return }
        errorMessage = nil
        status = .downloading
        downloadProgress = 0
        installTask = Task { [weak self] in
            var failure: Error?
            do {
                try await SpeechAssets.install(locale) { [weak self] fraction in
                    Task { @MainActor in self?.updateProgress(fraction) }
                }
            } catch {
                failure = error
            }
            guard let self else { return }
            installTask = nil
            downloadProgress = nil
            if let failure {
                errorMessage = failure.localizedDescription
            } else {
                onInstalled?()
            }
            await refresh(languageCode: languageCode)
        }
    }

    private func updateProgress(_ fraction: Double) {
        guard isDownloading else { return }
        downloadProgress = fraction
    }

    /// Gives up NotchSub's reservation of a locale; macOS may then remove the asset.
    func release(_ locale: Locale) {
        Task {
            await SpeechAssets.release(locale)
            await refresh(languageCode: languageCode)
        }
    }

    /// Display name of a locale, e.g. "English (United States)".
    static func displayName(for locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }
}

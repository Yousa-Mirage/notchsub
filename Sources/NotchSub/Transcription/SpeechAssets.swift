import Foundation
import Speech

/// Chooses the `SpeechTranscriber` locale for a source language.
///
/// `SpeechTranscriber.supportedLocale(equivalentTo:)` is not used: for a bare "en" it returns an arbitrary
/// region (en_ZA on macOS 27), so the region is chosen here.
enum SpeechLocaleResolver {
    /// - Parameters:
    ///   - code: Source-language code as used by the settings and Whisper ("en", "zh", "zh-Hant", "en-GB", …).
    ///   - preferredRegion: The Mac's region (e.g. "GB"); used when the language is spoken there.
    ///   - supported: `SpeechTranscriber.supportedLocales`.
    /// - Returns: `nil` if no supported locale speaks this language.
    static func resolve(_ code: String, preferredRegion: String?, supported: [Locale]) -> Locale? {
        let wanted = Locale.Language(identifier: code)
        guard let language = wanted.languageCode?.identifier else { return nil }
        var pool = supported.filter { $0.language.languageCode?.identifier == language }
        guard !pool.isEmpty else { return nil }

        // "zh-Hant" → prefer the locales written in that script (zh_TW, zh_HK).
        if let script = wanted.script?.identifier {
            let sameScript = pool.filter { maximal($0.language).script?.identifier == script }
            if !sameScript.isEmpty { pool = sameScript }
        }
        let regions = [wanted.region?.identifier, preferredRegion, maximal(wanted).region?.identifier]
        for case let region? in regions {
            if let match = pool.first(where: { $0.region?.identifier == region }) { return match }
        }
        return pool.min { $0.identifier < $1.identifier }
    }

    /// "zh" → "zh-Hans-CN", "zh_TW" → "zh-Hant-TW".
    private static func maximal(_ language: Locale.Language) -> Locale.Language {
        Locale.Language(identifier: language.maximalIdentifier)
    }
}

/// The Apple speech assets NotchSub uses (one per source language), managed through `AssetInventory`.
///
/// An app has to reserve a locale before it can use it; the system keeps the assets of reserved locales and may
/// remove the others. An asset that macOS already has (e.g. for dictation) is reserved without downloading.
enum SpeechAssets {
    enum Status: Equatable {
        /// The language has no Apple speech model (or this Mac can't run SpeechTranscriber).
        case unsupported
        /// Not reserved by NotchSub. `onDevice`: macOS already has the asset, so reserving it downloads nothing.
        case notInstalled(onDevice: Bool)
        case downloading
        /// Reserved by NotchSub and ready to use.
        case installed
    }

    enum AssetError: LocalizedError {
        case tooManyLocales(Int)

        var errorDescription: String? {
            switch self {
            case let .tooManyLocales(limit):
                String(localized: "NotchSub can keep speech models for at most \(limit) languages. Remove one in Settings → Speech Recognition and try again.")
            }
        }
    }

    /// The module whose assets are checked and installed. Must match the preset `SpeechAnalyzerEngine` uses.
    static func module(for locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
    }

    /// The locale to transcribe a source language with; `nil` for automatic detection, an unsupported language,
    /// or a Mac that can't run SpeechTranscriber.
    static func locale(for code: String?) async -> Locale? {
        guard let code, SpeechTranscriber.isAvailable else { return nil }
        return SpeechLocaleResolver.resolve(
            code, preferredRegion: Locale.current.region?.identifier, supported: await SpeechTranscriber.supportedLocales
        )
    }

    static func status(for locale: Locale) async -> Status {
        switch await AssetInventory.status(forModules: [module(for: locale)]) {
        case .unsupported: return .unsupported
        case .downloading: return .downloading
        case .installed: return .installed
        case .supported:
            let onDevice = await SpeechTranscriber.installedLocales.contains { $0.identifier == locale.identifier }
            return .notInstalled(onDevice: onDevice)
        @unknown default: return .unsupported
        }
    }

    /// Reserves the locale and downloads its asset if needed. `progress` (0…1) may be called from any thread.
    static func install(_ locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {
        let request: AssetInstallationRequest?
        do {
            request = try await AssetInventory.assetInstallationRequest(supporting: [module(for: locale)])
        } catch let error as SFSpeechError where error.code == .tooManyAssetLocalesAllocated {
            throw AssetError.tooManyLocales(AssetInventory.maximumReservedLocales)
        }
        // `nil`: nothing to download (the request still reserves the locale).
        guard let request else { return }
        let poller = Task {
            while !Task.isCancelled {
                progress(request.progress.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { poller.cancel() }
        try await request.downloadAndInstall()
        progress(1)
    }

    /// Gives up NotchSub's reservation; macOS may then delete the asset if no other app uses it.
    @discardableResult
    static func release(_ locale: Locale) async -> Bool {
        await AssetInventory.release(reservedLocale: locale)
    }

    static var reservedLocales: [Locale] {
        get async { await AssetInventory.reservedLocales }
    }

    static var maximumReservedLocales: Int { AssetInventory.maximumReservedLocales }
}

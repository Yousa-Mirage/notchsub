import SwiftUI

/// "Apple Speech" section of Settings → Speech Recognition: the speech asset for the current spoken language
/// (status, download, remove) and the other languages NotchSub keeps (reserves).
struct SpeechAssetSection: View {
    let settings: AppSettings
    let manager: SpeechAssetManager

    /// The language whose removal waits for confirmation.
    @State private var pendingRemoval: Locale?

    var body: some View {
        Section {
            currentRow
            if let error = manager.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
            ForEach(otherReserved, id: \.identifier) { locale in
                HStack {
                    Text(SpeechAssetManager.displayName(for: locale))
                    Spacer()
                    Text("Installed").foregroundStyle(.secondary)
                    Button("Remove") { pendingRemoval = locale }
                }
            }
        } header: {
            HStack {
                Text("Apple Speech")
                Spacer()
                Text("\(manager.reservedLocales.count) of \(manager.maximumReservedLocales) languages kept")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        } footer: {
            Text("macOS stores Apple speech models and shares them between apps. NotchSub keeps the languages it uses; after you remove one, macOS may delete it when no other app needs it.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .task(id: settings.sourceLanguage) {
            await manager.refresh(languageCode: settings.source.recognitionCode)
        }
        .confirmationDialog(
            "Remove “\(pendingRemoval.map(SpeechAssetManager.displayName(for:)) ?? "")”?",
            isPresented: Binding(isPresent: $pendingRemoval),
            presenting: pendingRemoval
        ) { locale in
            Button("Remove", role: .destructive) { manager.release(locale) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("NotchSub stops keeping this language. macOS may delete its speech model when no other app needs it; you can download it again later.")
        }
    }

    @ViewBuilder
    private var currentRow: some View {
        if settings.source == .auto {
            Text("Apple Speech needs a specific spoken language (General tab).")
                .foregroundStyle(.secondary)
        } else if manager.languageCode != settings.source.recognitionCode || (manager.locale != nil && manager.status == nil) {
            HStack {
                Text(settings.source.name)
                Spacer()
                ProgressView().controlSize(.small)
            }
        } else if let locale = manager.locale, let status = manager.status, status != .unsupported {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SpeechAssetManager.displayName(for: locale)).fontWeight(.medium)
                    Text("Current spoken language").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                statusView(status)
                actions(locale, status: status)
            }
            .padding(.vertical, 2)
        } else {
            Text("Apple Speech doesn’t support \(settings.source.name).")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func statusView(_ status: SpeechAssets.Status) -> some View {
        switch status {
        case .downloading:
            if let fraction = manager.downloadProgress {
                HStack(spacing: 6) {
                    ProgressView(value: fraction).frame(width: 80)
                    Text(verbatim: "\(Int(fraction * 100))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Downloading…").foregroundStyle(.secondary)
                }
            }
        case .notInstalled(onDevice: true):
            Text("On this Mac, not kept").foregroundStyle(.secondary)
        case .notInstalled(onDevice: false):
            Text("Not downloaded").foregroundStyle(.secondary)
        case .installed:
            if isInUse(manager.locale) {
                Text("In Use").foregroundStyle(.green)
            } else {
                Text("Installed").foregroundStyle(.secondary)
            }
        case .unsupported:
            EmptyView()
        }
    }

    @ViewBuilder
    private func actions(_ locale: Locale, status: SpeechAssets.Status) -> some View {
        switch status {
        case .notInstalled(onDevice: true):
            Button("Keep") { manager.install() }
        case .notInstalled(onDevice: false):
            Button("Download") { manager.install() }
        case .installed:
            Button("Remove") { pendingRemoval = locale }
                .disabled(isInUse(locale))
                .help(isInUse(locale) ? String(localized: "Apple Speech is using this language. Switch to Whisper or another spoken language before removing it.") : "")
        case .downloading, .unsupported:
            EmptyView()
        }
    }

    /// Apple Speech is the selected engine and this is the current spoken language's locale.
    private func isInUse(_ locale: Locale?) -> Bool {
        settings.transcriptionEngine == .speech && locale != nil && locale == manager.locale
    }

    private var otherReserved: [Locale] {
        manager.reservedLocales.filter { $0.identifier != manager.locale?.identifier }
    }
}

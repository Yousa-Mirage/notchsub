import AppKit
import SwiftUI

/// Model management page: downloaded models, downloadable models, download endpoint, import, and cleanup. Opened as a sheet in the Settings window.
struct ModelsSettingsView: View {
    @Bindable var settings: AppSettings
    let manager: ModelManager
    let store: SubtitleStore
    /// If the current model failed to load earlier (e.g. offline), reload it after the download finishes here.
    var onModelChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pendingDelete: InstalledModel?
    @State private var confirmingCleanup = false
    @State private var alertMessage: String?
    private var speechAssets: SpeechAssetManager { .shared }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                overviewSection
                installedSection
                availableSection
                endpointSection
                SpeechAssetSection(settings: settings, manager: speechAssets)
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 640, height: 620)
        .task {
            manager.refresh()
            manager.refreshCatalog()
            let settings = settings
            let store = store
            let reload = onModelChanged
            manager.onDownloadFinished = { variant in
                guard variant == settings.modelVariant else { return }
                switch store.engineState {
                case .failed, .idle: reload()
                default: break
                }
            }
            speechAssets.onInstalled = {
                if case .failed = store.engineState { reload() }
            }
        }
        .confirmationDialog(
            "Delete “\(pendingDelete.map { ModelManager.displayName(for: $0.variant) } ?? "")”?",
            isPresented: Binding(isPresent: $pendingDelete),
            presenting: pendingDelete
        ) { model in
            Button("Delete", role: .destructive) { delete(model.variant) }
            Button("Cancel", role: .cancel) {}
        } message: { model in
            Text("This frees \(ModelManager.formatBytes(model.sizeBytes)) of disk space. Downloaded models can be downloaded again; imported models cannot.")
        }
        .confirmationDialog(
            "Delete \(manager.cleanupCandidates.count) unused models?",
            isPresented: $confirmingCleanup
        ) {
            Button("Delete", role: .destructive) { manager.cleanUp() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(cleanupMessage)
        }
        .errorAlert($alertMessage)
    }

    // MARK: - Sections

    private var overviewSection: some View {
        Section {
            LabeledContent("Disk usage") {
                Text(ModelManager.formatBytes(manager.totalBytes)).monospacedDigit()
            }
            HStack {
                Button("Clean Up Unused Models…") { confirmingCleanup = true }
                    .disabled(manager.cleanupCandidates.isEmpty)
                Button("Import Model Folder…") { importFolder() }
                    .disabled(manager.isImporting)
                if manager.isImporting {
                    ProgressView().controlSize(.small)
                    Text("Importing…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Show in Finder") { manager.revealModelsFolder() }
            }
        } footer: {
            Text("The first time a model is used, macOS compiles it for the Neural Engine. This can take a few minutes; later launches are fast.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var installedSection: some View {
        Section("Downloaded") {
            if manager.installedModels.isEmpty {
                Text("No models downloaded yet.").foregroundStyle(.secondary)
            }
            ForEach(manager.installedModels) { model in
                row(model.variant, model: model)
            }
        }
    }

    private var availableSection: some View {
        Section {
            ForEach(manager.downloadableVariants, id: \.self) { variant in
                row(variant, model: nil)
            }
        } header: {
            HStack {
                Text("Available")
                Spacer()
                if manager.isFetchingCatalog {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Refresh") { manager.refreshCatalog() }
                        .buttonStyle(.borderless)
                        .font(.callout)
                }
            }
        } footer: {
            if manager.catalog?.isFallback == true {
                Text("Couldn’t reach the download source. Only the built-in models are listed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var endpointSection: some View {
        Section {
            TextField("Address", text: $settings.modelEndpoint, prompt: Text(verbatim: ModelHub.defaultEndpoint))
                .onSubmit { manager.refreshCatalog() }
            HStack {
                Button("Hugging Face") { setEndpoint("") }
                Button { setEndpoint(ModelHub.mirrorEndpoint) } label: { Text(verbatim: "hf-mirror.com") }
            }
            if ModelHub.normalizedEndpoint(settings.modelEndpoint) == nil {
                Text("This address is not valid. The official Hugging Face address will be used.")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Download Source")
        } footer: {
            Text("If huggingface.co is slow or blocked, use a mirror such as https://hf-mirror.com. Leave empty for the official address.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Rows

    private func row(_ variant: String, model: InstalledModel?) -> some View {
        let status = effectiveStatus(variant)
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(ModelManager.displayName(for: variant)).fontWeight(.medium)
                    if manager.isRecommended(variant) {
                        Text("Recommended for this Mac")
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.tint.opacity(0.15), in: Capsule())
                    }
                }
                Text(caption(variant, model: model))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if let error = manager.errors[variant] {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                }
            }
            Spacer(minLength: 8)
            statusView(status)
            actions(variant, model: model, status: status)
        }
        .padding(.vertical, 2)
    }

    private func caption(_ variant: String, model: InstalledModel?) -> String {
        var parts: [String] = []
        let option = ModelOption.find(variant)
        if option != nil { parts.append(variant) }
        if let model {
            parts.append(ModelManager.formatBytes(model.sizeBytes))
        } else if let option {
            parts.append(option.detail)
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func statusView(_ status: ModelManager.Status) -> some View {
        switch status {
        case .notDownloaded:
            EmptyView()
        case let .downloading(fraction):
            HStack(spacing: 6) {
                ProgressView(value: fraction).frame(width: 80)
                Text(verbatim: "\(Int(fraction * 100))%")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)
            }
        case .incomplete:
            Text("Incomplete").foregroundStyle(.orange)
        case .installed:
            Text("Downloaded").foregroundStyle(.secondary)
        case .inUse:
            Text("In Use").foregroundStyle(.green)
        }
    }

    @ViewBuilder
    private func actions(_ variant: String, model: InstalledModel?, status: ModelManager.Status) -> some View {
        HStack(spacing: 4) {
            switch status {
            case .notDownloaded:
                Button("Download") { manager.download(variant) }
            case .downloading:
                if manager.isDownloading(variant) {
                    Button("Cancel") { manager.cancelDownload(variant) }
                }
            case .incomplete:
                Button("Resume") { manager.download(variant) }
            case .installed:
                Button("Use") { settings.modelVariant = variant }
            case .inUse:
                EmptyView()
            }
            if model != nil {
                Button {
                    manager.reveal(variant)
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                Button {
                    pendingDelete = model
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(!manager.canDelete(variant))
                .help(manager.canDelete(variant) ? String(localized: "Delete") : String(localized: "This model is in use. Switch to another model before deleting it."))
            }
        }
    }

    // MARK: - Actions

    /// If the current model is being downloaded by the engine itself (found not downloaded at launch), also show it as downloading (this download cannot be cancelled here).
    private func effectiveStatus(_ variant: String) -> ModelManager.Status {
        if variant == settings.modelVariant, !manager.isDownloading(variant),
           case let .downloading(fraction) = store.engineState {
            return .downloading(fraction)
        }
        return manager.status(for: variant)
    }

    private var cleanupMessage: String {
        let candidates = manager.cleanupCandidates
        let bytes = candidates.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let names = candidates.map { ModelManager.displayName(for: $0.variant) }.joined(separator: "\n")
        return String(localized: "This frees \(ModelManager.formatBytes(bytes)) of disk space. The model in use is kept.") + "\n\n" + names
    }

    private func delete(_ variant: String) {
        do {
            try manager.delete(variant)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func setEndpoint(_ value: String) {
        settings.modelEndpoint = value
        manager.refreshCatalog()
    }

    private func importFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Import")
        panel.message = String(localized: "Choose a WhisperKit model folder containing AudioEncoder.mlmodelc, TextDecoder.mlmodelc and MelSpectrogram.mlmodelc.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                _ = try await manager.importModel(from: url)
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }
}

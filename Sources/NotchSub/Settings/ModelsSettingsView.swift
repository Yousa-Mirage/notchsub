import AppKit
import SwiftUI

/// 模型管理页：已下载的模型、可下载的模型、下载源、导入和清理。在设置窗口里以表单（sheet）打开。
struct ModelsSettingsView: View {
    @Bindable var settings: AppSettings
    let manager: ModelManager
    let store: SubtitleStore
    /// 当前模型之前没加载成功（比如离线），在这里下载完成后用它重新加载。
    var onModelChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pendingDelete: InstalledModel?
    @State private var confirmingCleanup = false
    @State private var alertMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                overviewSection
                installedSection
                availableSection
                endpointSection
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button(L("Done")) { dismiss() }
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
        }
        // 引擎自己下载完当前模型后，列表里的状态跟着更新（下载过程中不扫）。
        .onChange(of: store.engineState) { _, state in
            if case .downloading = state { return }
            manager.refresh()
        }
        .confirmationDialog(
            L("Delete “%@”?", pendingDelete.map { ModelManager.displayName(for: $0.variant) } ?? ""),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { model in
            Button(L("Delete"), role: .destructive) { delete(model.variant) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { model in
            Text(L("This frees %@ of disk space. Downloaded models can be downloaded again; imported models cannot.", ModelManager.formatBytes(model.sizeBytes)))
        }
        .confirmationDialog(
            L("Delete %d unused models?", manager.cleanupCandidates.count),
            isPresented: $confirmingCleanup
        ) {
            Button(L("Delete"), role: .destructive) { manager.cleanUp() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(cleanupMessage)
        }
        .alert(
            L("Something went wrong"),
            isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })
        ) {
            Button(L("OK")) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - 分区

    private var overviewSection: some View {
        Section {
            LabeledContent(L("Disk usage")) {
                Text(ModelManager.formatBytes(manager.totalBytes)).monospacedDigit()
            }
            HStack {
                Button(L("Clean Up Unused Models…")) { confirmingCleanup = true }
                    .disabled(manager.cleanupCandidates.isEmpty)
                Button(L("Import Model Folder…")) { importFolder() }
                    .disabled(manager.isImporting)
                if manager.isImporting {
                    ProgressView().controlSize(.small)
                    Text(L("Importing…")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("Show in Finder")) { manager.revealModelsFolder() }
            }
        } footer: {
            Text(L("The first time a model is used, macOS compiles it for the Neural Engine. This can take a few minutes; later launches are fast."))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var installedSection: some View {
        Section(L("Downloaded")) {
            if manager.installedModels.isEmpty {
                Text(L("No models downloaded yet.")).foregroundStyle(.secondary)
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
                Text(L("Available"))
                Spacer()
                if manager.isFetchingCatalog {
                    ProgressView().controlSize(.small)
                } else {
                    Button(L("Refresh")) { manager.refreshCatalog() }
                        .buttonStyle(.borderless)
                        .font(.callout)
                }
            }
        } footer: {
            if manager.catalog?.isFallback == true {
                Text(L("Couldn’t reach the download source. Only the built-in models are listed."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var endpointSection: some View {
        Section {
            TextField(L("Address"), text: $settings.modelEndpoint, prompt: Text(verbatim: ModelHub.defaultEndpoint))
                .onSubmit { manager.refreshCatalog() }
            HStack {
                Button(L("Hugging Face")) { setEndpoint("") }
                Button { setEndpoint(ModelHub.mirrorEndpoint) } label: { Text(verbatim: "hf-mirror.com") }
            }
            if ModelHub.normalizedEndpoint(settings.modelEndpoint) == nil {
                Text(L("This address is not valid. The official Hugging Face address will be used."))
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text(L("Download Source"))
        } footer: {
            Text(L("If huggingface.co is slow or blocked, use a mirror such as https://hf-mirror.com. Leave empty for the official address."))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 行

    private func row(_ variant: String, model: InstalledModel?) -> some View {
        let status = effectiveStatus(variant)
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(ModelManager.displayName(for: variant)).fontWeight(.medium)
                    if manager.isRecommended(variant) {
                        Text(L("Recommended for this Mac"))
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
        let option = ModelOption.all.first { $0.variant == variant }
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
            Text(L("Incomplete")).foregroundStyle(.orange)
        case .installed:
            Text(L("Downloaded")).foregroundStyle(.secondary)
        case .inUse:
            Text(L("In Use")).foregroundStyle(.green)
        }
    }

    @ViewBuilder
    private func actions(_ variant: String, model: InstalledModel?, status: ModelManager.Status) -> some View {
        HStack(spacing: 4) {
            switch status {
            case .notDownloaded:
                Button(L("Download")) { manager.download(variant) }
            case .downloading:
                if manager.isDownloading(variant) {
                    Button(L("Cancel")) { manager.cancelDownload(variant) }
                }
            case .incomplete:
                Button(L("Resume")) { manager.download(variant) }
            case .installed:
                Button(L("Use")) { settings.modelVariant = variant }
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
                .help(L("Show in Finder"))
                Button {
                    pendingDelete = model
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(!manager.canDelete(variant))
                .help(manager.canDelete(variant) ? L("Delete") : L("This model is in use. Switch to another model before deleting it."))
            }
        }
    }

    // MARK: - 操作

    /// 当前模型如果正由引擎自己下载（启动时发现没下载），也显示成下载中（这种下载不能在这里取消）。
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
        return L("This frees %@ of disk space. The model in use is kept.", ModelManager.formatBytes(bytes)) + "\n\n" + names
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
        panel.prompt = L("Import")
        panel.message = L("Choose a WhisperKit model folder containing AudioEncoder.mlmodelc, TextDecoder.mlmodelc and MelSpectrogram.mlmodelc.")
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

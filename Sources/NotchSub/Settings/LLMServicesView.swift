import AppKit
import SwiftUI

/// The "LLM Services" window: service list on the left, editing and connection testing on the right.
struct LLMServicesView: View {
    @Bindable var model: LLMServicesModel
    let targetCode: String
    @State private var selection: UUID?

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(model.profiles, selection: $selection) { profile in
                    HStack {
                        Image(systemName: profile.isLocal ? "cpu" : "cloud")
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(profile.name).lineLimit(1)
                            Text(profile.kind == .appleOnDevice ? String(localized: "On-device") : profile.model.isEmpty ? profile.hostDescription : profile.model)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .tag(profile.id)
                }
                Divider()
                HStack {
                    Menu {
                        ForEach(LLMPreset.all) { preset in
                            Button(preset.id == "custom" ? String(localized: "Other OpenAI-compatible service") : preset.name) {
                                selection = model.add(preset)?.id
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Add a service")
                    Spacer()
                }
                .padding(8)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            if let profile = model.profile(id: selection) {
                LLMProfileEditor(model: model, original: profile, targetCode: targetCode)
                    .id(profile.id)
            } else {
                ContentUnavailableView(
                    String(localized: "No Service Selected"),
                    systemImage: "sparkles",
                    description: Text("Add a local service (Ollama, LM Studio, Apple Intelligence) or a cloud API with the + button. NotchSub only calls these services; models are installed and managed in their own apps.")
                )
            }
        }
        .frame(minWidth: 760, minHeight: 520)
        .onAppear { selection = selection ?? model.profiles.first?.id }
        .errorAlert($model.errorMessage)
    }
}

private struct LLMProfileEditor: View {
    let model: LLMServicesModel
    let original: LLMProfile
    let targetCode: String

    @State private var draft: LLMProfile
    @State private var apiKey = ""
    @State private var savedAPIKey = ""
    @State private var headersText = ""
    @State private var availableModels: [LLMModelInfo] = []
    @State private var isFetchingModels = false
    @State private var modelsError: String?
    @State private var testResult: LLMServicesModel.TestResult?
    @State private var isTesting = false
    @State private var confirmDelete = false

    init(model: LLMServicesModel, original: LLMProfile, targetCode: String) {
        self.model = model
        self.original = original
        self.targetCode = targetCode
        _draft = State(initialValue: original)
        _headersText = State(initialValue: Self.headersText(original.headers))
    }

    private var editedProfile: LLMProfile {
        var profile = draft
        profile.headers = Self.parseHeaders(headersText)
        profile.name = profile.name.trimmingCharacters(in: .whitespaces)
        profile.model = profile.model.trimmingCharacters(in: .whitespaces)
        profile.baseURL = profile.baseURL?.trimmingCharacters(in: .whitespaces)
        return profile
    }

    private var hasChanges: Bool { editedProfile != original || apiKey != savedAPIKey }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name)
                LabeledContent("Type", value: kindName)
            }

            if draft.kind == .appleOnDevice {
                Section {
                    LabeledContent("Status") {
                        if let reason = AppleOnDeviceProvider.unavailableReason {
                            Text(reason).foregroundStyle(.orange)
                        } else {
                            Text("Ready to use").foregroundStyle(.green)
                        }
                    }
                    Text("Runs entirely on this Mac with Apple Intelligence. Its context is small, so it suits sentence-by-sentence translation.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Section("Connection") {
                    TextField("Base URL", text: Binding(get: { draft.baseURL ?? "" }, set: { draft.baseURL = $0 }),
                              prompt: Text(verbatim: draft.kind == .anthropic ? "https://api.anthropic.com" : "http://localhost:11434/v1"))
                    HStack {
                        TextField("Model", text: $draft.model)
                        if !availableModels.isEmpty {
                            Menu("Choose…") {
                                ForEach(availableModels) { info in
                                    Button(info.displayName.map { "\($0) (\(info.id))" } ?? info.id) { draft.model = info.id }
                                }
                            }
                            .fixedSize()
                        }
                        Button { fetchModels() } label: {
                            if isFetchingModels {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(isFetchingModels)
                        .help("Lists the models this service reports")
                    }
                    if let modelsError {
                        Text("Could not list models: \(modelsError)").font(.caption).foregroundStyle(.secondary)
                    }
                    SecureField("API key", text: $apiKey, prompt: Text("Not needed for most local services"))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Extra headers (one “Name: Value” per line)").font(.callout)
                        TextEditor(text: $headersText)
                            .font(.system(.body, design: .monospaced))
                            .frame(height: 48)
                            .scrollContentBackground(.hidden)
                            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 5))
                    }
                }

                Section("Privacy") {
                    Picker("Location", selection: $draft.isLocalOverride) {
                        Text("Automatic (\(draft.isLocalByAddress ? String(localized: "local") : String(localized: "network")))").tag(Bool?.none)
                        Text("Local").tag(Bool?.some(true))
                        Text("Network").tag(Bool?.some(false))
                    }
                    PrivacyNote(profile: draft)
                }
            }

            Section("Requests") {
                if draft.kind != .appleOnDevice {
                    Stepper(value: $draft.timeoutSeconds, in: 5 ... 300, step: 5) {
                        LabeledContent("Network timeout", value: String(localized: "\(Int(draft.timeoutSeconds)) s"))
                    }
                }
                Stepper(value: $draft.maxConcurrency, in: 1 ... 4) {
                    LabeledContent("Parallel requests", value: "\(draft.maxConcurrency)")
                }
                if draft.kind == .anthropic {
                    Picker("Effort", selection: Binding(get: { draft.effort ?? "" }, set: { draft.effort = $0.isEmpty ? nil : $0 })) {
                        Text("Default").tag("")
                        ForEach(["low", "medium", "high"], id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    Toggle("Retry refusals on another model (Anthropic API only)", isOn: $draft.serverSideFallback)
                }
            }

            Section {
                HStack {
                    Button(isTesting ? String(localized: "Testing…") : String(localized: "Test Connection")) { runTest() }
                        .disabled(isTesting)
                    Spacer()
                    Button("Delete", role: .destructive) { confirmDelete = true }
                    Button("Revert") { revert() }.disabled(!hasChanges)
                    Button("Save") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!hasChanges || editedProfile.name.isEmpty)
                }
                if let testResult { TestResultView(result: testResult) }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            apiKey = model.apiKey(for: original)
            savedAPIKey = apiKey
            // Listing models on a local service costs nothing, so list them as soon as it opens.
            if draft.kind == .openAICompatible, draft.isLocal { fetchModels() }
        }
        .confirmationDialog("Delete this service?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { model.delete(original) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its API key is removed from the Keychain. Translation falls back to Apple Translation if this service was in use.")
        }
    }

    private var kindName: String {
        switch draft.kind {
        case .openAICompatible: String(localized: "OpenAI-compatible")
        case .anthropic: "Anthropic"
        case .appleOnDevice: "Apple Intelligence"
        }
    }

    private func save() {
        let profile = editedProfile
        if model.save(profile, apiKey: apiKey == savedAPIKey ? nil : apiKey) {
            savedAPIKey = apiKey
            draft = profile
            headersText = Self.headersText(profile.headers)
        }
    }

    private func revert() {
        draft = original
        headersText = Self.headersText(original.headers)
        apiKey = savedAPIKey
    }

    private func fetchModels() {
        guard !isFetchingModels else { return }
        isFetchingModels = true
        modelsError = nil
        let draft = editedProfile
        let key = apiKey
        Task {
            do {
                availableModels = try await LLMServicesModel.fetchModels(draft: draft, apiKey: key)
            } catch {
                availableModels = []
                modelsError = error.localizedDescription
            }
            isFetchingModels = false
        }
    }

    private func runTest() {
        isTesting = true
        testResult = nil
        let draft = editedProfile
        let key = apiKey
        let target = targetCode
        Task {
            testResult = await LLMServicesModel.test(draft: draft, apiKey: key, targetCode: target)
            isTesting = false
        }
    }

    static func headersText(_ headers: [String: String]) -> String {
        headers.keys.sorted().map { "\($0): \(headers[$0]!)" }.joined(separator: "\n")
    }

    static func parseHeaders(_ text: String) -> [String: String] {
        var headers: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { headers[name] = value }
        }
        return headers
    }
}

private struct TestResultView: View {
    let result: LLMServicesModel.TestResult

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let count = result.modelCount {
                Label("\(count) models available", systemImage: "checkmark.circle").foregroundStyle(.green)
            } else if let error = result.modelsError {
                Label("Could not list models: \(error)", systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            if let error = result.error {
                Label(error, systemImage: "xmark.octagon").foregroundStyle(.red)
            } else if let output = result.output {
                Label("First token \(result.firstTokenMs ?? 0) ms · total \(result.totalMs ?? 0) ms", systemImage: "timer")
                Text(output).textSelection(.enabled).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }
}

/// Where a profile sends sentences: secondary for local services, orange for network ones.
struct PrivacyNote: View {
    let profile: LLMProfile

    var body: some View {
        Text(profile.isLocal
            ? String(localized: "Sentences stay on this Mac or your local network (\(profile.hostDescription)).")
            : String(localized: "Sentences are sent to \(profile.hostDescription) while translating."))
            .font(.callout)
            .foregroundStyle(profile.isLocal ? Color.secondary : Color.orange)
    }
}

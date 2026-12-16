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
                            Text(profile.kind == .appleOnDevice ? L("On-device") : profile.model.isEmpty ? profile.hostDescription : profile.model)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .tag(profile.id)
                }
                Divider()
                HStack {
                    Menu {
                        ForEach(LLMPreset.all) { preset in
                            Button(preset.id == "custom" ? L("Other OpenAI-compatible service") : preset.name) {
                                selection = model.add(preset)?.id
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(L("Add a service"))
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
                    L("No Service Selected"),
                    systemImage: "sparkles",
                    description: Text(L("Add a local service (Ollama, LM Studio, Apple Intelligence) or a cloud API with the + button. NotchSub only calls these services; models are installed and managed in their own apps."))
                )
            }
        }
        .frame(minWidth: 760, minHeight: 520)
        .onAppear { selection = selection ?? model.profiles.first?.id }
        .alert(
            L("Something went wrong"),
            isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }),
            actions: { Button(L("OK")) { model.errorMessage = nil } },
            message: { Text(model.errorMessage ?? "") }
        )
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
                TextField(L("Name"), text: $draft.name)
                LabeledContent(L("Type"), value: kindName)
            }

            if draft.kind == .appleOnDevice {
                Section {
                    LabeledContent(L("Status")) {
                        if let reason = AppleOnDeviceProvider.unavailableReason {
                            Text(reason).foregroundStyle(.orange)
                        } else {
                            Text(L("Ready to use")).foregroundStyle(.green)
                        }
                    }
                    Text(L("Runs entirely on this Mac with Apple Intelligence. Its context is small, so it suits sentence-by-sentence translation."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Section(L("Connection")) {
                    TextField(L("Base URL"), text: Binding(get: { draft.baseURL ?? "" }, set: { draft.baseURL = $0 }),
                              prompt: Text(verbatim: draft.kind == .anthropic ? "https://api.anthropic.com" : "http://localhost:11434/v1"))
                    HStack {
                        TextField(L("Model"), text: $draft.model)
                        if !availableModels.isEmpty {
                            Menu(L("Choose…")) {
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
                        .help(L("Lists the models this service reports"))
                    }
                    if let modelsError {
                        Text(L("Could not list models: %@", modelsError)).font(.caption).foregroundStyle(.secondary)
                    }
                    SecureField(L("API key"), text: $apiKey, prompt: Text(L("Not needed for most local services")))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("Extra headers (one “Name: Value” per line)")).font(.callout)
                        TextEditor(text: $headersText)
                            .font(.system(.body, design: .monospaced))
                            .frame(height: 48)
                            .scrollContentBackground(.hidden)
                            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 5))
                    }
                }

                Section(L("Privacy")) {
                    Picker(L("Location"), selection: $draft.isLocalOverride) {
                        Text(L("Automatic (%@)", draft.isLocalByAddress ? L("local") : L("network"))).tag(Bool?.none)
                        Text(L("Local")).tag(Bool?.some(true))
                        Text(L("Network")).tag(Bool?.some(false))
                    }
                    Text(draft.isLocal
                        ? L("Sentences stay on this Mac or your local network (%@).", draft.hostDescription)
                        : L("Sentences are sent to %@ while translating.", draft.hostDescription))
                        .font(.callout)
                        .foregroundStyle(draft.isLocal ? Color.secondary : Color.orange)
                }
            }

            Section(L("Requests")) {
                if draft.kind != .appleOnDevice {
                    Stepper(value: $draft.timeoutSeconds, in: 5 ... 300, step: 5) {
                        LabeledContent(L("Network timeout"), value: L("%d s", Int(draft.timeoutSeconds)))
                    }
                }
                Stepper(value: $draft.maxConcurrency, in: 1 ... 4) {
                    LabeledContent(L("Parallel requests"), value: "\(draft.maxConcurrency)")
                }
                if draft.kind == .anthropic {
                    Picker(L("Effort"), selection: Binding(get: { draft.effort ?? "" }, set: { draft.effort = $0.isEmpty ? nil : $0 })) {
                        Text(L("Default")).tag("")
                        ForEach(["low", "medium", "high"], id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    Toggle(L("Retry refusals on another model (Anthropic API only)"), isOn: $draft.serverSideFallback)
                }
            }

            Section {
                HStack {
                    Button(isTesting ? L("Testing…") : L("Test Connection")) { runTest() }
                        .disabled(isTesting)
                    Spacer()
                    Button(L("Delete"), role: .destructive) { confirmDelete = true }
                    Button(L("Revert")) { revert() }.disabled(!hasChanges)
                    Button(L("Save")) { save() }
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
        .confirmationDialog(L("Delete this service?"), isPresented: $confirmDelete) {
            Button(L("Delete"), role: .destructive) { model.delete(original) }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Its API key is removed from the Keychain. Translation falls back to Apple Translation if this service was in use."))
        }
    }

    private var kindName: String {
        switch draft.kind {
        case .openAICompatible: L("OpenAI-compatible")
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
                Label(L("%d models available", count), systemImage: "checkmark.circle").foregroundStyle(.green)
            } else if let error = result.modelsError {
                Label(L("Could not list models: %@", error), systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            if let error = result.error {
                Label(error, systemImage: "xmark.octagon").foregroundStyle(.red)
            } else if let output = result.output {
                Label(L("First token %d ms · total %d ms", result.firstTokenMs ?? 0, result.totalMs ?? 0), systemImage: "timer")
                Text(output).textSelection(.enabled).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }
}

/// The "LLM Services" window (kept after closing; reopens in its previous position).
@MainActor
final class LLMServicesWindowController {
    private var window: NSWindow?
    private let makeView: () -> AnyView?

    init(makeView: @escaping () -> AnyView?) {
        self.makeView = makeView
    }

    func show() {
        if window == nil {
            guard let view = makeView() else { return }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = L("LLM Services")
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 820, height: 600))
            window.center()
            window.setFrameAutosaveName("LLMServices")
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

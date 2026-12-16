import AppKit
import SwiftUI

/// Glossary editing window. Edits happen locally and are written to the database as a whole when "Save" is clicked.
struct GlossaryView: View {
    let database: AppDatabase
    var onSaved: () -> Void

    @State private var terms: [GlossaryTerm] = []
    @State private var saved: [GlossaryTerm] = []
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            Text(L("Terms that appear in a sentence are sent to the LLM with their fixed translation. Apple Translation does not use the glossary."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            Divider()
            HStack(spacing: 8) {
                Text(verbatim: "").frame(width: 20)
                Text(L("Term")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L("Translation")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L("Note")).frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "").frame(width: 20)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            List {
                ForEach($terms) { $term in
                    HStack(spacing: 8) {
                        Toggle("", isOn: $term.enabled).labelsHidden().frame(width: 20)
                        TextField(L("Term"), text: $term.source)
                        TextField(L("Translation"), text: $term.target)
                        TextField(L("Note"), text: Binding(get: { term.note ?? "" }, set: { term.note = $0 }))
                        Button {
                            terms.removeAll { $0.id == term.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .frame(width: 20)
                    }
                    .textFieldStyle(.roundedBorder)
                }
            }
            .listStyle(.inset)
            Divider()
            HStack {
                Button {
                    terms.append(GlossaryTerm(source: "", target: ""))
                } label: {
                    Label(L("Add Term"), systemImage: "plus")
                }
                Spacer()
                Button(L("Revert")) { terms = saved }.disabled(terms == saved)
                Button(L("Save")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(terms == saved)
            }
            .padding(12)
        }
        .frame(minWidth: 620, minHeight: 360)
        .onAppear(perform: load)
        .alert(
            L("Something went wrong"),
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }),
            actions: { Button(L("OK")) { errorMessage = nil } },
            message: { Text(errorMessage ?? "") }
        )
    }

    private func load() {
        do {
            saved = try database.glossary()
            terms = saved
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func save() {
        do {
            try database.replaceGlossary(with: terms)
            load()
            onSaved()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

@MainActor
final class GlossaryWindowController {
    private var window: NSWindow?
    private let makeView: () -> AnyView?

    init(makeView: @escaping () -> AnyView?) {
        self.makeView = makeView
    }

    func show() {
        if window == nil {
            guard let view = makeView() else { return }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = L("Glossary")
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 680, height: 420))
            window.center()
            window.setFrameAutosaveName("Glossary")
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

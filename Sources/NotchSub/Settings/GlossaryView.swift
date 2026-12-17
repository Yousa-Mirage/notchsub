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
            Text("Terms that appear in a sentence are sent to the AI service with their fixed translation. Apple Translation does not use the glossary.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            Divider()
            HStack(spacing: 8) {
                Text(verbatim: "").frame(width: 20)
                Text("Term").frame(maxWidth: .infinity, alignment: .leading)
                Text("Translation").frame(maxWidth: .infinity, alignment: .leading)
                Text("Note").frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "").frame(width: 20)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            List {
                ForEach($terms) { $term in
                    HStack(spacing: 8) {
                        Toggle("Use this term", isOn: $term.enabled).labelsHidden().frame(width: 20)
                        TextField("Term", text: $term.source)
                        TextField("Translation", text: $term.target)
                        TextField("Note", text: Binding(get: { term.note ?? "" }, set: { term.note = $0 }))
                        Button {
                            terms.removeAll { $0.id == term.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove Term")
                        .accessibilityLabel(Text("Remove Term"))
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
                    Label("Add Term", systemImage: "plus")
                }
                Spacer()
                Button("Revert") { terms = saved }.disabled(terms == saved)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(terms == saved)
            }
            .padding(12)
        }
        .frame(minWidth: 620, minHeight: 360)
        .onAppear(perform: load)
        .errorAlert($errorMessage)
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

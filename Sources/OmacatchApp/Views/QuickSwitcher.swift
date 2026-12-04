#if canImport(SwiftUI)
import SwiftUI
import OmacatchCore

#if canImport(SwiftUI)
/// The quick switcher: one modal across notes, tags, workspaces, and
/// actions. Results rank prefix matches first, then substring matches.
struct QuickSwitcher: View {
    let store: NoteStore
    /// The warm in-memory index, when built — note hits without SQLite.
    var index: NoteSearchIndex?
    let onNote: (String) -> Void
    let onTag: (String) -> Void
    let onWorkspace: (Workspace) -> Void
    let onAction: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var notes: [NoteStore.Note] = []
    @State private var tags: [String] = []
    @State private var workspaces: [Workspace] = []
    @State private var actions: [(id: String, name: String, spec: String)] = []

    var body: some View {
        NavigationStack {
            List {
                if !notes.isEmpty {
                    Section("Notes") {
                        ForEach(notes) { note in
                            Button {
                                onNote(note.id)
                                dismiss()
                            } label: {
                                Label(note.content.split(separator: "\n").first
                                    .map(String.init) ?? "empty note",
                                      systemImage: "doc.text")
                            }
                        }
                    }
                }
                if !tags.isEmpty {
                    Section("Tags") {
                        ForEach(tags, id: \.self) { tag in
                            Button {
                                onTag(tag)
                                dismiss()
                            } label: {
                                Label(tag, systemImage: "tag")
                            }
                        }
                    }
                }
                if !workspaces.isEmpty {
                    Section("Workspaces") {
                        ForEach(workspaces) { ws in
                            Button {
                                onWorkspace(ws)
                                dismiss()
                            } label: {
                                Label(ws.name, systemImage: "square.grid.2x2")
                            }
                        }
                    }
                }
                if !actions.isEmpty {
                    Section("Actions") {
                        ForEach(actions, id: \.id) { action in
                            Button {
                                onAction(action.id)
                                dismiss()
                            } label: {
                                Label(action.name, systemImage: "bolt")
                            }
                        }
                    }
                }
                if notes.isEmpty && tags.isEmpty && workspaces.isEmpty
                    && actions.isEmpty && !query.isEmpty {
                    Text("No matches").foregroundColor(.secondary)
                }
            }
            .navigationTitle("Quick switch")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .searchable(text: $query, prompt: "Notes, tags, workspaces, actions")
        .onChange(of: query) { _, q in reload(q) }
        .onAppear { reload("") }
    }

    private func reload(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespaces)
        if let index, index.isPopulated, !q.isEmpty {
            notes = (try? store.notes(ids: index.query(q, limit: 5))) ?? []
        } else {
            notes = (try? store.search(q).prefix(5))
                .map(Array.init) ?? []
        }
        tags = ranked(tagsAll(), query: q)
        let ws = (try? store.workspaces()) ?? []
        workspaces = ws.ranked(by: q)
        let acts = (try? store.actions()) ?? []
        actions = Array(acts.ranked(by: q).prefix(5))
    }

    private func tagsAll() -> [String] {
        return (try? store.allTagNames()) ?? []
    }

    /// Prefix matches first, then substring matches, empty query shows all.
    /// Explicit loops: inside a View context the bare filter method
    /// resolves to SwiftUI's filter(where:) on some platforms.
    private func ranked(_ items: [String], query: String) -> [String] {
        return rankNamed(items, query: query, name: { $0 })
    }
}

private func rankNamed<S: Sequence>(_ items: S, query: String,
                                    name: (S.Element) -> String) -> [S.Element] {
    let q = query.lowercased()
    let all = Array(items)
    if q.isEmpty { return all }
    var prefix: [S.Element] = []
    var contains: [S.Element] = []
    for item in all {
        let n = name(item).lowercased()
        if n.hasPrefix(q) {
            prefix.append(item)
        } else if n.contains(q) {
            contains.append(item)
        }
    }
    return prefix + contains
}

private extension Array where Element == Workspace {
    func ranked(by query: String) -> [Workspace] {
        return rankNamed(self, query: query, name: { $0.name })
    }
}

private extension Array where Element == (id: String, name: String, spec: String) {
    func ranked(by query: String) -> [(id: String, name: String, spec: String)] {
        return rankNamed(self, query: query, name: { $0.name })
    }
}
#endif
#endif

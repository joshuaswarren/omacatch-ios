#if canImport(SwiftUI)
import SwiftUI
import OmacatchCore

#if canImport(SwiftUI)
/// Milestone 2 surfaces: the tags chip bar, the workspace picker, the
/// history viewer with one-tap restore, and the action runner.
struct TagBarView: View {
    let store: NoteStore
    let noteID: String
    @State private var tags: [String] = []
    @State private var newTag = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(tags, id: \.self) { tag in
                        HStack(spacing: 4) {
                            Text(tag).font(.caption)
                            Button {
                                try? store.removeTag(tag, from: noteID)
                                reload()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.15))
                        .clipShape(Capsule())
                    }
                }
            }
            TextField("add tag", text: $newTag)
                .submitLabel(.done)
                .onSubmit {
                    let name = newTag.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else { return }
                    try? store.addTag(name, to: noteID)
                    newTag = ""
                    reload()
                }
        }
        .onAppear { reload() }
    }

    private func reload() {
        tags = (try? store.tags(of: noteID)) ?? []
    }
}

/// Version history with one-tap restore: the current content snapshots
/// first inside the store, so a restore never destroys anything.
struct HistoryRestoreView: View {
    let store: NoteStore
    let noteID: String
    @State private var entries: [(seq: Int, content: String, savedAt: TimeInterval)] = []
    @State private var restoredSeq: Int?

    var body: some View {
        List(entries.reversed(), id: \.seq) { entry in
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("#\(entry.seq)").font(.caption)
                    Text(Date(timeIntervalSince1970: entry.savedAt), style: .relative)
                        .font(.caption2).foregroundColor(.secondary)
                    Spacer()
                    Button("Restore") {
                        if (try? store.restoreRevision(noteID: noteID,
                                                      seq: entry.seq)) != nil {
                            restoredSeq = entry.seq
                        }
                    }
                    .font(.caption)
                }
                Text(entry.content).font(.caption).lineLimit(4)
                if restoredSeq == entry.seq {
                    Text("restored").font(.caption2).foregroundColor(.green)
                }
            }
        }
        .onAppear { reload() }
    }

    private func reload() {
        entries = (try? store.revisions(of: noteID)) ?? []
    }
}

/// The workspace chip picker: saved folder/tag/sort presets, matching the
/// desktop store shape so they transfer by sync.
struct WorkspacePicker: View {
    let store: NoteStore
    @Binding var filter: WorkspaceFilter
    @State private var workspaces: [Workspace] = []

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(workspaces) { ws in
                    Button(ws.name) {
                        if let f = store.workspaceFilter(ws) {
                            filter = f
                        }
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }
            }
        }
        .onAppear { reload() }
    }

    private func reload() {
        workspaces = (try? store.workspaces()) ?? []
    }
}

#endif
#endif

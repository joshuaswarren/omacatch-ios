#if canImport(SwiftUI)
import SwiftUI
import OmacatchCore

#if canImport(SwiftUI)
/// The root switcher: the capture editor is the landing surface; the lists
/// (inbox / flagged / archive / trash), tags, search, and history sit one
/// gesture away but never block the hero flow.
typealias RootPane = RootView.Pane

private var trailingPlacement: ToolbarItemPlacement {
#if os(iOS)
    return .topBarTrailing
#else
    return .automatic
#endif
}

struct RootView: View {
    @ObservedObject var model: AppModel
    @State private var selection: Pane = .capture
    @State private var workspaceFilter = WorkspaceFilter()
    @State private var switcherOpen = false

    enum Pane: Hashable {
        case capture, inbox, flagged, archive, trash, search, tags, history
    }

    var body: some View {
        TabView(selection: $selection) {
            CaptureEditorView(session: model.capture)
                .tabItem { Label("Capture", systemImage: "square.and.pencil") }
                .tag(Pane.capture)
            NoteListView(model: model, folder: .inbox)
                .tabItem { Label("Inbox", systemImage: "tray") }
                .tag(Pane.inbox)
            NoteListView(model: model, folder: nil)
                .tabItem { Label("Flagged", systemImage: "flag") }
                .tag(Pane.flagged)
            NoteListView(model: model, folder: .archive)
                .tabItem { Label("Archive", systemImage: "archivebox") }
                .tag(Pane.archive)
            NoteListView(model: model, folder: .trash)
                .tabItem { Label("Trash", systemImage: "trash") }
                .tag(Pane.trash)
            SearchView(model: model)
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(Pane.search)
            HistoryView(model: model)
                .tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
                .tag(Pane.history)
        }
        .toolbar {
            ToolbarItem(placement: trailingPlacement) {
                Button {
                    switcherOpen = true
                } label: {
                    Image(systemName: "command")
                }
            }
        }
        .sheet(isPresented: $switcherOpen) {
            if let store = model.store {
                QuickSwitcher(
                    store: store,
                    onNote: { id in
                        model.openNote(id: id)
                        selection = .capture
                    },
                    onTag: { tag in
                        model.tagFilter = tag
                        selection = .inbox
                    },
                    onWorkspace: { ws in
                        if let f = store.workspaceFilter(ws) {
                            model.workspaceFilter = f
                            selection = .inbox
                        }
                    },
                    onAction: { id in
                        model.run(actionID: id)
                    })
            }
        }
        .onChange(of: model.requestedPane) { _, pane in
            if let pane { selection = pane }
        }
        .onChange(of: model.searchSeed) { _, seed in
            if !seed.isEmpty { selection = .search }
        }
    }
}

/// The capture editor. TextBinding commits each change to the store before
/// the buffer repaints; the blinking caret sits at the end of the buffer.
struct CaptureEditorView: View {
    // An optional ObservableObject cannot drive ObservedObject; the session
    // outlives the view (the model holds it), so a plain let is enough.
    let session: CaptureSession?
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if let session {
                VStack(alignment: .leading, spacing: 8) {
                    TextEditor(text: Binding(
                        get: { session.content },
                        set: { session.content = $0 }))
                        .focused($focused)
                        .onAppear { focused = true }
                        .padding(8)
                    if let store = session.store {
                        TagBarView(store: store, noteID: session.noteID)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 8)
                    }
                }
            } else {
                Text("Store unavailable").foregroundColor(.secondary)
            }
        }
    }
}

/// The note list for one folder; `folder == nil` shows the flagged overlay.
struct NoteListView: View {
    @ObservedObject var model: AppModel
    let folder: NoteStore.Folder?
    @State private var rows: [NoteStore.Note] = []

    @State private var filter = WorkspaceFilter()

    var body: some View {
        List {
            if folder == .inbox, let store = model.store {
                Section {
                    WorkspacePicker(store: store, filter: $filter)
                }
            }
            ForEach(rows) { note in
                VStack(alignment: .leading, spacing: 2) {
                    Text(note.content.split(separator: "\n").first
                        .map(String.init) ?? "empty note")
                        .lineLimit(1)
                    Text(Date(timeIntervalSince1970: note.modified),
                         style: .relative)
                        .font(.caption).foregroundColor(.secondary)
                }
            }
        }
        .refreshable { reload() }
        .onAppear { reload() }
        .onChange(of: filter) { _, _ in reload() }
    }

    private func reload() {
        guard let store = model.store else { return }
        if folder == nil {
            rows = (try? store.flagged()) ?? []
            return
        }
        rows = (try? store.notes(filter: filter)) ?? []
    }
}

struct SearchView: View {
    @ObservedObject var model: AppModel
    @State private var term = ""
    @State private var rows: [NoteStore.Note] = []

    var body: some View {
        List {
            TextField("Search", text: $term)
                .submitLabel(.search)
                .onSubmit { reload() }
            ForEach(rows) { note in
                Text(note.content).lineLimit(2)
            }
        }
        .onAppear {
            if !model.searchSeed.isEmpty {
                term = model.searchSeed
                model.searchSeed = ""
                reload()
            }
        }
    }

    private func reload() {
        guard let store = model.store else { return }
        rows = (try? store.search(term)) ?? []
    }
}

/// Version history: the revisions the coalescer snapshotted.
struct HistoryView: View {
    @ObservedObject var model: AppModel
    @State private var noteID: String?
    @State private var entries: [(seq: Int, content: String, savedAt: TimeInterval)] = []

    var body: some View {
        List(entries.reversed(), id: \.seq) { entry in
            VStack(alignment: .leading, spacing: 2) {
                Text("#\(entry.seq)").font(.caption)
                Text(entry.content).lineLimit(4)
                Text(Date(timeIntervalSince1970: entry.savedAt),
                     style: .relative).font(.caption2).foregroundColor(.secondary)
            }
        }
        .onAppear { reload() }
    }

    private func reload() {
        guard let store = model.store else { return }
        if noteID == nil {
            noteID = (try? store.notes(folder: .inbox))?.first?.id
        }
        entries = (try? store.revisions(of: noteID ?? "")) ?? []
    }
}

#endif
#endif

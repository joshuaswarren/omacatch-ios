#if canImport(SwiftUI)
import SwiftUI
import OmacatchCore

#if canImport(SwiftUI)
/// The root switcher: the capture editor is the landing surface; the lists
/// (inbox / flagged / archive / trash), tags, search, and history sit one
/// gesture away but never block the hero flow.
typealias RootPane = RootView.Pane

/// The tab bar hides only while the capture editor actually holds focus.
enum KeyboardHider {
    @MainActor
    static func isTyping(_ session: CaptureSession?) -> Visibility {
        // Keyboard up = the tab bar hides (the editor owns the screen).
        #if os(iOS)
        return (session?.keyboardUp ?? false) ? Visibility.hidden : Visibility.automatic
        #else
        return Visibility.automatic
        #endif
    }
}

#if os(iOS)
struct TagSheet: View {
    let store: NoteStore
    let noteID: String
    @Environment(\.dismiss) private var dismiss
    @State private var tags: [String] = []
    @State private var newTag = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Tags on this note") {
                    ForEach(tags, id: \.self) { tag in
                        Button(role: .destructive) {
                            try? store.removeTag(tag, from: noteID)
                            reload()
                        } label: {
                            Label(tag, systemImage: "tag").foregroundColor(.primary)
                        }
                    }
                    if tags.isEmpty {
                        Text("none yet").foregroundColor(.secondary)
                    }
                }
                Section("Add") {
                    TextField("tag name", text: $newTag)
                        .submitLabel(.done)
                        .onSubmit {
                            let name = newTag.trimmingCharacters(in: .whitespaces)
                            guard !name.isEmpty else { return }
                            try? store.addTag(name, to: noteID)
                            newTag = ""
                            reload()
                        }
                }
            }
            .navigationTitle("Tags")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { reload() }
    }

    private func reload() {
        tags = (try? store.tags(of: noteID)) ?? []
    }
}
#endif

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
        case capture, inbox, flagged, archive, trash, search, tags, history,
             settings
    }

    var body: some View {
        TabView(selection: $selection) {
            CaptureEditorView(session: model.capture,
                              model: model,
                              syncBadge: model.syncBadge)
                #if os(iOS)
                .toolbar(KeyboardHider.isTyping(model.capture), for: .tabBar)
                #endif
                .toolbar {
                    #if os(iOS)
                    ToolbarItemGroup(placement: .keyboard) {
                        Button {
                            model.tagSheet = true
                        } label: {
                            Label("Tag", systemImage: "tag")
                        }
                        Spacer()
                        Button("Done") {
                            model.collapseKeyboard()
                        }
                    }
                    #endif
                }
                .tabItem { Label("Capture", systemImage: "square.and.pencil") }
                .tag(Pane.capture)
                #if os(iOS)
                .sheet(isPresented: Binding(get: { model.tagSheet ?? false },
                                            set: { model.tagSheet = $0 })) {
                    if let store = model.store, let id = model.capture?.noteID {
                        TagSheet(store: store, noteID: id)
                    }
                }
                #endif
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
            SettingsEntry(model: model)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(Pane.settings)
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
                    index: model.searchIndex,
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
    let model: AppModel
    /// The sync badge source, passed down from the model.
    var syncBadge: SyncBadge?
    @State private var keyboardHideBar = false
    @FocusState private var focused: Bool
    #if os(iOS)
    @State private var tagSheet = false
    #endif

    var body: some View {
        Group {
            if let session {
                VStack(alignment: .leading, spacing: 0) {
                    // Tags at the TOP like the reference: subtle when empty,
                    // hidden while the keyboard is up.
                    if !session.keyboardUp, let store = session.store {
                        TagPillBar(store: store, noteID: session.noteID)
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                    }
                    TextEditor(text: Binding(
                        get: { session.content },
                        set: { newContent in
                            session.content = newContent
                            model.retainLastOpen()
                            model.liveSync?.schedulePush()
                        }))
                        .overlay(alignment: .bottom) {
                            if !session.keyboardUp, let badge = syncBadge {
                                BottomStatusBar(session: session,
                                                syncState: badge)
                            }
                        }
                        .focused($focused)
                        .onAppear {
                            focused = true
                            session.keyboardUp = true
                        }
                        .onChange(of: focused) { _, up in
                            session.keyboardUp = up
                        }
                        .onReceive(session.$keyboardUp) { up in
                            focused = up
                        }
                        .font(.system(size: model.settings.editorFontSize))
                        .lineSpacing(model.settings.lineSpacing)
                        .padding(CGFloat(model.settings.editorMargins))

                }
            } else {
                VStack(spacing: 12) {
                    Text("Store unavailable").foregroundColor(.secondary)
                    if let error = model.storeError {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }
                    Button("Retry Store") {
                        model.retryStore()
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
            }
        }
    }
}

/// The note list for one folder; `folder == nil` shows the flagged overlay.
/// (Block kept for the next doc comment.)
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
        // The in-memory index answers word-prefix queries in microseconds
        // at 10k notes; an empty term (the old LIKE '%%' behavior — newest
        // notes first) and the not-yet-built index fall back to the store.
        if model.searchIndex.isPopulated && !term.isEmpty {
            rows = (try? store.notes(ids: model.searchIndex.query(term)))
                ?? []
            return
        }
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
            noteID = (try? store.newestNote(folder: .inbox))?.id
        }
        entries = (try? store.revisions(of: noteID ?? "")) ?? []
    }
}
#endif
#endif

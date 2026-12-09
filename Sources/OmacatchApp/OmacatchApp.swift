#if canImport(SwiftUI)
import SwiftUI
#if canImport(SwiftUI)
#if canImport(UIKit)
import UIKit
#endif
import OmacatchCore

@main
struct OmacatchApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            // The hero flow: launch lands straight in the capture editor,
            // blinking at the end of a fresh note, ready for the first
            // keystroke. No home screen stops the capture.
            RootView(model: model)
                .onAppear { model.openCapture() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        model.reactivate()   // New-Note-After on foreground
                    }
                }
                .onOpenURL { url in
                    model.handle(url: url)
                }
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    let storePath: String
    @Published var store: NoteStore?
    @Published var storeError: String?
    @Published var capture: CaptureSession?
    @Published var searchSeed = ""
    /// Set when a URL command lands; RootView reacts (pane switch).
    @Published var requestedPane: RootPane?
    /// The tag sheet over the capture editor (keyboard-up flow).
    @Published var tagSheet = false
    @Published var syncBadge = SyncBadge()
    @Published var settings = AppSettings()
    /// The last open note, kept for the New-Note-After reuse.
    var lastOpen: (id: String, content: String, modified: TimeInterval)?
    var liveSync: LiveSync?
    @Published var tagFilter: String?
    @Published var workspaceFilter: WorkspaceFilter?
    /// The in-memory search index: built off the launch lane, kept warm by
    /// the coalescer (local typing) and the merge callback (pulled edits).
    let searchIndex = NoteSearchIndex()
    /// Coalescer handle for derived data; content never waits on it.
    private var coalescer: DerivedDataCoalescer?

    static func defaultStorePath() -> String {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return dir.appendingPathComponent("omacatch/store.sqlite").path
    }

    init(storePath: String = AppModel.defaultStorePath()) {
        self.storePath = storePath
        // The store and session bind at init, not onAppear: the focused
        // compose editor is inside the first rendered frame — no "Store
        // unavailable" paint, no second pass to attach the keyboard.
        openCapture()
    }

    @discardableResult
    func openStore() -> Bool {
        if store != nil {
            storeError = nil
            return true
        }
        do {
            let opened = try NoteStore(path: storePath)
            store = opened
            coalescer = DerivedDataCoalescer(store: opened, index: searchIndex)
            storeError = nil
            return true
        } catch {
            store = nil
            coalescer = nil
            storeError = String(describing: error)
            return false
        }
    }

    func retryStore() {
        liveSync?.stop()
        liveSync = nil
        store = nil
        coalescer = nil
        capture = nil
        storeError = nil
        openCapture()
    }

    func openCapture() {
        // A bundled sync-bootstrap.json provisions URL + token with
        // zero typing; gitignored so secrets never land in git.
        _ = SyncBootstrap.applyBundled(storePath: storePath, bundle: .module)
        settings = NoteStore.loadSettings(path: storePath)
        guard openStore(), let store else { return }
        if capture == nil {
            // Populate lastOpen from the newest inbox note — a LIMIT 1
            // read, never the whole list (10k rows ~ tens of ms).
            if lastOpen == nil,
               let newest = try? store.newestNote(folder: .inbox) {
                lastOpen = (newest.id, newest.content, newest.modified)
            }
            capture = CaptureSession(store: store, coalescer: coalescer,
                                     settings: settings,
                                     lastOpen: lastOpen)
            // Hygiene + index + sync come off the launch path: the editor
            // is already bound; these join the run loop afterwards. The
            // sweep never gates the first keystroke, and the index build
            // reads every note exactly once on a background lane.
            let index = searchIndex
            DispatchQueue.global(qos: .utility).async { [store, index] in
                let removed = (try? store.sweepEmptyNotes()) ?? []
                for id in removed {
                    index.remove(id: id)
                }
                if !index.isPopulated,
                   let rows = try? store.allSearchRows() {
                    index.replaceAll(rows)
                }
            }
            Task { @MainActor [weak self] in self?.restartSync() }
        }
    }

    /// (Re)configure the sync engine from the current settings. Called on
    /// launch and whenever the settings screen saves.
    func restartSync() {
        settings = NoteStore.loadSettings(path: storePath)
        liveSync?.stop()
        liveSync = nil
        guard let store, let urlString = settings.syncServerURL,
              let url = URL(string: urlString) else { return }
        guard let sync = try? LiveSync(
            storePath: store.path,
            config: .init(serverURL: url,
                          token: settings.syncToken,
                          tokenPath: settings.syncTokenPath)) else {
            return
        }
        sync.onAppliedNotes = { [weak self] applied in
            self?.searchIndex.upsertAll(applied)
        }
        syncBadge.bind(sync)
        sync.start()
        liveSync = sync
    }

    /// New-Note-After evaluation on foreground return (#8996): same open
    /// path as launch, reusing the retained lastOpen note.
    func reactivate() {
        retainLastOpen()
        capture = nil
        openCapture()
    }

    /// omacatch:// commands. Every parameter is data applied through the
    /// same committed store path as typing; nothing here executes code.
    func handle(url: URL) {
        guard let command = URLScheme.parse(url) else { return }
        openCapture()
        switch command {
        case .create(let text):
            capture = CaptureSession(store: store, coalescer: coalescer,
                                     initial: text)
            requestedPane = .capture
        case .open(let id):
            if let note = try? store?.note(id: id) {
                capture = CaptureSession(store: store, coalescer: coalescer,
                                         existingID: note.id,
                                         existingContent: note.content)
                requestedPane = .capture
            }
        case .append(let id, let text):
            if let note = try? store?.note(id: id) {
                let joined = (note.content as NSString).appending(text) as String
                try? store?.commitKeystroke(noteID: id, content: joined)
                coalescer?.schedule(noteID: id, content: joined)
            }
        case .prepend(let id, let text):
            if let note = try? store?.note(id: id) {
                let joined = text + note.content
                try? store?.commitKeystroke(noteID: id, content: joined)
                coalescer?.schedule(noteID: id, content: joined)
            }
        case .search(let query):
            searchSeed = query
            requestedPane = .search
        }
    }

    /// The quick switcher's note jump: adopt the note into the editor.
    func openNote(id: String) {
        openCapture()
        if let note = try? store?.note(id: id) {
            capture = CaptureSession(store: store, coalescer: coalescer,
                                     existingID: note.id,
                                     existingContent: note.content)
        }
    }

    /// Drop the keyboard: the editor observes this flag.
    func collapseKeyboard() {
        capture?.keyboardUp = false
    }

    /// Retain the current note for the New-Note-After reuse.
    func retainLastOpen() {
        guard let capture, let store else { return }
        if let note = try? store.note(id: capture.noteID) {
            lastOpen = (note.id, note.content, note.modified)
        }
    }

    /// Run an action against the current capture note.
    func run(actionID: String) {
        openCapture()
        guard let store, let session = capture else { return }
        let runner = ActionRunner(
            store: store,
            copy: { text in
                #if canImport(UIKit)
                UIPasteboard.general.string = text
                #else
                _ = text
                #endif
            },
            share: { text in
                NotificationCenter.default.post(
                    name: .init("omacatch.share"), object: text)
            },
            open: { url in
                #if canImport(UIKit)
                UIApplication.shared.open(url)
                #else
                _ = url
                #endif
            })
        _ = try? runner.run(actionID: actionID, noteID: session.noteID)
    }
}

/// One open capture note. The editor binds to `content`; every change calls
/// the store synchronously BEFORE SwiftUI paints (the keystroke contract).
@MainActor
final class CaptureSession: ObservableObject {
    let store: NoteStore?
    let coalescer: DerivedDataCoalescer?
    @Published var noteID: String
    /// Mirrors the editor's focus state; drives the tab-bar hide and the
    /// collapse command.
    @Published var keyboardUp = false
    @Published var content: String {
        didSet {
            guard let store else { return }
            // Synchronous, no debounce: commit first, paint after.
            try? store.commitKeystroke(noteID: noteID, content: content)
            coalescer?.schedule(noteID: noteID, content: content)
        }
    }

    init(store: NoteStore?, coalescer: DerivedDataCoalescer?,
         initial: String = "", settings: AppSettings = AppSettings(),
         lastOpen: (id: String, content: String, modified: TimeInterval)? = nil) {
        self.store = store
        self.coalescer = coalescer
        // New Note After: reuse the last open note inside the window,
        // fresh note after the timeout (or when it never closes).
        // Never (nil timeout) always reuses the last open note.
        if let lastOpen {
            let reuse: Bool
            if let timeout = settings.newNoteAfterSeconds {
                reuse = Date().timeIntervalSince1970 - lastOpen.modified <= timeout
            } else {
                reuse = true
            }
            if reuse {
                self.noteID = lastOpen.id
                self.content = lastOpen.content
                return
            }
        }
        // Fall through = a fresh blank note.
        self.noteID = UUID().uuidString
        self.content = initial
        if let store {
            _ = try? store.createNote(id: noteID)
            if !initial.isEmpty {
                try? store.commitKeystroke(noteID: noteID, content: initial)
                coalescer?.schedule(noteID: noteID, content: initial)
            }
        }
    }

    /// Adopt an existing note (the omacatch://open flow).
    convenience init(store: NoteStore?, coalescer: DerivedDataCoalescer?,
                     existingID: String, existingContent: String) {
        self.init(store: store, coalescer: coalescer)
        self.noteID = existingID
        self.content = existingContent
    }
}

/// Derived data (the FTS index, revisions, the in-memory search index)
/// refreshes on a 50 ms idle path. It never touches the content row: the
/// keystroke path owns that.
final class DerivedDataCoalescer: @unchecked Sendable {
    private let store: NoteStore
    private let index: NoteSearchIndex?
    private let queue = DispatchQueue(label: "omacatch.coalescer")
    private var pending: [String: String] = [:]
    private var workItem: DispatchWorkItem?

    init(store: NoteStore, index: NoteSearchIndex?,
         idle: TimeInterval = 0.05) {
        self.store = store
        self.index = index
    }

    func schedule(noteID: String, content: String) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pending[noteID] = content
            self.workItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.flush()
            }
            self.workItem = item
            self.queue.asyncAfter(deadline: .now() + 0.05, execute: item)
        }
    }

    private func flush() {
        let batch = pending
        pending.removeAll()
        for (id, content) in batch {
            try? store.reindex(noteID: id, content: content)
            try? store.snapshotRevisionIfNeeded(noteID: id, content: content)
            if let index, let note = try? store.note(id: id) {
                index.upsert(id: id, content: content,
                             modified: note.modified)
            }
        }
    }
}
#endif
#endif

import SwiftUI
import OmacatchCore

@main
struct OmacatchApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            // The hero flow: launch lands straight in the capture editor,
            // blinking at the end of a fresh note, ready for the first
            // keystroke. No home screen stops the capture.
            RootView(model: model)
                .onAppear { model.openCapture() }
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var store: NoteStore?
    @Published var capture: CaptureSession?
    /// Coalescer handle for derived data; content never waits on it.
    private var coalescer: DerivedDataCoalescer?

    func openCapture() {
        if store == nil {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask).first!
            store = try? NoteStore(path: dir.appendingPathComponent("omacatch/store.sqlite").path)
            if let store {
                coalescer = DerivedDataCoalescer(store: store)
            }
        }
        if capture == nil {
            capture = CaptureSession(store: store, coalescer: coalescer)
        }
    }
}

/// One open capture note. The editor binds to `content`; every change calls
/// the store synchronously BEFORE SwiftUI paints (the keystroke contract).
@MainActor
final class CaptureSession: ObservableObject {
    let store: NoteStore?
    let coalescer: DerivedDataCoalescer?
    @Published var noteID: String
    @Published var content: String {
        didSet {
            guard let store else { return }
            // Synchronous, no debounce: commit first, paint after.
            try? store.commitKeystroke(noteID: noteID, content: content)
            coalescer?.schedule(noteID: noteID, content: content)
        }
    }

    init(store: NoteStore?, coalescer: DerivedDataCoalescer?) {
        self.store = store
        self.coalescer = coalescer
        self.noteID = UUID().uuidString
        self.content = ""
        if let store {
            _ = try? store.createNote(id: noteID)
        }
    }
}

/// Derived data (the FTS index, revisions) refreshes on a 50 ms idle path.
/// It never touches the content row: the keystroke path owns that.
final class DerivedDataCoalescer: @unchecked Sendable {
    private let store: NoteStore
    private let queue = DispatchQueue(label: "omacatch.coalescer")
    private var pending: [String: String] = [:]
    private var workItem: DispatchWorkItem?

    init(store: NoteStore, idle: TimeInterval = 0.05) {
        self.store = store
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
        }
    }
}

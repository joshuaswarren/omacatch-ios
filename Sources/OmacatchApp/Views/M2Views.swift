import Foundation
import OmacatchCore
#if canImport(SwiftUI)
import SwiftUI

// MARK: - M2 surfaces: tags chip bar, history restore, workspace picker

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
                                Image(systemName: "xmark").font(.caption2)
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

// MARK: - Settings (M4): timeout, font, spacing, margins, sync

struct SettingsView: View {
    let storePath: String
    let storeError: String?
    let onRetryStore: (() -> Void)?
    /// The model restarts the sync engine with the new config on save.
    var onSaved: (() -> Void)?

    @State private var settings = AppSettings()
    @State private var timeoutIndex = 3
    @State private var serverURL = ""
    @State private var tokenPath = ""

    private static let timeoutChoices: [Double?] =
        [0, 30, 60, 300, 900, 3600, nil]
    private static let timeoutLabels =
        ["0s", "30s", "60s", "5m", "15m", "1h", "Never"]

    @State private var bearerToken = ""

    init(storePath: String,
         storeError: String? = nil,
         onRetryStore: (() -> Void)? = nil,
         onSaved: (() -> Void)? = nil) {
        self.storePath = storePath
        self.storeError = storeError
        self.onRetryStore = onRetryStore
        self.onSaved = onSaved
        let loaded = NoteStore.loadSettings(path: storePath)
        _settings = State(initialValue: loaded)
        _timeoutIndex = State(initialValue: Self.timeoutChoices
            .firstIndex { $0 == loaded.newNoteAfterSeconds } ?? 3)
        _serverURL = State(initialValue: loaded.syncServerURL ?? "")
        _tokenPath = State(initialValue: loaded.syncTokenPath ?? "")
        _bearerToken = State(initialValue: loaded.syncToken ?? "")
    }

    init(store: NoteStore, onSaved: (() -> Void)? = nil) {
        self.init(storePath: store.path, storeError: nil, onRetryStore: nil, onSaved: onSaved)
    }

    var body: some View {
        Form {
            if let storeError {
                Section("Store") {
                    Text(storeError)
                        .font(.caption)
                        .foregroundColor(.red)
                    if let onRetryStore {
                        Button("Retry Store") {
                            onRetryStore()
                        }
                    }
                }
            }
            Section("New note after") {
                Picker("Create a new note after", selection: $timeoutIndex) {
                    ForEach(0..<Self.timeoutLabels.count, id: \.self) { i in
                        Text(Self.timeoutLabels[i]).tag(i)
                    }
                }
                .pickerStyle(.inline)
            }
            Section("Editor") {
                Stepper("Font size: \(Int(settings.editorFontSize))",
                        value: $settings.editorFontSize, in: 12...32)
                Stepper("Line spacing: \(Int(settings.lineSpacing))",
                        value: $settings.lineSpacing, in: 0...16)
                Stepper("Margins: \(Int(settings.editorMargins))",
                        value: $settings.editorMargins, in: 0...32)
            }
            Section("Sync (your tailnet server)") {
                TextField("Server URL", text: $serverURL)
                    .autocorrectionDisabled()
                SecureField("Bearer token", text: $bearerToken)
                TextField("Token file path (optional)", text: $tokenPath)
                    .autocorrectionDisabled()
                Text("Paste the token here (wins) or point at a token file.")
                    .font(.caption2).foregroundColor(.secondary)
            }
        }
        .navigationTitle("Settings")
        .onDisappear { persist() }
    }

    private func persist() {
        settings.newNoteAfterSeconds = Self.timeoutChoices[timeoutIndex]
        settings.syncServerURL = serverURL.isEmpty ? nil : serverURL
        // The pasted token wins; the file path is the fallback (tests/CLI).
        if !bearerToken.isEmpty {
            settings.syncToken = bearerToken
            settings.syncTokenPath = nil
        } else if !tokenPath.isEmpty {
            settings.syncTokenPath = tokenPath
            settings.syncToken = nil
        } else {
            settings.syncToken = nil
            settings.syncTokenPath = nil
        }
        NoteStore.saveSettings(settings, path: storePath)
        onSaved?()
    }
}
#endif

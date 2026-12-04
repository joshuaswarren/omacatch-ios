import Foundation

/// Settings + launch/re-activation + cleanup (spec section 1 + the
/// preferences dialog fields). Stored in UserDefaults (app config, never
/// committed); the sync token lives in a file path the user owns.
public struct AppSettings: Equatable, Sendable {
    /// Seconds; nil = never create a new note on re-activation.
    public var newNoteAfterSeconds: Double?
    public var editorFontSize: CGFloat
    public var lineSpacing: Double
    public var editorMargins: Double
    public var syncServerURL: String?
    public var syncTokenPath: String?
    /// A pasted token (app-private config file); wins over the path.
    public var syncToken: String?
    /// Set once the bootstrap resource has been applied (one-time).
    public var didApplySyncBootstrap: Bool

    public static let timeoutChoices: [Double?] =
        [0, 30, 60, 300, 900, 3600, nil]

    public init(newNoteAfterSeconds: Double? = 60,
                editorFontSize: CGFloat = 17,
                lineSpacing: Double = 4,
                editorMargins: Double = 8,
                syncServerURL: String? = nil,
                syncTokenPath: String? = nil,
                didApplySyncBootstrap: Bool = false) {
        self.newNoteAfterSeconds = newNoteAfterSeconds
        self.editorFontSize = editorFontSize
        self.lineSpacing = lineSpacing
        self.editorMargins = editorMargins
        self.syncServerURL = syncServerURL
        self.syncTokenPath = syncTokenPath
        self.didApplySyncBootstrap = didApplySyncBootstrap
    }
}

extension NoteStore {
    /// Load settings from the app-support store.sqlite companion plist.
    /// True once the bootstrap has been applied (one-time provisioning;
    /// later Settings changes are never overwritten on reactivation).
    public static func bootstrapApplied(path: String) -> Bool {
        let url = URL(fileURLWithPath: path).deletingLastPathComponent()
            .appendingPathComponent("settings.json")
        if let data = try? Data(contentsOf: url),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            return map["didApplySyncBootstrap"] == "1"
        }
        return false
    }

    public static func loadSettings(path: String) -> AppSettings {
        var s = AppSettings()
        let url = URL(fileURLWithPath: path).deletingLastPathComponent()
            .appendingPathComponent("settings.json")
        if let data = try? Data(contentsOf: url),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            if let t = map["newNoteAfterSeconds"] {
                s.newNoteAfterSeconds = (t == "never") ? nil : Double(t)
            }
            if let f = map["editorFontSize"] { s.editorFontSize = CGFloat(Double(f) ?? 17) }
            if let l = map["lineSpacing"] { s.lineSpacing = Double(l) ?? 4 }
            if let m = map["editorMargins"] { s.editorMargins = Double(m) ?? 8 }
            s.syncServerURL = map["syncServerURL"]
            s.syncTokenPath = map["syncTokenPath"]
            s.syncToken = map["syncToken"]
            s.didApplySyncBootstrap = map["didApplySyncBootstrap"] == "1"
        }
        return s
    }

    public static func saveSettings(_ settings: AppSettings, path: String) {
        let url = URL(fileURLWithPath: path).deletingLastPathComponent()
            .appendingPathComponent("settings.json")
        var map: [String: String] = [:]
        if let t = settings.newNoteAfterSeconds {
            map["newNoteAfterSeconds"] = String(t)
        } else {
            map["newNoteAfterSeconds"] = "never"
        }
        map["editorFontSize"] = String(Double(settings.editorFontSize))
        map["lineSpacing"] = String(settings.lineSpacing)
        map["editorMargins"] = String(settings.editorMargins)
        if let u = settings.syncServerURL { map["syncServerURL"] = u }
        if let tp = settings.syncTokenPath { map["syncTokenPath"] = tp }
        if let tok = settings.syncToken { map["syncToken"] = tok }
        if settings.didApplySyncBootstrap { map["didApplySyncBootstrap"] = "1" }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: map) {
            try? data.write(to: url)
        }
    }

    /// Delete unused empty notes: created, never typed, never synced.
    /// Runs on note-switch and on background. Returns the removed ids.
    @discardableResult
    public func sweepEmptyNotes(olderThan: TimeInterval = 0) throws -> [String] {
        // Genuine placeholders only: empty content, no revisions, no tags,
        // never synced (w98/P2 - clearing a real note must never cascade
        // into its history or tags).
        let cutoff = Date().timeIntervalSince1970 - olderThan
        let rows = try queryRaw(
            "SELECT n.id FROM notes n WHERE n.content='' AND n.folder=0 "
            + "AND n.flagged=0 AND n.modified <= ? "
            + "AND NOT EXISTS (SELECT 1 FROM revisions r WHERE r.note_id=n.id) "
            + "AND NOT EXISTS (SELECT 1 FROM note_tags nt WHERE nt.note_id=n.id) "
            + "AND n.synced_at IS NULL",
            [.double(cutoff)]) { row in (row.text(0)) }
        for id in rows {
            try bindExec("DELETE FROM notes WHERE id=?", [.text(id)])
            try bindExec("DELETE FROM fts WHERE note_id=?", [.text(id)])
        }
        return rows
    }
}

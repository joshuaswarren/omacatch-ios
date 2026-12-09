import Foundation
import CSQLite

/// The Omacatch store: one SQLite database in WAL mode with synchronous=FULL.
/// The defining contract: every keystroke commit is durable before the
/// character may reach the on-screen buffer, so a force-kill, process crash,
/// or kernel reboot loses zero typed characters. There is no debounce on the
/// content row; a 50 ms idle coalescer maintains only derived data (the FTS
/// index), never the content itself.
public final class NoteStore {
    public enum StoreError: Error, CustomStringConvertible {
        case open(String)
        case exec(String, String)
        case step(String, String)

        public var description: String {
            switch self {
            case .open(let d): return "store open failed: \(d)"
            case .exec(let sql, let d): return "exec failed: \(d) — \(sql)"
            case .step(let sql, let d): return "step failed: \(d) — \(sql)"
            }
        }
    }

    public enum Folder: Int, Sendable {
        case inbox = 0
        case archive = 1
        case trash = 2
    }

    public struct Note: Equatable, Sendable, Identifiable {
        public var id: String
        public var content: String
        public var flagged: Bool
        public var flagType: Int
        public var folder: Int
        public var created: TimeInterval
        public var modified: TimeInterval

        public init(id: String, content: String, flagged: Bool = false,
                    flagType: Int = 0, folder: Int = 0,
                    created: TimeInterval, modified: TimeInterval) {
            self.id = id
            self.content = content
            self.flagged = flagged
            self.flagType = flagType
            self.folder = folder
            self.created = created
            self.modified = modified
        }
    }

    enum Value {
        case text(String)
        case int(Int64)
        case double(Double)
    }

    private var handle: OpaquePointer?
    public let path: String

    /// FULL pins synchronous so every keystroke commit fsyncs the WAL before
    /// returning. NORMAL is the desktop knob; iOS ships FULL.
    public init(path: String, synchronousFull: Bool = true) throws {
        self.path = path
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var h: OpaquePointer?
        let rc = sqlite3_open_v2(path, &h,
                                 SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                                 nil)
        guard rc == SQLITE_OK, let h else {
            let d = h.map { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            sqlite3_close(h)
            throw StoreError.open(d)
        }
        self.handle = h
        try exec("PRAGMA busy_timeout=5000")
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=\(synchronousFull ? "FULL" : "NORMAL")")
        try exec("PRAGMA foreign_keys=ON")
        try exec("PRAGMA wal_autocheckpoint=1000")
        try migrate()
    }

    deinit {
        if let handle {
            sqlite3_exec(handle, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
            sqlite3_close(handle)
        }
    }

    public func checkpointWAL() {
        if let handle {
            sqlite3_exec(handle, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
        }
    }

    // MARK: - Migrations

    private func hasColumn(_ column: String, in table: String) throws -> Bool {
        let target = column.lowercased()
        let cols = try queryRaw("PRAGMA table_info(\(table))", []) { row in
            row.text(1).lowercased()
        }
        return cols.contains(target)
    }

    private func migrate() throws {
        try exec("CREATE TABLE IF NOT EXISTS schema_migrations(version INTEGER PRIMARY KEY, applied_at REAL NOT NULL)")
        let current = Int(try scalar("SELECT COALESCE(MAX(version), 0) FROM schema_migrations")) ?? 0
        var to = current
        if to < 1 {
            try exec("""
            CREATE TABLE IF NOT EXISTS notes(
                id TEXT PRIMARY KEY,
                content TEXT NOT NULL DEFAULT '',
                flagged INTEGER NOT NULL DEFAULT 0,
                flag_type INTEGER NOT NULL DEFAULT 0,
                folder INTEGER NOT NULL DEFAULT 0,
                created REAL NOT NULL,
                modified REAL NOT NULL,
                accessed REAL NOT NULL,
                lat REAL, lon REAL, mod_lat REAL, mod_lon REAL,
                permalink TEXT)
            """)
            try exec("""
            CREATE TABLE IF NOT EXISTS revisions(
                note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
                seq INTEGER NOT NULL,
                content TEXT NOT NULL,
                saved_at REAL NOT NULL,
                PRIMARY KEY(note_id, seq))
            """)
            try exec("CREATE TABLE IF NOT EXISTS tags(id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE)")
            try exec("""
            CREATE TABLE IF NOT EXISTS note_tags(
                note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
                tag_id TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
                PRIMARY KEY(note_id, tag_id))
            """)
            try exec("CREATE INDEX IF NOT EXISTS idx_notes_modified ON notes(modified DESC)")
            try exec("CREATE INDEX IF NOT EXISTS idx_notes_folder ON notes(folder, modified DESC)")
            try exec("CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(note_id UNINDEXED, content, tokenize='unicode61')")
            try exec("""
            CREATE TABLE IF NOT EXISTS sync_state(
                peer TEXT PRIMARY KEY,
                pushed_watermark REAL NOT NULL DEFAULT 0,
                pulled_watermark REAL NOT NULL DEFAULT 0)
            """)
            to = 1
        }
        if to < 2 {
            try exec("CREATE TABLE IF NOT EXISTS workspaces(id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, spec TEXT NOT NULL)")
            try exec("CREATE TABLE IF NOT EXISTS actions(id TEXT PRIMARY KEY, name TEXT NOT NULL, group_id TEXT, sort INTEGER NOT NULL DEFAULT 0, spec TEXT NOT NULL, icon TEXT)")
            try exec("CREATE TABLE IF NOT EXISTS action_groups(id TEXT PRIMARY KEY, name TEXT NOT NULL, parent_id TEXT, sort INTEGER NOT NULL DEFAULT 0)")
            try exec("""
            CREATE TABLE IF NOT EXISTS runs(
                id TEXT PRIMARY KEY,
                action_id TEXT NOT NULL REFERENCES actions(id) ON DELETE CASCADE,
                note_id TEXT,
                started REAL NOT NULL,
                status TEXT NOT NULL,
                log TEXT NOT NULL DEFAULT '',
                duration_ms INTEGER NOT NULL DEFAULT 0)
            """)
            to = 2
        }
        if to < 3 {
            if !(try hasColumn("synced_at", in: "notes")) {
                try exec("ALTER TABLE notes ADD COLUMN synced_at REAL")
            }
            to = 3
        }

        if to != current {
            try bindExec("INSERT OR REPLACE INTO schema_migrations(version, applied_at) VALUES(?, ?)",
                         [.int(Int64(to)), .double(Date().timeIntervalSince1970)])
        }
    }

    // MARK: - The keystroke contract

    /// Persist one editor-buffer change synchronously. The caller must not
    /// paint the character until this returns. One transaction per keystroke;
    /// with synchronous=FULL the commit fsyncs before returning.
    public func commitKeystroke(noteID: String, content: String,
                                at time: TimeInterval = Date().timeIntervalSince1970) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try bindExec("""
            INSERT INTO notes(id, content, created, modified, accessed)
            VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                content=excluded.content,
                modified=excluded.modified,
                accessed=excluded.accessed
            """, [.text(noteID), .text(content), .double(time), .double(time), .double(time)])
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    /// Snapshot a revision when content changed since the last one. Called
    /// from the derived-data coalescer, never on the keystroke path.
    public func snapshotRevisionIfNeeded(noteID: String, content: String,
                                         at time: TimeInterval = Date().timeIntervalSince1970) throws {
        let last = try scalarOptional(
            "SELECT content FROM revisions WHERE note_id=? ORDER BY seq DESC LIMIT 1",
            [.text(noteID)])
        if last == content { return }
        let seq = (Int(try scalar(
            "SELECT COALESCE(MAX(seq), 0) FROM revisions WHERE note_id=?",
            [.text(noteID)])) ?? 0) + 1
        try exec("BEGIN IMMEDIATE")
        do {
            try bindExec("INSERT INTO revisions(note_id, seq, content, saved_at) VALUES(?, ?, ?, ?)",
                         [.text(noteID), .int(Int64(seq)), .text(content), .double(time)])
            // The desktop caps history at 200 revisions per note; keep the
            // two stores symmetric.
            try bindExec(
                "DELETE FROM revisions WHERE note_id=? AND seq <= ?",
                [.text(noteID), .int(Int64(seq - 200))])
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    // MARK: - Derived-data coalescer (50 ms idle path)

    /// Refresh the FTS row for one note. Never called on the keystroke path.
    public func reindex(noteID: String, content: String) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try bindExec("DELETE FROM fts WHERE note_id=?", [.text(noteID)])
            try bindExec("INSERT INTO fts(note_id, content) VALUES(?, ?)",
                         [.text(noteID), .text(content)])
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    // MARK: - Listing, flags, folders, tags, search, history

    public func notes(folder: Folder) throws -> [Note] {
        return try queryNotes(
            "SELECT id, content, flagged, flag_type, folder, created, modified "
            + "FROM notes WHERE folder=? ORDER BY modified DESC",
            [.int(Int64(folder.rawValue))])
    }

    public func flagged() throws -> [Note] {
        return try queryNotes(
            "SELECT id, content, flagged, flag_type, folder, created, modified "
            + "FROM notes WHERE flagged=1 ORDER BY modified DESC", [])
    }

    /// The single newest note in a folder — the launch path's lastOpen
    /// candidate. A LIMIT 1 read: the caller must not materialize the
    /// whole list to answer it.
    public func newestNote(folder: Folder) throws -> Note? {
        return try queryNotes(
            "SELECT id, content, flagged, flag_type, folder, created, modified "
            + "FROM notes WHERE folder=? ORDER BY modified DESC LIMIT 1",
            [.int(Int64(folder.rawValue))]).first
    }

    /// Fetch notes by id set (the in-memory index's hit list), newest
    /// first, capped at 200 like every other listing.
    public func notes(ids: [String]) throws -> [Note] {
        guard !ids.isEmpty else { return [] }
        let qs = ids.map { _ in "?" }.joined(separator: ",")
        return try queryNotes(
            "SELECT id, content, flagged, flag_type, folder, created, modified "
            + "FROM notes WHERE id IN (" + qs + ") ORDER BY modified DESC LIMIT 200",
            ids.map { .text($0) })
    }

    /// Every note's (id, content, modified) — the in-memory index's
    /// initial corpus. Read once, on a background lane, at launch.
    public func allSearchRows() throws
        -> [(id: String, content: String, modified: Double)] {
        return try queryRaw(
            "SELECT id, content, modified FROM notes", []) { row in
            (row.text(0), row.text(1), row.double(2))
        }
    }

    public func flag(_ id: String, _ on: Bool, type: Int = 1) throws {
        try bindExec("UPDATE notes SET flagged=?, flag_type=? WHERE id=?",
                     [.int(on ? 1 : 0), .int(Int64(on ? type : 0)), .text(id)])
    }

    public func move(_ id: String, toFolder folder: Folder) throws {
        try bindExec("UPDATE notes SET folder=? WHERE id=?",
                     [.int(Int64(folder.rawValue)), .text(id)])
    }

    @discardableResult
    public func createNote(id: String, at time: TimeInterval = Date().timeIntervalSince1970) throws -> Note {
        try bindExec("INSERT INTO notes(id, content, created, modified, accessed) VALUES(?, '', ?, ?, ?)",
                     [.text(id), .double(time), .double(time), .double(time)])
        return Note(id: id, content: "", created: time, modified: time)
    }

    public func note(id: String) throws -> Note? {
        return try queryNotes(
            "SELECT id, content, flagged, flag_type, folder, created, modified "
            + "FROM notes WHERE id=?", [.text(id)]).first
    }

    public func addTag(_ name: String, to id: String) throws {
        let tagID = "t:" + name
        try bindExec("INSERT OR IGNORE INTO tags(id, name) VALUES(?, ?)",
                     [.text(tagID), .text(name)])
        try bindExec("INSERT OR IGNORE INTO note_tags(note_id, tag_id) VALUES(?, ?)",
                     [.text(id), .text(tagID)])
    }

    public func removeTag(_ name: String, from id: String) throws {
        try bindExec("DELETE FROM note_tags WHERE note_id=? AND "
            + "tag_id=(SELECT id FROM tags WHERE name=?)", [.text(id), .text(name)])
    }

    public func tags(of id: String) throws -> [String] {
        return try queryRaw(
            "SELECT t.name FROM tags t JOIN note_tags nt ON nt.tag_id=t.id "
            + "WHERE nt.note_id=? ORDER BY t.name", [.text(id)]) { row in
            row.text(0)
        }
    }

    /// Search unions the FTS index with a LIKE pass, so unindexed notes
    /// stay visible even when indexed ones match (w98 #1 finding). The FTS
    /// term is reduced to alphanumeric prefix tokens (a stray quote would
    /// throw a syntax error); the LIKE parameter is bound, so no manual
    /// quoting happens anywhere.
    public func search(_ term: String) throws -> [Note] {
        var ids = Set<String>()
        let tokens = term.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { $0.lowercased().replacingOccurrences(of: "\"", with: "") }
        if !tokens.isEmpty {
            // Quote each token as a phrase with a prefix star: bare
            // uppercase OR/AND/NOT would parse as boolean operators and a
            // stray star throws. A quoted phrase with a trailing star is
            // prefix matching, always safe.
            let match = tokens.map { "\"\($0)\"*" }.joined(separator: " ")
            let ftsIDs = try queryRaw(
                "SELECT notes.id FROM fts JOIN notes ON notes.id = fts.note_id "
                + "WHERE fts MATCH ?", [.text(match)]) { row in row.text(0) }
            ids.formUnion(ftsIDs)
        }
        let likeIDs = try queryRaw(
            "SELECT id FROM notes WHERE content LIKE ? ORDER BY modified DESC LIMIT 200",
            [.text("%" + term + "%")]) { row in row.text(0) }
        ids.formUnion(likeIDs)
        guard !ids.isEmpty else { return [] }
        let quoted = ids.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }
            .joined(separator: ",")
        return try queryNotes(
            "SELECT id, content, flagged, flag_type, folder, created, modified "
            + "FROM notes WHERE id IN (" + quoted + ") ORDER BY modified DESC LIMIT 200", [])
    }

    public func revisions(of id: String) throws -> [(seq: Int, content: String, savedAt: TimeInterval)] {
        return try queryRaw(
            "SELECT seq, content, saved_at FROM revisions WHERE note_id=? ORDER BY seq",
            [.text(id)]) { row in
            (Int(row.int(0)), row.text(1), row.double(2))
        }
    }

    public func revisionContent(noteID: String, seq: Int) throws -> String? {
        return try scalarOptional(
            "SELECT content FROM revisions WHERE note_id=? AND seq=?",
            [.text(noteID), .int(Int64(seq))])
    }

    // MARK: - SQL plumbing

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &err)
        guard rc == SQLITE_OK else {
            let d = err.map { String(cString: $0) } ?? "rc=\(rc)"
            sqlite3_free(err)
            throw StoreError.exec(sql, d)
        }
    }

    func prepare(_ sql: String, _ binds: [Value]) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError.exec(sql, String(cString: sqlite3_errmsg(handle)))
        }
        for (i, v) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .int(let n): sqlite3_bind_int64(stmt, idx, n)
            case .double(let d): sqlite3_bind_double(stmt, idx, d)
            }
        }
        return stmt
    }

    func bindExec(_ sql: String, _ binds: [Value]) throws {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw StoreError.step(sql, String(cString: sqlite3_errmsg(handle)))
        }
    }

    func scalar(_ sql: String, _ binds: [Value] = []) throws -> String {
        return try scalarOptional(sql, binds) ?? ""
    }

    /// First column of the first row; nil when the query returns no row.
    func scalarOptional(_ sql: String, _ binds: [Value] = []) throws -> String? {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            if sqlite3_errcode(handle) == SQLITE_OK || sqlite3_errcode(handle) == SQLITE_DONE {
                return nil
            }
            throw StoreError.step(sql, String(cString: sqlite3_errmsg(handle)))
        }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    func queryNotes(_ sql: String, _ binds: [Value]) throws -> [Note] {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        var out: [Note] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Note(
                id: columnText(stmt, 0),
                content: columnText(stmt, 1),
                flagged: sqlite3_column_int64(stmt, 2) != 0,
                flagType: Int(sqlite3_column_int64(stmt, 3)),
                folder: Int(sqlite3_column_int64(stmt, 4)),
                created: sqlite3_column_double(stmt, 5),
                modified: sqlite3_column_double(stmt, 6)))
        }
        return out
    }

    func queryRaw<T>(_ sql: String, _ binds: [Value],
                             _ map: (Row) -> T) throws -> [T] {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(map(Row(stmt: stmt!)))
        }
        return out
    }

    struct Row {
        let stmt: OpaquePointer
        func text(_ i: Int32) -> String { columnText(stmt, i) }
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
        func double(_ i: Int32) -> TimeInterval { sqlite3_column_double(stmt, i) }
        func isNull(_ i: Int32) -> Bool {
            sqlite3_column_type(stmt, i) == SQLITE_NULL
        }
    }
}

func columnText(_ stmt: OpaquePointer?, _ i: Int32) -> String {
    sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
}

// MARK: - Sync support

extension NoteStore {
    func readWatermark(peer: String, direction: String) throws -> Double {
        return Double(try scalar(
            "SELECT " + direction + " FROM sync_state WHERE peer=?",
            [.text(peer)])) ?? 0
    }

    func writeWatermark(peer: String, direction: String, value: Double) throws {
        try bindExec(
            "INSERT INTO sync_state(peer, " + direction + ") VALUES(?, ?) "
            + "ON CONFLICT(peer) DO UPDATE SET " + direction + "=excluded." + direction,
            [.text(peer), .double(value)])
    }
}

public struct ChangedNote: Codable, Sendable {
    public var id: String
    public var content: String
    public var folder: Int
    public var flagged: Bool
    public var flagType: Int
    public var modified: TimeInterval
    public var revision: Int

    public init(id: String, content: String, folder: Int, flagged: Bool,
                flagType: Int, modified: TimeInterval, revision: Int) {
        self.id = id
        self.content = content
        self.folder = folder
        self.flagged = flagged
        self.flagType = flagType
        self.modified = modified
        self.revision = revision
    }
}

extension NoteStore {
    /// Changed (created, edited, moved, flagged) since the watermark. The
    /// row's `modified` timestamp doubles as the per-note revision for
    /// watermark comparison until the server issues its own counters.
    public func changedSince(_ watermark: Double) throws -> [ChangedNote] {
        let stmt = try prepare(
            "SELECT id, content, folder, flagged, flag_type, modified FROM notes "
            + "WHERE modified > ? ORDER BY modified", [.double(watermark)])
        defer { sqlite3_finalize(stmt) }
        var out: [ChangedNote] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(ChangedNote(
                id: columnText(stmt, 0),
                content: columnText(stmt, 1),
                folder: Int(sqlite3_column_int64(stmt, 2)),
                flagged: sqlite3_column_int64(stmt, 3) != 0,
                flagType: Int(sqlite3_column_int64(stmt, 4)),
                modified: sqlite3_column_double(stmt, 5),
                revision: Int(sqlite3_column_double(stmt, 5))))
        }
        return out
    }

    /// Apply one remote change. Returns true when the note changed.
    /// Last-writer-wins by `modified`; on a true conflict (local content
    /// differs and is newer-or-equal), the local content is copied aside as
    /// a conflict copy first, so nothing is ever destroyed.
    public func applyRemote(change: ChangedNote, peer: String,
                            conflictTitle: String) throws -> Bool {
        if let local = try note(id: change.id) {
            if local.content == change.content && local.folder == change.folder
                && local.flagged == change.flagged {
                return false
            }
            if change.modified > local.modified {
                // Remote wins; the differing local content is copied aside
                // first so the reconciliation never destroys a keystroke.
                if local.content != change.content {
                    let copyID = UUID().uuidString
                    let t = Date().timeIntervalSince1970
                    try bindExec(
                        "INSERT INTO notes(id, content, created, modified, accessed) "
                        + "VALUES(?, ?, ?, ?, ?)",
                        [.text(copyID),
                         .text(conflictTitle + "\n\n" + local.content),
                         .double(t), .double(t), .double(t)])
                }
                try bindExec(
                    "UPDATE notes SET content=?, folder=?, flagged=?, flag_type=?, modified=? WHERE id=?",
                    [.text(change.content), .int(Int64(change.folder)),
                     .int(change.flagged ? 1 : 0), .int(Int64(change.flagType)),
                     .double(change.modified), .text(change.id)])
                try reindex(noteID: change.id, content: change.content)
                return true
            }
            // Local is newer or equal: it already won; nothing to apply.
            return false
        }
        try bindExec(
            "INSERT INTO notes(id, content, folder, flagged, flag_type, created, modified, accessed) "
            + "VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
            [.text(change.id), .text(change.content), .int(Int64(change.folder)),
             .int(change.flagged ? 1 : 0), .int(Int64(change.flagType)),
             .double(change.modified), .double(change.modified), .double(change.modified)])
        try reindex(noteID: change.id, content: change.content)
        return true
    }
}


// MARK: - Bundle sync plumbing (SyncBundle; one transaction per merge)

extension NoteStore {
    @discardableResult
    func mergeBundle(_ remote: [String: Any], now: Date = Date()) throws -> MergeSummary {
        try beginSyncMerge()
        let summary: MergeSummary
        do {
            summary = try SyncBundle.mergeBody(remote, into: self, now: now)
            try commitSyncMerge()
        } catch {
            rollbackSyncMerge()
            throw error
        }
        // Applied rows land in FTS AFTER the merge commit — reindex opens
        // its own transaction and must not nest inside the merge's.
        for a in summary.applied {
            try? reindex(noteID: a.id, content: a.content)
        }
        return summary
    }

    func beginSyncMerge() throws {
        try exec("BEGIN IMMEDIATE")
    }

    func commitSyncMerge() throws {
        try exec("COMMIT")
    }

    func rollbackSyncMerge() {
        try? exec("ROLLBACK")
    }

    func setNoteWatermark(_ id: String, _ value: TimeInterval) throws {
        try bindExec(
            "INSERT INTO sync_state(peer, pulled_watermark) VALUES('bundle', ?) "
            + "ON CONFLICT(peer) DO UPDATE SET pulled_watermark=excluded.pulled_watermark",
            [.double(value)])
        // The per-note sync stamp: the sweep's never-synced test reads it.
        try bindExec("UPDATE notes SET synced_at=? WHERE id=?",
                     [.double(value), .text(id)])
    }

    func noteWatermark(_ id: String) throws -> Double? {
        let row = try scalarOptional(
            "SELECT pulled_watermark FROM sync_state WHERE peer='bundle'")
        return row.flatMap(Double.init)
    }

    /// Insert a remote row verbatim (all the bundle's fields).
    func insertRemoteRow(_ row: [String: Any]) throws {
        let id = row["id"] as? String ?? UUID().uuidString
        let content = row["content"] as? String ?? ""
        let folder = row["folder"] as? Int ?? 0
        let flagged = ((row["flagged"] as? Int) ?? 0) != 0
        let flagType = row["flag_type"] as? Int ?? 0
        let created = row["created"] as? Double ?? Date().timeIntervalSince1970
        let modified = row["modified"] as? Double ?? created
        let accessed = row["accessed"] as? Double ?? Date().timeIntervalSince1970
        try bindExec(
            "INSERT INTO notes(id, content, folder, flagged, flag_type, created, modified, accessed) "
            + "VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
            [.text(id), .text(content), .int(Int64(folder)),
             .int(flagged ? 1 : 0), .int(Int64(flagType)),
             .double(created), .double(modified), .double(accessed)])
    }

    /// The winner content lands on the existing row (LWW apply).
    func applyRemoteContent(_ row: [String: Any]) throws {
        guard let id = row["id"] as? String else { return }
        try bindExec(
            "UPDATE notes SET content=?, folder=?, flagged=?, flag_type=?, modified=? WHERE id=?",
            [.text(row["content"] as? String ?? ""),
             .int(Int64(row["folder"] as? Int ?? 0)),
             .int(((row["flagged"] as? Int) ?? 0) != 0 ? 1 : 0),
             .int(Int64(row["flag_type"] as? Int ?? 0)),
             .double(row["modified"] as? Double ?? 0), .text(id)])
    }

    /// A conflict copy: the loser's fields, prefixed content.
    func insertRawNote(id: String, content: String, folder: Int, flagged: Bool,
                       flagType: Int, created: TimeInterval,
                       modified: TimeInterval, accessed: TimeInterval) throws {
        try bindExec(
            "INSERT INTO notes(id, content, folder, flagged, flag_type, created, modified, accessed) "
            + "VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
            [.text(id), .text(content), .int(Int64(folder)),
             .int(flagged ? 1 : 0), .int(Int64(flagType)),
             .double(created), .double(modified), .double(accessed)])
    }

    func importWorkspaceNamed(_ name: String, spec: Any?) throws {
        let id = "ws:" + name
        let specText: String
        if let s = spec as? String {
            specText = s
        } else if let d = spec {
            specText = String(data: try JSONSerialization.data(withJSONObject: d),
                              encoding: .utf8) ?? "{}"
        } else {
            specText = "{}"
        }
        try bindExec(
            "INSERT INTO workspaces(id, name, spec) VALUES(?, ?, ?) "
            + "ON CONFLICT(name) DO NOTHING",
            [.text(id), .text(name), .text(specText)])
    }

    func importTag(_ name: String) throws -> String {
        let existing = try scalarOptional("SELECT id FROM tags WHERE name=?",
                                          [.text(name)])
        if let existing { return existing }
        let tagID = UUID().uuidString
        try bindExec("INSERT INTO tags(id, name) VALUES(?, ?)",
                     [.text(tagID), .text(name)])
        return tagID
    }

    /// The full export in the desktop's omacatch-sync/1 shape. Notes that
    /// went through a merge carry `base` = the `modified` the peer stored
    /// at last sync (the synced_at stamp): the server's #7 fast-forward
    /// check reads it to take our edit outright when we edited the stored
    /// version, instead of minting a spurious conflict copy.
    func exportBundle() throws -> [String: Any] {
        var out: [String: Any] = [:]
        out["format"] = SyncBundle.format
        out["notes"] = try queryRaw(
            "SELECT * FROM notes ORDER BY modified", []) { row in
            var note: [String: Any] =
                ["id": row.text(0), "content": row.text(1),
                 "folder": Int(row.int(4)), "flagged": row.int(2),
                 "flag_type": Int(row.int(3)),
                 "created": row.double(5), "modified": row.double(6),
                 "accessed": row.double(7)]
            if !row.isNull(13) {   // synced_at
                note["base"] = row.double(13)
            }
            return note
        }
        out["tags"] = try queryRaw("SELECT id, name FROM tags", []) { row in
            ["id": row.text(0), "name": row.text(1)]
        }
        out["note_tags"] = try queryRaw(
            "SELECT nt.note_id, t.name AS tag_name FROM note_tags nt "
            + "JOIN tags t ON t.id = nt.tag_id", []) { row in
            ["note_id": row.text(0), "tag_name": row.text(1)]
        }
        out["workspaces"] = try queryRaw(
            "SELECT id, name, spec FROM workspaces", []) { row in
            ["id": row.text(0), "name": row.text(1), "spec": row.text(2)]
        }
        out["exported"] = Date().timeIntervalSince1970
        return out
    }
}


/// The surface SyncBundle.merge needs. Implemented by the editor's
/// NoteStore connection and by the dedicated background sync connection,
/// so sync transactions never touch the editor's handle.
protocol SyncApplying {
    func syncNote(id: String) throws -> NoteStore.Note?
    /// The `modified` the peer stored for this note at last sync — the
    /// incoming fast-forward check's base. NULL (never synced) -> nil.
    func syncNoteSyncedAt(_ id: String) throws -> Double?
    func syncSetNoteWatermark(_ id: String, _ value: TimeInterval) throws
    func syncInsertRawNote(id: String, content: String, folder: Int,
                           flagged: Bool, flagType: Int, created: TimeInterval,
                           modified: TimeInterval, accessed: TimeInterval) throws
    func syncApplyRemoteContent(_ row: [String: Any]) throws
    func syncImportWorkspaceNamed(_ name: String, spec: Any?) throws
    func syncImportTag(_ name: String) throws -> String
    func syncLink(noteID: String, tagID: String) throws
}


extension NoteStore: SyncApplying {
    func syncNote(id: String) throws -> NoteStore.Note? {
        return try note(id: id)
    }

    func syncNoteSyncedAt(_ id: String) throws -> Double? {
        return try scalarOptional(
            "SELECT synced_at FROM notes WHERE id=?", [.text(id)])
            .flatMap(Double.init)
    }

    func syncSetNoteWatermark(_ id: String, _ value: TimeInterval) throws {
        try setNoteWatermark(id, value)
    }

    func syncInsertRawNote(id: String, content: String, folder: Int,
                           flagged: Bool, flagType: Int, created: TimeInterval,
                           modified: TimeInterval, accessed: TimeInterval) throws {
        try insertRawNote(id: id, content: content, folder: folder,
                          flagged: flagged, flagType: flagType,
                          created: created, modified: modified, accessed: accessed)
    }

    func syncApplyRemoteContent(_ row: [String: Any]) throws {
        try applyRemoteContent(row)
    }

    func syncImportWorkspaceNamed(_ name: String, spec: Any?) throws {
        try importWorkspaceNamed(name, spec: spec)
    }

    func syncImportTag(_ name: String) throws -> String {
        return try importTag(name)
    }

    func syncLink(noteID: String, tagID: String) throws {
        try bindExec("INSERT OR IGNORE INTO note_tags(note_id, tag_id) VALUES(?, ?)",
                     [.text(noteID), .text(tagID)])
    }
}

// The connection is opened SQLITE_OPEN_FULLMUTEX, so every method serializes
// through the handle's mutex — the store is safe to call from the coalescer,
// the sync connection, and the launch-time index build off the main thread.
extension NoteStore: @unchecked Sendable {}

import Foundation
import CSQLite

/// A dedicated WAL SQLite connection for background sync, isolated from
/// the editor's connection: SyncBundle.merge holds BEGIN IMMEDIATE while
/// it works, and with a second connection the editor's per-keystroke
/// commits never contend (busy_timeout makes the writer-writer case wait
/// instead of failing). WAL allows one writer + readers concurrently; the
/// sync is the only other writer, and its transaction is short.
final class SyncConnection: SyncApplying {
    private var handle: OpaquePointer?
    let path: String

    init(path: String) throws {
        self.path = path
        var h: OpaquePointer?
        let rc = sqlite3_open_v2(path, &h,
                                 SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
                                 nil)
        guard rc == SQLITE_OK, let h else {
            let d = h.map { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            sqlite3_close(h)
            throw NoteStore.StoreError.open(d)
        }
        handle = h
        try exec("PRAGMA busy_timeout=5000")   // wait, never fail a keystroke
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=NORMAL")  // sync runs in bulk, not per key
    }

    func close() {
        if let handle {
            sqlite3_close(handle)
        }
    }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &err)
        guard rc == SQLITE_OK else {
            let d = err.map { String(cString: $0) } ?? "rc=\(rc)"
            sqlite3_free(err)
            throw NoteStore.StoreError.exec(sql, d)
        }
    }

    func prepare(_ sql: String, _ binds: [NoteStore.Value]) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt else {
            throw NoteStore.StoreError.exec(sql,
                String(cString: sqlite3_errmsg(handle)))
        }
        for (i, v) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case .text(let s):
                sqlite3_bind_text(stmt, idx, s, -1,
                                  unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .int(let n): sqlite3_bind_int64(stmt, idx, n)
            case .double(let d): sqlite3_bind_double(stmt, idx, d)
            }
        }
        return stmt
    }

    // MARK: - SyncApplying

    func syncNote(id: String) throws -> NoteStore.Note? {
        let rows = try queryRows(
            "SELECT id, content, flagged, flag_type, folder, created, modified "
            + "FROM notes WHERE id=?", [.text(id)]) { row in
            NoteStore.Note(id: row.text(0), content: row.text(1),
                           flagged: row.int(2) != 0, flagType: Int(row.int(3)),
                           folder: Int(row.int(4)), created: row.double(5),
                           modified: row.double(6))
        }
        return rows.first
    }

    func syncNoteSyncedAt(_ id: String) throws -> Double? {
        let stmt = try prepare("SELECT synced_at FROM notes WHERE id=?",
                               [.text(id)])
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              sqlite3_column_type(stmt, 0) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_double(stmt, 0)
    }

    func syncSetNoteWatermark(_ id: String, _ value: TimeInterval) throws {
        try exec(
            "INSERT INTO sync_state(peer, pulled_watermark) VALUES('bundle', "
            + String(value) + ") ON CONFLICT(peer) DO UPDATE SET "
            + "pulled_watermark=excluded.pulled_watermark")
        let stamp = try prepare("UPDATE notes SET synced_at=? WHERE id=?",
            [.double(value), .text(id)])
        defer { sqlite3_finalize(stamp) }
        guard sqlite3_step(stamp) == SQLITE_DONE else {
            throw NoteStore.StoreError.step("stampSyncedAt",
                String(cString: sqlite3_errmsg(handle)))
        }
    }

    func syncInsertRawNote(id: String, content: String, folder: Int,
                           flagged: Bool, flagType: Int, created: TimeInterval,
                           modified: TimeInterval, accessed: TimeInterval) throws {
        let stmt = try prepare(
            "INSERT INTO notes(id, content, folder, flagged, flag_type, created, modified, accessed) "
            + "VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
            [.text(id), .text(content), .int(Int64(folder)),
             .int(flagged ? 1 : 0), .int(Int64(flagType)),
             .double(created), .double(modified), .double(accessed)])
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NoteStore.StoreError.step("insertRemoteRow",
                String(cString: sqlite3_errmsg(handle)))
        }
    }

    func syncApplyRemoteContent(_ row: [String: Any]) throws {
        guard let id = row["id"] as? String else { return }
        let content = row["content"] as? String ?? ""
        let folder = row["folder"] as? Int ?? 0
        let flagged = ((row["flagged"] as? Int) ?? 0) != 0
        let flagType = row["flag_type"] as? Int ?? 0
        let modified = row["modified"] as? Double ?? Date().timeIntervalSince1970
        let stmt = try prepare(
            "UPDATE notes SET content=?, folder=?, flagged=?, flag_type=?, modified=? WHERE id=?",
            [.text(content), .int(Int64(folder)), .int(flagged ? 1 : 0),
             .int(Int64(flagType)), .double(modified), .text(id)])
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NoteStore.StoreError.step("applyRemoteContent",
                String(cString: sqlite3_errmsg(handle)))
        }
    }

    func syncImportWorkspaceNamed(_ name: String, spec: Any?) throws {
        let id = "ws:" + name
        let specText: String
        if let s = spec as? String {
            specText = s
        } else if let d = spec,
                  let data = try? JSONSerialization.data(withJSONObject: d) {
            specText = String(data: data, encoding: .utf8) ?? "{}"
        } else {
            specText = "{}"
        }
        let stmt = try prepare(
            "INSERT INTO workspaces(id, name, spec) VALUES(?, ?, ?) "
            + "ON CONFLICT(name) DO NOTHING",
            [.text(id), .text(name), .text(specText)])
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NoteStore.StoreError.step("importWorkspaceNamed",
                String(cString: sqlite3_errmsg(handle)))
        }
    }

    func syncImportTag(_ name: String) throws -> String {
        let stmt = try prepare("SELECT id FROM tags WHERE name=?", [.text(name)])
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        }
        let tagID = UUID().uuidString
        let insert = try prepare("INSERT INTO tags(id, name) VALUES(?, ?)",
                                 [.text(tagID), .text(name)])
        defer { sqlite3_finalize(insert) }
        guard sqlite3_step(insert) == SQLITE_DONE else {
            throw NoteStore.StoreError.step("importTag",
                String(cString: sqlite3_errmsg(handle)))
        }
        return tagID
    }

    func syncLink(noteID: String, tagID: String) throws {
        let stmt = try prepare(
            "INSERT OR IGNORE INTO note_tags(note_id, tag_id) VALUES(?, ?)",
            [.text(noteID), .text(tagID)])
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NoteStore.StoreError.step("syncLink",
                String(cString: sqlite3_errmsg(handle)))
        }
    }

    // MARK: - Export + merge

    func exportBundle() throws -> [String: Any] {
        var out: [String: Any] = [:]
        out["format"] = SyncBundle.format
        // `base` rides along on every previously-synced note: the server's
        // #7 fast-forward check takes our edit outright when we edited the
        // version it stores, instead of minting a spurious conflict copy.
        out["notes"] = try queryRows("SELECT * FROM notes ORDER BY modified", []) { row in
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
        out["tags"] = try queryRows("SELECT id, name FROM tags", []) { row in
            ["id": row.text(0), "name": row.text(1)]
        }
        out["note_tags"] = try queryRows(
            "SELECT nt.note_id, t.name AS tag_name FROM note_tags nt "
            + "JOIN tags t ON t.id = nt.tag_id", []) { row in
            ["note_id": row.text(0), "tag_name": row.text(1)]
        }
        out["workspaces"] = try queryRows(
            "SELECT id, name, spec FROM workspaces", []) { row in
            ["id": row.text(0), "name": row.text(1), "spec": row.text(2)]
        }
        out["exported"] = Date().timeIntervalSince1970
        return out
    }

    func queryRows<T>(_ sql: String, _ binds: [NoteStore.Value],
                      _ map: (SyncRow) -> T) throws -> [T] {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(map(SyncRow(stmt: stmt!)))
        }
        return out
    }

    /// Refresh one note's FTS row on THIS connection — called after the
    /// merge commit, never inside its transaction (reindex opens its own).
    func reindexNote(id: String, content: String) throws {
        let del = try prepare("DELETE FROM fts WHERE note_id=?", [.text(id)])
        defer { sqlite3_finalize(del) }
        guard sqlite3_step(del) == SQLITE_DONE else {
            throw NoteStore.StoreError.step("reindex",
                String(cString: sqlite3_errmsg(handle)))
        }
        let ins = try prepare("INSERT INTO fts(note_id, content) VALUES(?, ?)",
                              [.text(id), .text(content)])
        defer { sqlite3_finalize(ins) }
        guard sqlite3_step(ins) == SQLITE_DONE else {
            throw NoteStore.StoreError.step("reindex",
                String(cString: sqlite3_errmsg(handle)))
        }
    }

    func merge(_ remote: [String: Any], now: Date = Date()) throws
        -> MergeSummary {
        try exec("BEGIN IMMEDIATE")
        let summary: MergeSummary
        do {
            summary = try SyncBundle.mergeBody(remote, into: self, now: now)
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
        // Applied rows land in FTS after commit; a pulled edit that never
        // reindexed would stay invisible to store.search until retyped.
        for a in summary.applied {
            try? reindexNote(id: a.id, content: a.content)
        }
        return summary
    }
}

struct SyncRow {
    let stmt: OpaquePointer
    func text(_ i: Int32) -> String {
        sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
    }
    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    func double(_ i: Int32) -> TimeInterval { sqlite3_column_double(stmt, i) }
    func isNull(_ i: Int32) -> Bool {
        sqlite3_column_type(stmt, i) == SQLITE_NULL
    }
}

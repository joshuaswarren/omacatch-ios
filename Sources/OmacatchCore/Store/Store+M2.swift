import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

// MARK: - Workspaces (saved filter presets)

public struct Workspace: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// JSON spec: {"folder": 0, "tag": "work", "sort": "modified"} — the
    /// same shape the desktop stores, so presets transfer by sync.
    public var spec: String

    public init(id: String, name: String, spec: String) {
        self.id = id
        self.name = name
        self.spec = spec
    }
}

public struct WorkspaceFilter: Codable, Equatable, Sendable {
    public var folder: Int?
    public var tag: String?
    public var sort: String?

    public init(folder: Int? = nil, tag: String? = nil, sort: String? = "modified") {
        self.folder = folder
        self.tag = tag
        self.sort = sort
    }
}

extension NoteStore {
    public func saveWorkspace(name: String, filter: WorkspaceFilter) throws {
        let id = "ws:" + name
        let data = try JSONEncoder().encode(filter)
        try bindExec(
            "INSERT INTO workspaces(id, name, spec) VALUES(?, ?, ?) "
            + "ON CONFLICT(id) DO UPDATE SET spec=excluded.spec",
            [.text(id), .text(name), .text(String(data: data, encoding: .utf8) ?? "{}")])
    }

    public func deleteWorkspace(name: String) throws {
        try bindExec("DELETE FROM workspaces WHERE name=?", [.text(name)])
    }

    public func workspaces() throws -> [Workspace] {
        return try queryRaw(
            "SELECT id, name, spec FROM workspaces ORDER BY name", []) { row in
            Workspace(id: row.text(0), name: row.text(1), spec: row.text(2))
        }
    }

    public func workspaceFilter(_ workspace: Workspace) -> WorkspaceFilter? {
        return try? JSONDecoder().decode(WorkspaceFilter.self,
                                         from: Data(workspace.spec.utf8))
    }

    /// Notes matching a workspace filter: folder + tag + sort.
    public func notes(filter: WorkspaceFilter) throws -> [Note] {
        var sql = "SELECT n.id, n.content, n.flagged, n.flag_type, n.folder, n.created, n.modified "
            + "FROM notes n"
        var whereParts: [String] = []
        var binds: [Value] = []
        if let tag = filter.tag, !tag.isEmpty {
            // The join lands before the WHERE in the SQL text, so its bind
            // must come first too.
            sql += " JOIN note_tags nt ON nt.note_id=n.id "
                + "JOIN tags t ON t.id=nt.tag_id AND t.name=?"
            binds.append(.text(tag))
        }
        if let folder = filter.folder {
            whereParts.append("n.folder=?")
            binds.append(.int(Int64(folder)))
        }
        if !whereParts.isEmpty {
            sql += " WHERE " + whereParts.joined(separator: " AND ")
        }
        switch filter.sort {
        case "created": sql += " ORDER BY n.created DESC"
        case "title": sql += " ORDER BY n.content"
        default: sql += " ORDER BY n.modified DESC"
        }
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
}

// MARK: - Version history restore

extension NoteStore {
    /// Restore a revision: the current content snapshots first (nothing is
    /// destroyed), then the revision content becomes the note content
    /// through the same committed path as a keystroke.
    public func restoreRevision(noteID: String, seq: Int) throws -> String {
        guard let content = try revisionContent(noteID: noteID, seq: seq) else {
            throw StoreError.step("restoreRevision", "no revision \(seq)")
        }
        try commitKeystroke(noteID: noteID, content: content)
        try reindex(noteID: noteID, content: content)
        return content
    }
}

extension NoteStore {
    /// All tag names, alphabetical (the quick switcher's tag source).
    public func allTagNames() throws -> [String] {
        return try queryRaw("SELECT name FROM tags ORDER BY name", []) { row in
            row.text(0)
        }
    }
}

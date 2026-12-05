import Foundation
import CSQLite

/// The desktop Omacatch sync contract, byte-compatible (desktop
/// src/omacatch/sync.py + Store.export_bundle):
///
/// Bundle: {"format": "omacatch-sync/1", "notes": [<full rows>],
///          "tags": [{id, name}], "note_tags": [{note_id, tag_name}],
///          "workspaces": [{id, name, spec}], "exported": <epoch>}
/// Export: atomic — write tmp, fsync, rename over the target.
/// Merge: one BEGIN IMMEDIATE transaction, all-or-nothing. Deterministic
/// LWW on (modified, id); a divergent loser's content is NEVER discarded —
/// it becomes a conflict-copy note titled "<title> (conflict <stamp>)".
/// Tags and workspaces merge additively (union by name); deletions are not
/// propagated. Watermarks (sync_state) record the last synced modified per
/// note, updated inside the same transaction.
public enum SyncBundle {
    public static let format = "omacatch-sync/1"
    public static let bundleName = "omacatch-sync.json"

    // MARK: - Export

    static func export(_ store: NoteStore) throws -> [String: Any] {
        return try store.exportBundle()
    }

    /// Atomic file write: tmp + fsync + rename, matching the desktop's
    /// export_bundle_file. Readers never see a half-written bundle.
    static func writeBundleFile(_ bundle: [String: Any],
                                       to path: URL) throws {
        let dir = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir,
                                                withIntermediateDirectories: true)
        let tmp = path.appendingPathExtension("tmp")
        let data = try JSONSerialization.data(
            withJSONObject: bundle, options: [.sortedKeys])
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tmp)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()       // fsync before the rename
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        // The rename must land on a path the platform API accepts:
        // replaceItemAt needs an existing target on some Foundations,
        // so remove-then-move is the portable atomic-enough sequence.
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
        try FileManager.default.moveItem(at: tmp, to: path)
    }

    static func loadBundleFile(at path: URL) throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: path.path) else {
            return nil
        }
        let data = try Data(contentsOf: path)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // MARK: - Merge

    @discardableResult
    static func merge(_ remote: [String: Any], into store: SyncApplying,
                             now: Date = Date()) throws -> MergeSummary {
        return try mergeBody(remote, into: store, now: now)
    }

    static func mergeBody(_ remote: [String: Any], into store: SyncApplying,
                          now: Date) throws -> MergeSummary {
        var created = 0, conflicted = 0, updated = 0
        let rows = (remote["notes"] as? [[String: Any]]) ?? []
        // Strict per-row parse: a malformed row throws INSIDE the merge
        // transaction, so the whole merge rolls back (the sabotage test
        // exercises exactly this path). No silent coalescing of corrupt
        // bundles.
        // JSON numbers deserialize as Double on Linux Foundation and as
        // NSNumber/Int on Apple: numeric fields accept either shape and
        // normalize, or every desktop bundle would reject on the phone.
        func num(_ v: Any?) -> Double? {
            if let d = v as? Double { return d }
            if let i = v as? Int { return Double(i) }
            if let i64 = v as? Int64 { return Double(i64) }
            return nil
        }
        func strictRow(_ row: [String: Any]) throws -> (id: String,
            content: String, folder: Int, flagged: Int, flagType: Int,
            created: Double, modified: Double, accessed: Double) {
            guard let id = row["id"] as? String, !id.isEmpty else {
                throw SyncError.badPayload("note row without an id")
            }
            guard let content = row["content"] as? String else {
                throw SyncError.badPayload("note row without string content")
            }
            guard let folder = num(row["folder"]),
                  let flagged = num(row["flagged"]),
                  let flagType = num(row["flag_type"]),
                  let created = num(row["created"]),
                  let modified = num(row["modified"]),
                  let accessed = num(row["accessed"]) else {
                throw SyncError.badPayload("note row numeric fields are wrong")
            }
            return (id, content, Int(folder), Int(flagged), Int(flagType),
                    created, modified, accessed)
        }
        // A peer-supplied conflict copy may suppress the local copy only
        // when the peer's copy row survives this merge. Every merge path
        // except one leaves the copy's payload behind: the row lands
        // verbatim, matches a local row already, or loses a divergence and
        // is itself copied aside. The one path that discards remote
        // content is the stale-drop (a local note moved past base while
        // the row sits at or under base); trusting a payload from a row
        // that drops would lose the loser's content entirely.
        var remoteConflictPayloads = Set<String>()
        for rrow in rows {
            guard let payload = conflictPayload(
                rrow["content"] as? String ?? "") else { continue }
            let strict = try strictRow(rrow)
            var survives = true
            if let local = try store.syncNote(id: strict.id),
               local.content != strict.content {
                let base = try store.syncNoteSyncedAt(strict.id) ?? 0
                survives = !(local.modified > base
                             && strict.modified <= base)
            }
            if survives {
                remoteConflictPayloads.insert(payload)
            }
        }
        var applied: [AppliedNote] = []
        for rrow in rows {
            let strict = try strictRow(rrow)
            let rid = strict.id
            let rcontent = strict.content
            let rmod = strict.modified
            if let local = try store.syncNote(id: rid) {
                if local.content == rcontent {
                    // The stamp is what the PEER stores for this note —
                    // rmod, never max(): stamping a higher local modified
                    // would over-claim `base` on the next push and let our
                    // later edit fast-forward over a real peer change.
                    try store.syncSetNoteWatermark(rid, rmod)
                    continue
                }
                // Fast-forward checks (the server #7 contract, mirrored):
                // `base` is the version both sides last agreed on.
                //   remote FF: the peer moved base forward and our copy
                //              never touched it -> take the row outright.
                //   local FF:  our copy moved and the peer still sits at
                //              base -> our edit stands; the stale remote
                //              is a version we already synced, so copying
                //              it aside would mint a spurious "conflict".
                let base = try store.syncNoteSyncedAt(rid) ?? 0
                if rmod > base && local.modified <= base {
                    try store.syncApplyRemoteContent(rrow)
                    try store.syncSetNoteWatermark(rid, rmod)
                    applied.append(AppliedNote(id: rid, content: rcontent,
                                               modified: rmod))
                    updated += 1
                    continue
                }
                if local.modified > base && rmod <= base {
                    try store.syncSetNoteWatermark(rid, rmod)
                    continue
                }
                // True divergence (both moved past base, or no base):
                // deterministic LWW on (modified, id). The ids are equal
                // here, so the comparison is the modified stamp; ties
                // keep local.
                let winnerIsRemote = (rmod, rid) > (local.modified, rid)
                let loser: LocalMirror = winnerIsRemote
                    ? LocalMirror(from: local)
                    : LocalMirror(strict: strict)
                if !remoteConflictPayloads.contains(loser.content) {
                    let copyID = UUID().uuidString
                    let copyContent = SyncBundle.conflictTitle(
                        loser.content, now: now) + "\n\n" + loser.content
                    try store.syncInsertRawNote(id: copyID,
                        content: copyContent, folder: loser.folder,
                        flagged: loser.flagged, flagType: loser.flagType,
                        created: loser.created, modified: loser.modified,
                        accessed: now.timeIntervalSince1970)
                    applied.append(AppliedNote(id: copyID,
                        content: copyContent, modified: loser.modified))
                }
                conflicted += 1
                if winnerIsRemote {
                    try store.syncApplyRemoteContent(rrow)
                    applied.append(AppliedNote(id: rid, content: rcontent,
                                               modified: rmod))
                    updated += 1
                }
                try store.syncSetNoteWatermark(rid, rmod)
            } else {
                try store.syncInsertRawNote(id: strict.id, content: strict.content,
                    folder: strict.folder, flagged: strict.flagged != 0,
                    flagType: strict.flagType, created: strict.created,
                    modified: strict.modified, accessed: strict.accessed)
                try store.syncSetNoteWatermark(rid, rmod)
                applied.append(AppliedNote(id: rid, content: strict.content,
                                           modified: rmod))
                created += 1
            }
        }

        // Workspaces: union by name — an existing name keeps its spec.
        for ws in (remote["workspaces"] as? [[String: Any]]) ?? [] {
            guard let name = ws["name"] as? String else { continue }
            try store.syncImportWorkspaceNamed(name, spec: ws["spec"])
        }
        // Tags: union by name; note_tags link only to existing notes.
        for tag in (remote["tags"] as? [[String: Any]]) ?? [] {
            guard let name = tag["name"] as? String else { continue }
            _ = try store.syncImportTag(name)
        }
        for nt in (remote["note_tags"] as? [[String: Any]]) ?? [] {
            guard let noteID = nt["note_id"] as? String,
                  let name = nt["tag_name"] as? String,
                  try store.syncNote(id: noteID) != nil else { continue }
            let tagID = try store.syncImportTag(name)
            try store.syncLink(noteID: noteID, tagID: tagID)
        }
        return MergeSummary(created: created, conflicted: conflicted,
                            updated: updated, applied: applied)
    }

    static func conflictTitle(_ content: String, now: Date) -> String {
        let base = content.split(separator: "\n", omittingEmptySubsequences: false)
            .first.map(String.init) ?? ""
        let title = base.isEmpty ? "(empty)" : base
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return title + " (conflict " + df.string(from: now) + ")"
    }

    static func conflictPayload(_ content: String) -> String? {
        let parts = content.components(separatedBy: "\n\n")
        guard parts.count > 1,
              parts[0].contains("(conflict ") else { return nil }
        return parts.dropFirst().joined(separator: "\n\n")
    }
}

public struct MergeSummary: Equatable, Sendable {
    public var created: Int
    public var conflicted: Int
    public var updated: Int
    /// Every note the merge inserted or overwrote — including conflict
    /// copies — so FTS and the in-memory index can land the new content
    /// after the merge transaction commits.
    public var applied: [AppliedNote]

    public init(created: Int, conflicted: Int, updated: Int,
                applied: [AppliedNote] = []) {
        self.created = created
        self.conflicted = conflicted
        self.updated = updated
        self.applied = applied
    }
}

/// The loser side of a divergence, either mirrored from the local row or
/// read off the remote dict.
struct LocalMirror {
    var content: String
    var folder: Int
    var flagged: Bool
    var flagType: Int
    var created: TimeInterval
    var modified: TimeInterval

    init(from local: NoteStore.Note) {
        content = local.content
        folder = local.folder
        flagged = local.flagged
        flagType = local.flagType
        created = local.created
        modified = local.modified
    }

    init(strict: (id: String, content: String, folder: Int, flagged: Int,
                  flagType: Int, created: Double, modified: Double,
                  accessed: Double)) {
        content = strict.content
        folder = strict.folder
        flagged = strict.flagged != 0
        flagType = strict.flagType
        created = strict.created
        modified = strict.modified
    }
}

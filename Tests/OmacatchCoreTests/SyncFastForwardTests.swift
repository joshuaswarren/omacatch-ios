import XCTest
@testable import OmacatchCore

/// The #7 base-watermark contract: `synced_at` records the `modified` the
/// peer stored at last sync, exports ride it as `base`, and a peer row that
/// fast-forwards the base lands without a conflict copy.
final class SyncFastForwardTests: XCTestCase {
    private func tempStore() throws -> NoteStore {
        return try NoteStore(path: NSTemporaryDirectory() + "omacatch-ff-"
            + UUID().uuidString + "/s.sqlite")
    }

    private func bundle(_ rows: [[String: Any]]) -> [String: Any] {
        return ["format": "omacatch-sync/1", "notes": rows,
                "tags": [], "note_tags": [], "workspaces": []]
    }

    private func row(_ id: String, _ content: String, modified: Double)
        -> [String: Any] {
        return ["id": id, "content": content, "folder": 0, "flagged": 0,
                "flag_type": 0, "created": modified - 1,
                "modified": modified, "accessed": modified]
    }

    /// Seed a note through a real merge so its synced_at stamp is the
    /// peer-stored `modified` — the same base the next push exports.
    private func seed(_ store: NoteStore, _ id: String,
                      _ content: String, modified: Double) throws {
        _ = try store.mergeBundle(bundle([row(id, content,
                                              modified: modified)]))
    }

    func testNeverSyncedNoteOmitsBase() throws {
        let store = try tempStore()
        try store.createNote(id: "nb1")
        try store.commitKeystroke(noteID: "nb1", content: "typed", at: 50)
        let notes = try XCTUnwrap(
            SyncBundle.export(store)["notes"] as? [[String: Any]])
        XCTAssertNil(notes.first?["base"],
                     "a note that never merged must not claim a base")
    }

    func testSyncedNoteExportsBase() throws {
        let store = try tempStore()
        try seed(store, "sb1", "from peer", modified: 200)
        let notes = try XCTUnwrap(
            SyncBundle.export(store)["notes"] as? [[String: Any]])
        XCTAssertEqual(notes.first?["base"] as? Double, 200,
                       "base = the modified the peer stored at last sync")
    }

    func testIdenticalContentStampsPeerNotMax() throws {
        let store = try tempStore()
        try store.createNote(id: "mx1")
        // Local stamp runs ahead of the peer's, content identical: base
        // must stay the PEER's stored 200 — stamping 300 would over-claim
        // and let a later local edit fast-forward over a real peer change.
        try store.commitKeystroke(noteID: "mx1", content: "same", at: 300)
        _ = try store.mergeBundle(bundle([row("mx1", "same",
                                              modified: 200)]))
        let notes = try XCTUnwrap(
            SyncBundle.export(store)["notes"] as? [[String: Any]])
        XCTAssertEqual(notes.first?["base"] as? Double, 200)
    }

    func testRemoteFastForwardAppliesWithoutConflictCopy() throws {
        let store = try tempStore()
        try seed(store, "ff1", "v1", modified: 100)   // base = 100
        // The peer advanced the shared base; our copy never moved.
        let summary = try store.mergeBundle(
            bundle([row("ff1", "v2 from peer", modified: 150)]))
        XCTAssertEqual(summary.updated, 1)
        XCTAssertEqual(summary.conflicted, 0,
                       "a fast-forward must not mint a conflict copy")
        XCTAssertEqual(try store.note(id: "ff1")?.content, "v2 from peer")
        // The base moved forward with the applied version.
        let notes = try XCTUnwrap(
            SyncBundle.export(store)["notes"] as? [[String: Any]])
        XCTAssertEqual(notes.first?["base"] as? Double, 150)
    }

    func testLocalFastForwardKeepsEditWithoutCopy() throws {
        let store = try tempStore()
        try seed(store, "lf1", "v1", modified: 100)   // base = 100
        try store.commitKeystroke(noteID: "lf1", content: "v2 local",
                                  at: 200)              // we moved past base
        // The peer still sits at base: our edit stands, and the stale
        // row (a version we already synced) is not copied aside.
        let summary = try store.mergeBundle(
            bundle([row("lf1", "v1", modified: 100)]))
        XCTAssertEqual(summary.conflicted, 0)
        XCTAssertEqual(summary.updated, 0)
        XCTAssertEqual(try store.note(id: "lf1")?.content, "v2 local")
        XCTAssertFalse((try store.notes(folder: .inbox)).contains {
            $0.content.contains("(conflict ")
        })
    }

    func testTrueDivergenceStillConflicts() throws {
        let store = try tempStore()
        try seed(store, "dv1", "v1", modified: 100)   // base = 100
        try store.commitKeystroke(noteID: "dv1", content: "local edit",
                                  at: 200)
        // Both sides moved past base -> real conflict, loser copied aside.
        let summary = try store.mergeBundle(
            bundle([row("dv1", "peer edit", modified: 150)]))
        XCTAssertEqual(summary.conflicted, 1)
        XCTAssertEqual(try store.note(id: "dv1")?.content, "local edit")
        XCTAssertTrue((try store.notes(folder: .inbox)).contains {
            $0.content.contains("peer edit")
                && $0.content.contains("(conflict ")
        })
    }

    func testPeerConflictCopyDoesNotDuplicateLocalCopy() throws {
        let store = try tempStore()
        try seed(store, "dv2", "v1", modified: 100)
        try store.commitKeystroke(noteID: "dv2", content: "local edit",
                                  at: 200)
        // The service already preserved our loser in its answer. Applying
        // that answer must not mint a second copy of the same content.
        let peerCopy = row(
            "peer-copy",
            "local edit (conflict 2026-12-04 18:42:00)\n\nlocal edit",
            modified: 200)
        let summary = try store.mergeBundle(bundle([
            peerCopy, row("dv2", "peer edit", modified: 300)]))
        XCTAssertEqual(summary.conflicted, 1)
        XCTAssertEqual(try store.note(id: "dv2")?.content, "peer edit")
        let copies = try store.notes(folder: .inbox).filter {
            $0.content.contains("(conflict ")
                && $0.content.contains("local edit")
        }
        XCTAssertEqual(copies.map { $0.id }, ["peer-copy"])
    }

    func testDroppedRemoteCopyDoesNotSuppressLocalCopy() throws {
        let store = try tempStore()
        try seed(store, "dv3", "v1", modified: 100)
        try store.commitKeystroke(noteID: "dv3", content: "local edit",
                                  at: 200)
        // A local note already sits ahead of base under the remote copy's
        // id, so the copy row stale-drops: its payload never lands, and it
        // must NOT suppress the copy this merge owes the loser.
        try seed(store, "peer-copy", "our own note", modified: 50)
        try store.commitKeystroke(noteID: "peer-copy",
                                  content: "our own note v2", at: 60)
        let staleCopy = row(
            "peer-copy",
            "local edit (conflict 2026-12-04 18:42:00)\n\nlocal edit",
            modified: 50)
        let summary = try store.mergeBundle(bundle([
            staleCopy, row("dv3", "peer edit", modified: 300)]))
        XCTAssertEqual(summary.conflicted, 1)
        XCTAssertEqual(try store.note(id: "dv3")?.content, "peer edit")
        XCTAssertEqual(try store.note(id: "peer-copy")?.content,
                       "our own note v2")
        let copies = try store.notes(folder: .inbox).filter {
            $0.content.contains("(conflict ")
                && $0.content.contains("local edit")
        }
        XCTAssertEqual(copies.count, 1,
                       "a remote copy that did not survive the merge must not "
                       + "suppress the local conflict copy")
    }

    func testAppliedRowsLandInFTS() throws {
        let store = try tempStore()
        _ = try store.mergeBundle(bundle([
            row("ft1", "a pulled zanzibar note", modified: 300)]))
        // The merge reindexes applied rows after commit: the pulled note
        // is searchable without a local retype.
        XCTAssertEqual(
            try store.scalar(
                "SELECT COUNT(*) FROM fts WHERE note_id='ft1'"), "1")
        XCTAssertTrue(try store.search("zanzibar").contains {
            $0.id == "ft1"
        })
    }

    func testSummaryAppliedListsMergedRows() throws {
        let store = try tempStore()
        let summary = try store.mergeBundle(bundle([
            row("ap1", "applied one", modified: 10)]))
        XCTAssertEqual(summary.applied.map { $0.id }, ["ap1"])
        XCTAssertEqual(summary.applied.first?.content, "applied one")
        XCTAssertEqual(summary.applied.first?.modified, 10)
    }
}

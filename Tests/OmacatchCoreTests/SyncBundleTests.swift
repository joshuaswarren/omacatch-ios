import XCTest
@testable import OmacatchCore

final class SyncBundleTests: XCTestCase {
    private func tempStore() throws -> NoteStore {
        return try NoteStore(path: NSTemporaryDirectory() + "omacatch-sync-"
            + UUID().uuidString + "/s.sqlite")
    }

    func testExportShape() throws {
        let store = try tempStore()
        try store.createNote(id: "e1")
        try store.commitKeystroke(noteID: "e1", content: "bundle me")
        try store.addTag("core", to: "e1")
        try store.saveWorkspace(name: "ws1",
                                filter: WorkspaceFilter(folder: 0))
        let bundle = try SyncBundle.export(store)
        XCTAssertEqual(bundle["format"] as? String, "omacatch-sync/1")
        let notes = bundle["notes"] as? [[String: Any]] ?? []
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes.first?["id"] as? String, "e1")
        XCTAssertEqual((bundle["tags"] as? [[String: Any]])?.first?["name"] as? String, "core")
        XCTAssertEqual((bundle["note_tags"] as? [[String: Any]])?.first?["tag_name"] as? String, "core")
        XCTAssertEqual((bundle["workspaces"] as? [[String: Any]])?.count, 1)
    }

    func testAtomicFileWrite() throws {
        let store = try tempStore()
        let bundle = try SyncBundle.export(store)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("omacatch-atomic-" + UUID().uuidString)
        let target = dir.appendingPathComponent("omacatch-sync.json")
        try SyncBundle.writeBundleFile(bundle, to: target)
        let loaded = try XCTUnwrap(SyncBundle.loadBundleFile(at: target))
        XCTAssertEqual(loaded["format"] as? String, "omacatch-sync/1")
        // No tmp residue.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: target.appendingPathExtension("tmp").path))
    }

    func testMergeCreatesMissingNotes() throws {
        let local = try tempStore()
        let remote: [String: Any] = [
            "format": "omacatch-sync/1",
            "notes": [["id": "r1", "content": "from desktop", "folder": 0,
                       "flagged": 0, "flag_type": 0,
                       "created": 100.0, "modified": 200.0, "accessed": 200.0]],
            "tags": [], "note_tags": [], "workspaces": [],
        ]
        let summary = try SyncBundle.merge(remote, into: local)
        XCTAssertEqual(summary.created, 1)
        XCTAssertEqual(try local.note(id: "r1")?.content, "from desktop")
    }

    func testLWWRemoteNewerWinsWithConflictCopy() throws {
        let local = try tempStore()
        try local.createNote(id: "d1")
        try local.commitKeystroke(noteID: "d1", content: "local older",
                                  at: 100)
        let remote: [String: Any] = [
            "format": "omacatch-sync/1",
            "notes": [["id": "d1", "content": "remote newer", "folder": 0,
                       "flagged": 0, "flag_type": 0,
                       "created": 50.0, "modified": 300.0, "accessed": 300.0]],
            "tags": [], "note_tags": [], "workspaces": [],
        ]
        let now = Date(timeIntervalSince1970: 400)
        let summary = try SyncBundle.merge(remote, into: local, now: now)
        XCTAssertEqual(summary.conflicted, 1)
        XCTAssertEqual(summary.updated, 1)
        XCTAssertEqual(try local.note(id: "d1")?.content, "remote newer")
        // The loser's keystrokes survive as a findable conflict copy.
        let inbox = try local.notes(folder: .inbox)
        XCTAssertTrue(inbox.contains { $0.content.contains("local older")
            && $0.content.contains("(conflict 1970-01-01 00:06:40)") == false })
        XCTAssertTrue(inbox.contains {
            $0.content.contains("(conflict ") && $0.content.contains("local older")
        })
    }

    func testLWWLocalNewerKeepsLocalWithConflictCopy() throws {
        let local = try tempStore()
        try local.createNote(id: "d2")
        try local.commitKeystroke(noteID: "d2", content: "local newer",
                                  at: 300)
        let remote: [String: Any] = [
            "format": "omacatch-sync/1",
            "notes": [["id": "d2", "content": "remote older", "folder": 0,
                       "flagged": 0, "flag_type": 0,
                       "created": 50.0, "modified": 100.0, "accessed": 100.0]],
            "tags": [], "note_tags": [], "workspaces": [],
        ]
        let summary = try SyncBundle.merge(remote, into: local, now: Date())
        XCTAssertEqual(summary.updated, 0)
        XCTAssertEqual(summary.conflicted, 1)
        XCTAssertEqual(try local.note(id: "d2")?.content, "local newer")
        XCTAssertTrue((try local.notes(folder: .inbox)).contains {
            $0.content.contains("remote older")
        })
    }

    func testIdenticalContentIsNoop() throws {
        let local = try tempStore()
        try local.createNote(id: "s1")
        try local.commitKeystroke(noteID: "s1", content: "same", at: 100)
        let remote: [String: Any] = [
            "format": "omacatch-sync/1",
            "notes": [["id": "s1", "content": "same", "folder": 0,
                       "flagged": 0, "flag_type": 0,
                       "created": 100.0, "modified": 100.0, "accessed": 100.0]],
            "tags": [], "note_tags": [], "workspaces": [],
        ]
        let summary = try SyncBundle.merge(remote, into: local)
        XCTAssertEqual(summary.created, 0)
        XCTAssertEqual(summary.conflicted, 0)
        XCTAssertEqual(summary.updated, 0)
    }

    /// The sabotage test: a poisoned remote row blows up mid-merge; the
    /// whole transaction rolls back, so the store carries no partial merge
    /// and no moved watermarks.
    func testSabotagedMergeRollsBackEverything() throws {
        let local = try tempStore()
        try local.createNote(id: "keep")
        try local.commitKeystroke(noteID: "keep", content: "untouched")
        let remote: [String: Any] = [
            "format": "omacatch-sync/1",
            "notes": [
                ["id": "good1", "content": "valid insert", "folder": 0,
                 "flagged": 0, "flag_type": 0,
                 "created": 1.0, "modified": 2.0, "accessed": 2.0],
                // Poison: folder is a string where an integer must go —
                // the bind throws, aborting the merge mid-transaction.
                ["id": "poison", "content": "x", "folder": "not-an-int",
                 "flagged": 0, "flag_type": 0,
                 "created": 1.0, "modified": 2.0, "accessed": 2.0],
            ],
            "tags": [], "note_tags": [], "workspaces": [],
        ]
        XCTAssertThrowsError(try SyncBundle.merge(remote, into: local))
        XCTAssertNotNil(try local.note(id: "keep"))
        XCTAssertNil(try local.note(id: "good1"), "the earlier insert rolled back")
        XCTAssertNil(try local.note(id: "poison"))
    }

    func testTagsAndWorkspacesUnionMergeByName() throws {
        let local = try tempStore()
        try local.createNote(id: "u1")
        try local.commitKeystroke(noteID: "u1", content: "linked note")
        try local.addTag("local-tag", to: "u1")
        try local.saveWorkspace(name: "shared",
                                filter: WorkspaceFilter(folder: 0))
        let remote: [String: Any] = [
            "format": "omacatch-sync/1",
            "notes": [["id": "u1", "content": "linked note", "folder": 0,
                       "flagged": 0, "flag_type": 0,
                       "created": 1.0, "modified": 1.0, "accessed": 1.0]],
            "tags": [["id": "remote-tag-id", "name": "remote-tag"]],
            "note_tags": [["note_id": "u1", "tag_name": "remote-tag"]],
            "workspaces": [["id": "ws-remote", "name": "shared",
                            "spec": "{\"folder\": 1}"]],
        ]
        _ = try SyncBundle.merge(remote, into: local)
        // Union by name: the local tag survives, the remote tag joins, and
        // both now sit on the note.
        let tags = try local.tags(of: "u1")
        XCTAssertEqual(Set(tags), ["local-tag", "remote-tag"])
        // The workspace keeps its local spec (union by name, no overwrite).
        // Compare decoded values: JSON key order is an encoder detail.
        let wss = try local.workspaces()
        XCTAssertEqual(wss.count, 1)
        XCTAssertEqual(wss.first?.name, "shared")
        let spec = try XCTUnwrap(local.workspaceFilter(wss[0]))
        XCTAssertEqual(spec, WorkspaceFilter(folder: 0, sort: "modified"))
    }

    func testSymmetryDoubleMergeIsStable() throws {
        let local = try tempStore()
        let remoteStore = try tempStore()
        try remoteStore.createNote(id: "sym")
        try remoteStore.commitKeystroke(noteID: "sym", content: "symmetric",
                                        at: 100)
        let bundle = try SyncBundle.export(remoteStore)
        let first = try SyncBundle.merge(bundle, into: local)
        XCTAssertEqual(first.created, 1)
        // The bundle is pure JSON round-tripped through the file path the
        // desktop syncs over - the second merge must accept it identically.
        let data = try JSONSerialization.data(
            withJSONObject: bundle, options: [.sortedKeys])
        let reread = try JSONSerialization.jsonObject(with: data)
            as! [String: Any]
        let second = try SyncBundle.merge(reread, into: local)
        XCTAssertEqual(second.created, 0)
        XCTAssertEqual(second.updated, 0)
        XCTAssertEqual(second.conflicted, 0)
    }
}

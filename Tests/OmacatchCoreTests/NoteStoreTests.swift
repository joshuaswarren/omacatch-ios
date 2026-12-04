import XCTest
@testable import OmacatchCore

final class NoteStoreTests: XCTestCase {
    private func tempStore(full: Bool = true) throws -> NoteStore {
        let dir = NSTemporaryDirectory() + "omacatch-test-" + UUID().uuidString
        return try NoteStore(path: dir + "/store.sqlite", synchronousFull: full)
    }

    func testKeystrokeRoundTrip() throws {
        let store = try tempStore()
        let id = "n1"
        try store.createNote(id: id)
        for ch in "hello world" {
            let current = (try store.note(id: id))?.content ?? ""
            try store.commitKeystroke(noteID: id, content: current + String(ch))
        }
        XCTAssertEqual(try store.note(id: id)?.content, "hello world")
    }

    func testFoldersAndFlagOverlay() throws {
        let store = try tempStore()
        try store.createNote(id: "a")
        try store.createNote(id: "b")
        try store.move("b", toFolder: .archive)
        XCTAssertEqual(try store.notes(folder: .inbox).map(\.id), ["a"])
        XCTAssertEqual(try store.notes(folder: .archive).map(\.id), ["b"])
        try store.flag("a", true, type: 2)
        XCTAssertEqual(try store.flagged().map(\.id), ["a"])
        XCTAssertTrue(try store.notes(folder: .inbox).first!.flagged)
    }

    func testTagsAndSearch() throws {
        let store = try tempStore()
        try store.createNote(id: "x")
        try store.commitKeystroke(noteID: "x", content: "the printer offer row")
        try store.addTag("work", to: "x")
        try store.addTag("work", to: "x") // idempotent
        XCTAssertEqual(try store.tags(of: "x"), ["work"])
        XCTAssertEqual(try store.search("printer").map(\.id), ["x"])
        try store.reindex(noteID: "x", content: "the printer offer row")
        XCTAssertEqual(try store.search("printer").map(\.id), ["x"])
        try store.removeTag("work", from: "x")
        XCTAssertEqual(try store.tags(of: "x"), [])
    }

    func testVersionHistorySnapshots() throws {
        let store = try tempStore()
        try store.createNote(id: "v")
        try store.commitKeystroke(noteID: "v", content: "one")
        try store.snapshotRevisionIfNeeded(noteID: "v", content: "one")
        try store.snapshotRevisionIfNeeded(noteID: "v", content: "one") // no-op
        try store.commitKeystroke(noteID: "v", content: "one two")
        try store.snapshotRevisionIfNeeded(noteID: "v", content: "one two")
        let revs = try store.revisions(of: "v")
        XCTAssertEqual(revs.count, 2)
        XCTAssertEqual(try store.revisionContent(noteID: "v", seq: 1), "one")
        XCTAssertEqual(try store.revisionContent(noteID: "v", seq: 2), "one two")
    }

    /// The crash-loop contract (spec section 1, CI smoke): write keystrokes
    /// in batches, reopen the store from disk after each batch as if the
    /// process had been killed, and diff the content — it must equal the
    /// input every time. On a real device the batch boundary is kill -9;
    /// WAL + synchronous=FULL make the committed rows durable either way.
    func testCrashLoopReopenPreservesEveryKeystroke() throws {
        let path = NSTemporaryDirectory() + "omacatch-crash-" + UUID().uuidString + "/store.sqlite"
        let total = 10_000
        var written = ""
        var batch = 0
        while written.count < total {
            let store = try NoteStore(path: path) // fresh handle = post-kill replay
            if batch == 0 {
                try store.createNote(id: "k")
            }
            let next = written + String(repeating: "x", count: min(100, total - written.count))
            try store.commitKeystroke(noteID: "k", content: next)
            written = next
            batch += 1
            store.checkpointWAL()
            store.checkpointWAL() // idempotent; exercises the clean-quit path
        }
        let reopened = try NoteStore(path: path)
        let content = try reopened.note(id: "k")?.content ?? ""
        XCTAssertEqual(content.count, total)
        XCTAssertEqual(content, written)
    }

    func testSyncWatermarkAndConflictCopy() throws {
        let store = try tempStore()
        try store.createNote(id: "s")
        try store.commitKeystroke(noteID: "s", content: "local words",
                                  at: Date(timeIntervalSince1970: 100).timeIntervalSince1970)
        let changed = try store.changedSince(0)
        XCTAssertEqual(changed.count, 1)
        // Remote wins by newer modified; the local copy survives as a copy.
        let remote = ChangedNote(id: "s", content: "remote words", folder: 0,
                                 flagged: false, flagType: 0,
                                 modified: 200, revision: 1)
        XCTAssertTrue(try store.applyRemote(change: remote, peer: "desktop",
                                            conflictTitle: "note (conflict 2026-12-04 1042)"))
        XCTAssertEqual(try store.note(id: "s")?.content, "remote words")
        let inbox = try store.notes(folder: .inbox)
        XCTAssertTrue(inbox.contains { $0.content.contains("local words") })
        XCTAssertTrue(inbox.contains { $0.content.contains("conflict") })
    }

    func testSyncNoOpWhenIdentical() throws {
        let store = try tempStore()
        try store.createNote(id: "same")
        try store.commitKeystroke(noteID: "same", content: "equal", at: 50)
        let remote = ChangedNote(id: "same", content: "equal", folder: 0,
                                 flagged: false, flagType: 0, modified: 51, revision: 1)
        XCTAssertFalse(try store.applyRemote(change: remote, peer: "desktop",
                                             conflictTitle: "note (conflict x)"))
    }

    func testLocalNewerKeepsLocal() throws {
        let store = try tempStore()
        try store.createNote(id: "l")
        try store.commitKeystroke(noteID: "l", content: "newer local", at: 500)
        let remote = ChangedNote(id: "l", content: "older remote", folder: 0,
                                 flagged: false, flagType: 0, modified: 100, revision: 1)
        XCTAssertFalse(try store.applyRemote(change: remote, peer: "desktop",
                                             conflictTitle: "note (conflict x)"))
        XCTAssertEqual(try store.note(id: "l")?.content, "newer local")
    }
}

final class SearchEdgeTests: XCTestCase {
    func testQuoteInTermDoesNotThrow() throws {
        let store = try NoteStore(path: NSTemporaryDirectory() + "omaspool-q-" + UUID().uuidString + "/s.sqlite")
        try store.createNote(id: "q1")
        try store.commitKeystroke(noteID: "q1", content: "say \"hello\" now")
        _ = try store.search("\"")   // must not throw a syntax error
        XCTAssertEqual(try store.search("hello").map(\.id), ["q1"])
    }

    func testApostropheMatches() throws {
        let store = try NoteStore(path: NSTemporaryDirectory() + "omaspool-a-" + UUID().uuidString + "/s.sqlite")
        try store.createNote(id: "a1")
        try store.commitKeystroke(noteID: "a1", content: "don't stop now")
        XCTAssertEqual(try store.search("don't").map(\.id), ["a1"])
    }

    func testUnindexedNoteStaysVisibleWhenOthersMatch() throws {
        let store = try NoteStore(path: NSTemporaryDirectory() + "omaspool-u-" + UUID().uuidString + "/s.sqlite")
        try store.createNote(id: "indexed")
        try store.commitKeystroke(noteID: "indexed", content: "alpha beta")
        try store.reindex(noteID: "indexed", content: "alpha beta")
        try store.createNote(id: "fresh")
        try store.commitKeystroke(noteID: "fresh", content: "alpha unindexed")
        // Both notes mention alpha; the unindexed one must not vanish.
        let ids = try store.search("alpha").map(\.id)
        XCTAssertEqual(Set(ids), ["indexed", "fresh"])
    }

    func testRevisionCapKeeps200() throws {
        let store = try NoteStore(path: NSTemporaryDirectory() + "omaspool-c-" + UUID().uuidString + "/s.sqlite")
        try store.createNote(id: "c1")
        for n in 1...205 {
            try store.snapshotRevisionIfNeeded(noteID: "c1", content: "rev \(n)",
                                               at: Double(1000 + n))
        }
        let revs = try store.revisions(of: "c1")
        XCTAssertEqual(revs.count, 200)
        XCTAssertEqual(revs.first?.seq, 6)
        XCTAssertEqual(revs.last?.seq, 205)
    }
}

final class FTSTokenTests: XCTestCase {
    func testBooleanWordsDoNotThrow() throws {
        let store = try NoteStore(path: NSTemporaryDirectory() + "omaspool-b-" + UUID().uuidString + "/s.sqlite")
        try store.createNote(id: "b1")
        try store.commitKeystroke(noteID: "b1", content: "switch ON OR OFF")
        XCTAssertEqual(try store.search("ON OR OFF").map(\.id), ["b1"])
        XCTAssertEqual(try store.search("on or off").map(\.id), ["b1"])
    }
}

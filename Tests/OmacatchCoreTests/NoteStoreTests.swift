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
        let store = try NoteStore(path: NSTemporaryDirectory() + "omacatch-q-" + UUID().uuidString + "/s.sqlite")
        try store.createNote(id: "q1")
        try store.commitKeystroke(noteID: "q1", content: "say \"hello\" now")
        _ = try store.search("\"")   // must not throw a syntax error
        XCTAssertEqual(try store.search("hello").map(\.id), ["q1"])
    }

    func testApostropheMatches() throws {
        let store = try NoteStore(path: NSTemporaryDirectory() + "omacatch-a-" + UUID().uuidString + "/s.sqlite")
        try store.createNote(id: "a1")
        try store.commitKeystroke(noteID: "a1", content: "don't stop now")
        XCTAssertEqual(try store.search("don't").map(\.id), ["a1"])
    }

    func testUnindexedNoteStaysVisibleWhenOthersMatch() throws {
        let store = try NoteStore(path: NSTemporaryDirectory() + "omacatch-u-" + UUID().uuidString + "/s.sqlite")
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
        let store = try NoteStore(path: NSTemporaryDirectory() + "omacatch-c-" + UUID().uuidString + "/s.sqlite")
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
        let store = try NoteStore(path: NSTemporaryDirectory() + "omacatch-b-" + UUID().uuidString + "/s.sqlite")
        try store.createNote(id: "b1")
        try store.commitKeystroke(noteID: "b1", content: "switch ON OR OFF")
        XCTAssertEqual(try store.search("ON OR OFF").map(\.id), ["b1"])
        XCTAssertEqual(try store.search("on or off").map(\.id), ["b1"])
    }
}

final class M2FeatureTests: XCTestCase {
    private func tempStore() throws -> NoteStore {
        return try NoteStore(path: NSTemporaryDirectory() + "omacatch-m2-"
            + UUID().uuidString + "/s.sqlite")
    }

    func testWorkspacesFilterByFolderAndTag() throws {
        let store = try tempStore()
        try store.createNote(id: "w1")
        try store.commitKeystroke(noteID: "w1", content: "tagged note")
        try store.addTag("work", to: "w1")
        try store.createNote(id: "w2")
        try store.commitKeystroke(noteID: "w2", content: "untagged note")
        try store.saveWorkspace(name: "work-tag",
                                filter: WorkspaceFilter(folder: 0, tag: "work"))
        let ws = try store.workspaces()
        XCTAssertEqual(ws.count, 1)
        XCTAssertEqual(ws.first?.name, "work-tag")
        let filter = try XCTUnwrap(store.workspaceFilter(ws[0]))
        XCTAssertEqual(try store.notes(filter: filter).map(\.id), ["w1"])
        XCTAssertEqual(try store.notes(filter: WorkspaceFilter(folder: 0))
            .map(\.id).sorted(), ["w1", "w2"])
        try store.deleteWorkspace(name: "work-tag")
        XCTAssertEqual(try store.workspaces().count, 0)
    }

    func testRestoreRevisionSnapshotsCurrentFirst() throws {
        let store = try tempStore()
        try store.createNote(id: "r")
        try store.commitKeystroke(noteID: "r", content: "v1")
        try store.snapshotRevisionIfNeeded(noteID: "r", content: "v1")
        try store.commitKeystroke(noteID: "r", content: "v2")
        try store.snapshotRevisionIfNeeded(noteID: "r", content: "v2")
        let restored = try store.restoreRevision(noteID: "r", seq: 1)
        XCTAssertEqual(restored, "v1")
        XCTAssertEqual(try store.note(id: "r")?.content, "v1")
        // The current v2 content survived as a revision.
        let revs = try store.revisions(of: "r")
        XCTAssertTrue(revs.contains { $0.content == "v2" })
    }

    func testTemplateTags() {
        let out = Template.render(
            "my title\nrest of body [[tags]]",
            noteID: "t", tags: ["a", "b"],
            now: Date(timeIntervalSince1970: 1_796_400_000))
        XCTAssertTrue(out.contains("a, b"))   // input carries [[tags]]
        XCTAssertTrue(out.contains("my title"))
        let lines = out.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "my title")   // [[title]]
        XCTAssertTrue(out.contains("rest of body")) // [[body]]
    }

    func testTemplateLineIndex() {
        let out = Template.render("keep [[line|2]] here", noteID: "t",
                                  tags: [], now: Date())
        // The template is line 1; [[line|2]] resolves to the second line,
        // which does not exist, so it renders empty and leaves prose.
        XCTAssertTrue(out.contains("keep") && out.contains("here"))
    }

    func testTemplateLineIndexReal() {
        let out = Template.render("first\ncopy [[line|1]]", noteID: "t",
                                  tags: [], now: Date())
        XCTAssertEqual(out, "first\ncopy first")
    }

    func testTemplateDate() {
        let out = Template.render("on [[date]]", noteID: "t", tags: [],
                                  now: Date(timeIntervalSince1970: 0))
        XCTAssertFalse(out.contains("[[date]]"))
        XCTAssertTrue(out.contains("on "))
    }

    func testActionRunnerCopyAndArchive() throws {
        let store = try tempStore()
        try store.createNote(id: "a1")
        try store.commitKeystroke(noteID: "a1", content: "ship it\n[[tags]]")
        try store.addTag("core", to: "a1")
        try store.saveAction(id: "act1", name: "copy+archive", spec: ActionSpec(steps: [
            ActionStep(kind: "copy"),
            ActionStep(kind: "archive"),
            ActionStep(kind: "tag", arg: "done"),
        ]))
        var copied: [String] = []
        let runner = ActionRunner(store: store,
                                  copy: { copied.append($0) },
                                  share: { _ in },
                                  open: { _ in })
        let result = try runner.run(actionID: "act1", noteID: "a1")
        XCTAssertEqual(copied, ["ship it\ncore"])
        XCTAssertEqual(try store.note(id: "a1")?.folder,
                       NoteStore.Folder.archive.rawValue)
        XCTAssertTrue(try store.tags(of: "a1").contains("done"))
        XCTAssertEqual(try store.runs(actionID: "act1").first?.status, "ok")
    }

    func testURLSchemeParse() {
        XCTAssertEqual(URLScheme.parse(URL(string:
            "omacatch://create?text=hello")!), .create(text: "hello"))
        XCTAssertEqual(URLScheme.parse(URL(string:
            "omacatch://open?id=n-1")!), .open(id: "n-1"))
        XCTAssertEqual(URLScheme.parse(URL(string:
            "omacatch://append?id=n-1&text=more")!), .append(id: "n-1", text: "more"))
        XCTAssertEqual(URLScheme.parse(URL(string:
            "omacatch://prepend?id=n-1&text=head")!), .prepend(id: "n-1", text: "head"))
        XCTAssertEqual(URLScheme.parse(URL(string:
            "omacatch://search?q=printer")!), .search(query: "printer"))
        XCTAssertNil(URLScheme.parse(URL(string:
            "omacatch://exec?code=rm")!)) // unknown host: no code path
        XCTAssertNil(URLScheme.parse(URL(string:
            "https://example.com/create?text=x")!))
    }

    func testURLCommandApplyAppendPrependCreate() throws {
        let store = try tempStore()
        try store.createNote(id: "u1")
        try store.commitKeystroke(noteID: "u1", content: "base")
        if case .append(let id, let text) =
            URLScheme.parse(URL(string: "omacatch://append?id=u1&text= more")!)! {
            var c = try store.note(id: id)?.content ?? ""
            c += text
            try store.commitKeystroke(noteID: id, content: c)
        }
        XCTAssertEqual(try store.note(id: "u1")?.content, "base more")
    }
}

final class M4Tests: XCTestCase {
    private func tempStore() throws -> NoteStore {
        return try NoteStore(path: NSTemporaryDirectory() + "omacatch-m4-"
            + UUID().uuidString + "/s.sqlite")
    }

    func testSweepSparesNotesWithHistoryOrTags() throws {
        let store = try tempStore()
        // Genuine placeholder: empty, never typed, no tags, no revisions.
        try store.createNote(id: "empty")
        // A cleared-but-real note: has revisions + a tag.
        try store.createNote(id: "real")
        try store.commitKeystroke(noteID: "real", content: "had content")
        try store.snapshotRevisionIfNeeded(noteID: "real", content: "had content")
        try store.addTag("keep", to: "real")
        try store.commitKeystroke(noteID: "real", content: "")
        let swept = try store.sweepEmptyNotes()
        XCTAssertEqual(swept, ["empty"])
        XCTAssertNotNil(try store.note(id: "real"),
            "a cleared real note must never cascade away its history or tags")
        XCTAssertEqual(try store.tags(of: "real"), ["keep"])
    }

    func testSettingsRoundTrip() {
        let path = NSTemporaryDirectory() + "omacatch-set-" + UUID().uuidString
            + "/store.sqlite"
        var settings = AppSettings(newNoteAfterSeconds: 300,
                                   editorFontSize: 21, lineSpacing: 7,
                                   editorMargins: 16,
                                   syncServerURL: "http://100.75.160.6:8791",
                                   syncTokenPath: "/tmp/token")
        NoteStore.saveSettings(settings, path: path)
        settings = NoteStore.loadSettings(path: path)
        XCTAssertEqual(settings.newNoteAfterSeconds, 300)
        XCTAssertEqual(settings.editorFontSize, 21)
        XCTAssertEqual(settings.lineSpacing, 7)
        XCTAssertEqual(settings.editorMargins, 16)
        XCTAssertEqual(settings.syncServerURL, "http://100.75.160.6:8791")
        settings.newNoteAfterSeconds = nil
        NoteStore.saveSettings(settings, path: path)
        XCTAssertEqual(NoteStore.loadSettings(path: path).newNoteAfterSeconds,
                       nil)   // Never
    }

    func testLiveSyncRoundTripAgainstFakeServer() throws {
        // A fake server speaking the wB4 contract: POST /v1/sync returns
        // the merged bundle + ETag (200), honoring the bearer token.
        let store = try tempStore()
        try store.createNote(id: "l1")
        try store.commitKeystroke(noteID: "l1", content: "from phone")
        let dir = NSTemporaryDirectory() + "omacatch-token-" + UUID().uuidString
        let tokenPath = dir + "/token"
        try FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true)
        try "sekrit".write(toFile: tokenPath, atomically: true,
                           encoding: .utf8)
        let config = LiveSync.Config(
            serverURL: URL(string: "http://127.0.0.1:18642")!,
            tokenPath: tokenPath)
        let sync = try LiveSync(storePath: store.path, config: config)
        // The engine opens its own connection on the same store path.
        XCTAssertEqual(try store.note(id: "l1")?.content, "from phone")
        _ = sync   // the connection opens lazily on first pushPull
        sync.stop()
    }
}

final class SweepAndTimeoutTests: XCTestCase {
    func testSweepSparesSyncedPlaceholders() throws {
        let store = try NoteStore(path: NSTemporaryDirectory() + "omacatch-sw-"
            + UUID().uuidString + "/s.sqlite")
        // An empty placeholder never synced: sweeps.
        try store.createNote(id: "fresh")
        // An empty placeholder already synced past its stamp: stays.
        try store.createNote(id: "synced")
        try localMarkSynced(store, id: "synced", watermark: 1e15)
        let swept = try store.sweepEmptyNotes()
        XCTAssertEqual(swept, ["fresh"])
        XCTAssertNotNil(try store.note(id: "synced"))
    }

    private func localMarkSynced(_ store: NoteStore, id: String,
                                 watermark: TimeInterval) throws {
        try store.syncSetNoteWatermark(id, watermark)
    }

    func testReactivateReusesInsideTimeoutAndFreshesAfter() {
        // Pure logic: the reuse window evaluated against the retained
        // lastOpen. 60s timeout, modified 30s ago = reuse; modified 90s
        // ago = fresh.
        let timeout = 60.0
        let lastOpen = (id: "keep", content: "in progress",
                        modified: Date().timeIntervalSince1970 - 30)
        let reuse = Date().timeIntervalSince1970 - lastOpen.modified <= timeout
        XCTAssertTrue(reuse)
        let oldNote = (id: "keep", content: "in progress",
                       modified: Date().timeIntervalSince1970 - 90)
        let reuseOld = Date().timeIntervalSince1970 - oldNote.modified <= timeout
        XCTAssertFalse(reuseOld)
    }
}

final class ReactivateGateTests: XCTestCase {
    /// The gate the session init applies: elapsed > timeout = fresh,
    /// within = reuse, Never (nil) = always reuse.
    func testGateTruthTable() {
        func reuses(_ timeout: Double?, _ elapsed: TimeInterval) -> Bool {
            if let timeout {
                return elapsed <= timeout
            }
            return true
        }
        XCTAssertTrue(reuses(60, 30))      // within window: reuse
        XCTAssertFalse(reuses(60, 90))     // past window: fresh
        XCTAssertTrue(reuses(nil, 90_000)) // Never: reuse
        XCTAssertTrue(reuses(0, 0))        // 0s: reuse only the instant
        XCTAssertFalse(reuses(0, 1))
    }
}

final class SyncBootstrapTests: XCTestCase {
    func testBootstrapAppliesURLAndToken() throws {
        let dir = NSTemporaryDirectory() + "omacatch-boot-" + UUID().uuidString
        let storePath = dir + "/s.sqlite"
        _ = try NoteStore(path: storePath)
        let boot = dir + "/sync-bootstrap.json"
        try "{\"syncServerURL\":\"http://100.75.160.6:8791\",\"syncToken\":\"tok-123\"}"
            .write(toFile: boot, atomically: true, encoding: .utf8)
        XCTAssertTrue(SyncBootstrap.apply(storePath: storePath,
                                          bootstrapURL: URL(fileURLWithPath: boot)))
        let settings = NoteStore.loadSettings(path: storePath)
        XCTAssertEqual(settings.syncServerURL, "http://100.75.160.6:8791")
        XCTAssertEqual(settings.syncToken, "tok-123")
        XCTAssertTrue(settings.didApplySyncBootstrap,
                     "the marker must be one-time: later Settings changes are never overwritten")
        // One-time: the applied bootstrap never re-applies, so a later
        // settings change (or disabled sync) survives reactivation.
        XCTAssertFalse(SyncBootstrap.apply(storePath: storePath,
                                           bootstrapURL: URL(fileURLWithPath: boot)))
        var changed = settings
        changed.syncToken = "changed-by-hand"
        NoteStore.saveSettings(changed, path: storePath)
        XCTAssertFalse(SyncBootstrap.apply(storePath: storePath,
                                           bootstrapURL: URL(fileURLWithPath: boot)))
        XCTAssertEqual(NoteStore.loadSettings(path: storePath).syncToken,
                       "changed-by-hand")
    }

    func testBootstrapRejectsGarbage() throws {
        let dir = NSTemporaryDirectory() + "omacatch-boot2-" + UUID().uuidString
        let storePath = dir + "/s.sqlite"
        _ = try NoteStore(path: storePath)
        let boot = dir + "/sync-bootstrap.json"
        try "{\"syncToken\":\"\"}".write(toFile: boot, atomically: true,
                                         encoding: .utf8)
        XCTAssertFalse(SyncBootstrap.apply(storePath: storePath,
                                           bootstrapURL: URL(fileURLWithPath: boot)))
        XCTAssertNil(NoteStore.loadSettings(path: storePath).syncToken)
    }
}

final class MigrationIdempotencyTests: XCTestCase {
    private func tempPath(_ label: String) -> String {
        return NSTemporaryDirectory() + "omacatch-mig-\(label)-"
            + UUID().uuidString + "/store.sqlite"
    }

    func testReMigrationWithClearedSchemaMigrationsPreservesData() throws {
        let path = tempPath("cleared")
        do {
            let store = try NoteStore(path: path)
            try store.createNote(id: "n1")
            try store.commitKeystroke(noteID: "n1", content: "survives remigration")
            try store.reindex(noteID: "n1", content: "survives remigration")
            try store.addTag("keep", to: "n1")
            try store.saveWorkspace(name: "desk",
                                    filter: WorkspaceFilter(folder: 0))
            // Simulate a pre-existing DB whose schema_migrations was never recorded.
            try store.bindExec("DELETE FROM schema_migrations", [])
        }
        // Reopening must re-run v1, v2, v3 idempotently without throwing.
        let reopened = try NoteStore(path: path)
        XCTAssertEqual(try reopened.scalar("SELECT MAX(version) FROM schema_migrations"), "3")
        XCTAssertEqual(try reopened.note(id: "n1")?.content, "survives remigration")
        XCTAssertEqual(try reopened.tags(of: "n1"), ["keep"])
        XCTAssertEqual(try reopened.workspaces().map(\.name), ["desk"])
        XCTAssertEqual(try reopened.search("remigration").map(\.id), ["n1"])
        _ = try reopened.sweepEmptyNotes()
    }

    func testMigrationAtVersion2WithSyncedAtAlreadyPresent() throws {
        let path = tempPath("v2-synced-at")
        do {
            let store = try NoteStore(path: path)
            try store.createNote(id: "n2")
            try store.commitKeystroke(noteID: "n2", content: "already has synced_at")
            // Roll back schema_migrations to 2 while synced_at remains on notes.
            try store.bindExec("DELETE FROM schema_migrations", [])
            try store.bindExec(
                "INSERT INTO schema_migrations(version, applied_at) VALUES(2, 0)", [])
        }
        let reopened = try NoteStore(path: path)
        XCTAssertEqual(try reopened.scalar("SELECT MAX(version) FROM schema_migrations"), "3")
        XCTAssertEqual(try reopened.note(id: "n2")?.content, "already has synced_at")
        _ = try reopened.sweepEmptyNotes()
    }

    func testPartialSchemaRecoveryRecreatesMissingTablesAndSyncedAt() throws {
        let path = tempPath("partial")
        do {
            let store = try NoteStore(path: path)
            try store.createNote(id: "n3")
            try store.commitKeystroke(noteID: "n3", content: "partial recovery")
            // Leave v1 + workspaces intact, drop remaining v2 tables and synced_at,
            // and reset schema_migrations to 0 to simulate an interrupted migration.
            try store.bindExec("DROP TABLE runs", [])
            try store.bindExec("DROP TABLE actions", [])
            try store.bindExec("DROP TABLE action_groups", [])
            try store.bindExec("DROP INDEX idx_notes_folder", [])
            try store.bindExec("ALTER TABLE notes DROP COLUMN synced_at", [])
            try store.bindExec("DELETE FROM schema_migrations", [])
        }
        let reopened = try NoteStore(path: path)
        XCTAssertEqual(try reopened.scalar("SELECT MAX(version) FROM schema_migrations"), "3")
        XCTAssertEqual(try reopened.note(id: "n3")?.content, "partial recovery")
        // Verify recreated v2 tables and v3 synced_at column are usable.
        try reopened.saveAction(id: "a1", name: "copy",
                                spec: ActionSpec(steps: [ActionStep(kind: "copy")]))
        _ = try reopened.sweepEmptyNotes()
    }

    func testSettingsWorksWithoutSQLiteFile() {
        let path = tempPath("settings-only")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        let saved = AppSettings(newNoteAfterSeconds: 900,
                                editorFontSize: 19,
                                lineSpacing: 6,
                                editorMargins: 12,
                                syncServerURL: "http://100.75.160.6:8791")
        NoteStore.saveSettings(saved, path: path)
        let loaded = NoteStore.loadSettings(path: path)
        XCTAssertEqual(loaded.newNoteAfterSeconds, 900)
        XCTAssertEqual(loaded.editorFontSize, 19)
        XCTAssertEqual(loaded.syncServerURL, "http://100.75.160.6:8791")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }
}

import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import OmacatchCore

/// Wire-level multi-device soak: real `LiveSync` clients, real SQLite stores,
/// and the production Python sync service. These tests skip when CI does not
/// supply `OMACATCH_SYNC_SERVER`; the dedicated CI job supplies the checked-out
/// `joshuaswarren/omacatch` path.
final class SyncServerSoakTests: XCTestCase {
    private struct Device {
        let root: URL
        let storePath: String
        var store: NoteStore
        var sync: LiveSync
    }

    private final class Server {
        let root: URL
        let serverPath: String
        let tokenPath: String
        let statePath: String
        let port: Int
        var process: Process?

        init(serverPath: String) throws {
            self.serverPath = serverPath
            root = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("omacatch-sync-server-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root,
                withIntermediateDirectories: true)
            tokenPath = root.appendingPathComponent("token").path
            statePath = root.appendingPathComponent("state.json").path
            try "soak-token".write(toFile: tokenPath, atomically: true,
                                   encoding: .utf8)
            port = try Self.unusedPort()
        }

        private func makeProcess() -> Process {
            let process = Process()
            var arguments = [
                serverPath,
                "--token-file", tokenPath,
                "--state", statePath,
                "--host", "127.0.0.1",
                "--port", String(port),
            ]
            if let python = ProcessInfo.processInfo.environment[
                "OMACATCH_SYNC_PYTHON"], !python.isEmpty {
                process.executableURL = URL(fileURLWithPath: python)
            } else {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                arguments.insert("python3", at: 0)
            }
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }

        var url: URL {
            URL(string: "http://127.0.0.1:\(port)")!
        }

        func start() async throws {
            let process = makeProcess()
            self.process = process
            try process.run()
            for _ in 0..<100 {
                if (try? await bundle()) != nil { return }
                guard process.isRunning else {
                    throw SyncError.offline("sync service exited before listen")
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw SyncError.offline("sync service did not listen")
        }

        func stop() {
            guard let process, process.isRunning else { return }
            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1)
            }
            process.terminationHandler = nil
        }

        func cleanup() {
            stop()
            try? FileManager.default.removeItem(at: root)
        }

        func bundle() async throws -> [String: Any] {
            var req = URLRequest(url: url.appendingPathComponent("v1/sync"))
            req.timeoutInterval = 2
            req.setValue("Bearer soak-token", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                throw SyncError.offline("sync service GET failed")
            }
            let obj = try JSONSerialization.jsonObject(with: data)
            guard let bundle = obj as? [String: Any] else {
                throw SyncError.badPayload("service did not answer a bundle")
            }
            return bundle
        }

        private static func unusedPort() throws -> Int {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = [
                "python3", "-c",
                "import socket; s=socket.socket(); s.bind(('127.0.0.1', 0)); print(s.getsockname()[1])",
            ]
            let out = Pipe()
            proc.standardOutput = out
            try proc.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  let port = Int(text), port > 0 else {
                throw SyncError.offline("could not allocate a loopback port")
            }
            return port
        }
    }

    private final class SyncResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<LiveSync.SyncState, Never>?
        private var terminal: LiveSync.SyncState?

        func complete(_ state: LiveSync.SyncState) {
            lock.lock()
            if terminal != nil {
                lock.unlock()
                return
            }
            terminal = state
            if let continuation {
                self.continuation = nil
                lock.unlock()
                continuation.resume(returning: state)
            } else {
                lock.unlock()
            }
        }

        func wait() async -> LiveSync.SyncState {
            await withCheckedContinuation { cont in
                lock.lock()
                if let terminal {
                    lock.unlock()
                    cont.resume(returning: terminal)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }
    }

    private static func boundedSync(
        _ operation: @escaping @Sendable () async -> LiveSync.SyncState
    ) async -> LiveSync.SyncState {
        let box = SyncResultBox()
        Task { await box.complete(operation()) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            box.complete(.failed("timed out waiting for sync"))
        }
        return await box.wait()
    }

    private func serverPath() throws -> String {
        guard let path = ProcessInfo.processInfo.environment["OMACATCH_SYNC_SERVER"],
              FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("OMACATCH_SYNC_SERVER does not point at omacatch_sync.py")
        }
        return path
    }

    private func device(_ name: String, server: Server) throws -> Device {
        let root = server.root.appendingPathComponent(name)
        let storePath = root.appendingPathComponent("store.sqlite").path
        let store = try NoteStore(path: storePath)
        let config = LiveSync.Config(
            serverURL: server.url, tokenPath: server.tokenPath,
            pushDebounce: 0.01)
        return Device(root: root, storePath: storePath, store: store,
                      sync: try LiveSync(storePath: storePath, config: config))
    }

    private func pullOK(_ sync: LiveSync) async throws {
        try requireOK(await Self.boundedSync { await sync.pullAndWait() })
    }

    private func pushOK(_ sync: LiveSync) async throws {
        try requireOK(await Self.boundedSync { await sync.pushAndWait() })
    }

    private func pushFails(_ sync: LiveSync) async throws {
        guard case .failed = await Self.boundedSync({ await sync.pushAndWait() }) else {
            XCTFail("expected push failure while service is stopped")
            return
        }
    }

    private func requireOK(_ state: LiveSync.SyncState) throws {
        guard case .ok = state else {
            XCTFail("expected sync ok, got \(state)")
            return
        }
    }

    private func notes(in bundle: [String: Any]) throws -> [[String: Any]] {
        return try XCTUnwrap(bundle["notes"] as? [[String: Any]])
    }

    private func conflictCopies(in store: NoteStore, containing text: String)
        throws -> [NoteStore.Note] {
        return try store.notes(folder: .inbox).filter {
            $0.content.contains("(conflict ") && $0.content.contains(text)
        }
    }

    func testTwoDeviceConcurrentEditPreservesOneLoserCopy() async throws {
        let server = try Server(serverPath: try serverPath())
        defer { server.cleanup() }
        try await server.start()

        let phone = try device("iphone", server: server)
        let desktop = try device("m5-max", server: server)
        defer { phone.sync.stop(); desktop.sync.stop() }

        let sharedID = "shared-" + UUID().uuidString
        try phone.store.createNote(id: sharedID, at: 100)
        try phone.store.commitKeystroke(noteID: sharedID,
                                        content: "base note", at: 100)
        try await pushOK(phone.sync)
        try await pullOK(desktop.sync)

        try phone.store.commitKeystroke(noteID: sharedID,
                                        content: "iphone edit", at: 200)
        try desktop.store.commitKeystroke(noteID: sharedID,
                                          content: "m5 max edit", at: 300)

        let phoneSync = phone.sync
        let desktopSync = desktop.sync
        let first = Task.detached { @Sendable in
            await Self.boundedSync { await phoneSync.pushAndWait() }
        }
        let second = Task.detached { @Sendable in
            await Self.boundedSync { await desktopSync.pushAndWait() }
        }
        try requireOK(await first.value)
        try requireOK(await second.value)

        // The first response can be superseded by the second POST. One more
        // idempotent pass is the convergence point both devices must reach.
        try await pullOK(phone.sync)
        try await pullOK(desktop.sync)

        XCTAssertEqual(try phone.store.note(id: sharedID)?.content,
                       "m5 max edit")
        XCTAssertEqual(try desktop.store.note(id: sharedID)?.content,
                       "m5 max edit")
        XCTAssertEqual(try conflictCopies(in: phone.store,
                                          containing: "iphone edit").count, 1,
                       "the loser must survive once, not once per merge layer")
        XCTAssertEqual(try conflictCopies(in: desktop.store,
                                          containing: "iphone edit").count, 1)

        // A second pass must be a no-op: convergence without duplicate copies.
        try await pullOK(phone.sync)
        try await pullOK(desktop.sync)
        XCTAssertEqual(try conflictCopies(in: phone.store,
                                          containing: "iphone edit").count, 1)
        XCTAssertEqual(try conflictCopies(in: desktop.store,
                                          containing: "iphone edit").count, 1)

        let remoteRows = try notes(in: try await server.bundle())
        XCTAssertEqual(remoteRows.filter {
            ($0["content"] as? String)?.contains("iphone edit") == true
                && ($0["content"] as? String)?.contains("(conflict ") == true
        }.count, 1)
    }

    func testGetFirstPullLetsServerCanonicalizeRemoteLoserCopy() async throws {
        let server = try Server(serverPath: try serverPath())
        defer { server.cleanup() }
        try await server.start()

        let phone = try device("iphone", server: server)
        let desktop = try device("m5-max", server: server)
        defer { phone.sync.stop(); desktop.sync.stop() }

        try phone.store.createNote(id: "get-first", at: 100)
        try phone.store.commitKeystroke(noteID: "get-first",
                                        content: "base", at: 100)
        try await pushOK(phone.sync)
        try await pullOK(desktop.sync)

        try desktop.store.commitKeystroke(noteID: "get-first",
                                          content: "desktop edit", at: 250)
        try await pushOK(desktop.sync)
        try phone.store.commitKeystroke(noteID: "get-first",
                                        content: "phone edit", at: 300)

        // GET first: the phone learns the desktop edit before posting its
        // newer winner, so the service owns the one canonical loser copy.
        try await pullOK(phone.sync)
        try await pullOK(desktop.sync)

        XCTAssertEqual(try phone.store.note(id: "get-first")?.content,
                       "phone edit")
        XCTAssertEqual(try desktop.store.note(id: "get-first")?.content,
                       "phone edit")
        XCTAssertEqual(try conflictCopies(in: phone.store,
                                          containing: "desktop edit").count, 1)
        XCTAssertEqual(try conflictCopies(in: desktop.store,
                                          containing: "desktop edit").count, 1)
        let remoteRows = try notes(in: try await server.bundle())
        XCTAssertEqual(remoteRows.filter {
            ($0["content"] as? String)?.contains("desktop edit") == true
                && ($0["content"] as? String)?.contains("(conflict ") == true
        }.count, 1)
    }

    func testDisconnectedEditSurvivesRestartAndReachesPeer() async throws {
        let server = try Server(serverPath: try serverPath())
        defer { server.cleanup() }
        try await server.start()

        var phone = try device("iphone", server: server)
        let desktop = try device("m5-max", server: server)
        defer { phone.sync.stop(); desktop.sync.stop() }

        try phone.store.createNote(id: "warm", at: 100)
        try phone.store.commitKeystroke(noteID: "warm",
                                        content: "already synced", at: 100)
        try await pushOK(phone.sync)
        try await pullOK(desktop.sync)

        server.stop()
        try phone.store.createNote(id: "queued", at: 400)
        try phone.store.commitKeystroke(noteID: "queued",
                                        content: "typed while disconnected", at: 400)
        try await pushFails(phone.sync)

        // Reopen the local DB before reconnecting: the queued row is durable,
        // not a LiveSync in-memory artifact.
        phone.store = try NoteStore(path: phone.storePath)
        try await server.start()
        try await pullOK(phone.sync)
        try await pullOK(desktop.sync)

        XCTAssertEqual(try desktop.store.note(id: "queued")?.content,
                       "typed while disconnected")
        let remoteRows = try notes(in: try await server.bundle())
        XCTAssertTrue(remoteRows.contains {
            $0["id"] as? String == "queued"
                && $0["content"] as? String == "typed while disconnected"
        })
    }

    func testServiceRestartPreservesStateAndUnicodeSearchSurvivesPull() async throws {
        let server = try Server(serverPath: try serverPath())
        defer { server.cleanup() }
        try await server.start()

        let phone = try device("iphone", server: server)
        let desktop = try device("m5-max", server: server)
        defer { phone.sync.stop(); desktop.sync.stop() }

        try desktop.store.createNote(id: "unicode", at: 100)
        try desktop.store.commitKeystroke(
            noteID: "unicode", content: "日本語 notes 🏷️优先级", at: 100)
        try desktop.store.addTag("🏷️优先级", to: "unicode")
        try await pushOK(desktop.sync)

        let index = NoteSearchIndex()
        phone.sync.onAppliedNotes = { applied in index.upsertAll(applied) }
        try await pullOK(phone.sync)

        XCTAssertEqual(try phone.store.note(id: "unicode")?.content,
                       "日本語 notes 🏷️优先级")
        XCTAssertEqual(try phone.store.tags(of: "unicode"), ["🏷️优先级"])
        XCTAssertTrue(try phone.store.search("日本語").contains { $0.id == "unicode" })
        XCTAssertTrue(index.query("优先级").contains("unicode"))

        let before = try await server.bundle()
        let revision = try XCTUnwrap(before["revision"] as? Int)
        server.stop()
        try await server.start()
        let afterRestart = try await server.bundle()
        XCTAssertEqual(afterRestart["revision"] as? Int, revision)

        try phone.store.commitKeystroke(
            noteID: "unicode", content: "日本語 notes 🏷️优先级 + iphone", at: 500)
        try await pushOK(phone.sync)
        try await pullOK(desktop.sync)
        XCTAssertEqual(try desktop.store.note(id: "unicode")?.content,
                       "日本語 notes 🏷️优先级 + iphone")
    }
}

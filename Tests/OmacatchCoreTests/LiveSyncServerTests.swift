import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import OmacatchCore

/// Integration: the LiveSync client against the REAL desktop server
/// implementation (python3 server/omacatch_sync.py spawned on loopback by
/// ci.yml). Skips unless OMACATCH_E2E_SERVER + OMACATCH_E2E_TOKEN_FILE
/// are set.
final class LiveSyncServerTests: XCTestCase {
    private func authorizedGet(_ url: URL, token: String) async throws -> String {
        var req = URLRequest(url: url)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw SyncError.http((resp as? HTTPURLResponse)?.statusCode ?? 0, "")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    func testFullRoundTripThroughRealServer() async throws {
        guard let env = ProcessInfo.processInfo.environment["OMACATCH_E2E_SERVER"],
              let url = URL(string: env) else {
            throw XCTSkip("no e2e server")
        }
        let tokenPath = try XCTUnwrap(
            ProcessInfo.processInfo.environment["OMACATCH_E2E_TOKEN_FILE"])
        let dir = NSTemporaryDirectory() + "omacatch-e2e-" + UUID().uuidString
        let store = try NoteStore(path: dir + "/s.sqlite")
        let config = LiveSync.Config(serverURL: url, tokenPath: tokenPath)
        let sync = try LiveSync(storePath: store.path, config: config)
        sync.onState = { print("SYNCAUDIT state:", $0) }
        let endpoint = config.serverURL.appendingPathComponent("v1/sync")

        // Push: the client's POST lands the note in the server bundle.
        try store.createNote(id: "phone-1")
        try store.commitKeystroke(noteID: "phone-1", content: "typed on iPhone")
        sync.schedulePush()
        var seen = false
        for _ in 0..<16 {
            try await Task.sleep(nanoseconds: 500_000_000)
            let bundle = try await authorizedGet(endpoint,
                                                 token: "e2e-test-token")
            if bundle.contains("typed on iPhone") { seen = true; break }
        }
        XCTAssertTrue(seen, "the pushed note never reached the server bundle")

        // Pull: the server's merged bundle comes back and adopts into the
        // store through the desktop-identical LWW path.
        try store.commitKeystroke(noteID: "phone-1", content: "edited locally")
        sync.schedulePush()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertEqual(try store.note(id: "phone-1")?.content, "edited locally",
                       "the local edit must survive the sync round trip")
    }
}

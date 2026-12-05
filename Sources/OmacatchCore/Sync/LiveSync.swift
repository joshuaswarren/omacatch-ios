import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Live tailnet sync against the wB4 server contract
/// (omacatch/server/omacatch_sync.py, branch feat/m4-live-tailnet-sync):
///   GET  /v1/sync  If-None-Match: ETag -> 304 or the merged bundle + ETag
///   POST /v1/sync  our bundle; the answer is the merged bundle + ETag
///   Auth: Authorization: Bearer <token> (token from a file path).
/// The client pushes (debounced 2s after the last save) and pulls
/// (periodic + foreground), merging with the desktop-identical LWW +
/// conflict copies. Local per-keystroke WAL commits NEVER wait on sync:
/// everything here runs detached, offline-safe by construction.
public final class LiveSync: @unchecked Sendable {
    public struct Config: Sendable {
        public var serverURL: URL
        /// A pasted token (from the settings SecureField)...
        public var token: String?
        /// ...or a token file path (tests/CLI). The inline token wins.
        public var tokenPath: String?
        public var pushDebounce: TimeInterval

        public init(serverURL: URL, token: String? = nil,
                    tokenPath: String? = nil,
                    pushDebounce: TimeInterval = 2.0) {
            self.serverURL = serverURL
            self.token = token
            self.tokenPath = tokenPath
            self.pushDebounce = pushDebounce
        }

        func bearer() throws -> String {
            if let token, !token.isEmpty {
                return token
            }
            guard let tokenPath else {
                throw SyncError.offline("no token configured")
            }
            return try String(contentsOfFile: tokenPath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    public enum SyncState: Equatable, Sendable {
        case idle
        case syncing
        case ok(Date)
        case failed(String)
    }

    /// The dedicated background connection: SyncBundle.merge holds BEGIN
    /// IMMEDIATE here, so the editor's per-keystroke commits on its own
    /// handle never contend (busy_timeout on both sides makes waits polite).
    private let conn: SyncConnection
    private let config: Config
    private let queue = DispatchQueue(label: "omacatch.livesync")
    private var pushTimer: DispatchWorkItem?
    private var pullTimer: DispatchSourceTimer?
    public private(set) var lastETag: String?
    public var onState: ((SyncState) -> Void)?
    /// The merge's applied rows (created, updated, conflict copies),
    /// reported off the merge lane so the in-memory index lands pulled
    /// edits without a store re-read.
    public var onAppliedNotes: (([AppliedNote]) -> Void)?

    public init(storePath: String, config: Config) throws {
        self.conn = try SyncConnection(path: storePath)
        self.config = config
    }

    public func start(periodic: TimeInterval = 30) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + periodic,
                       repeating: periodic)
        timer.setEventHandler { [weak self] in self?.pull() }
        timer.resume()
        pullTimer = timer
    }

    public func stop() {
        queue.sync {
            pullTimer?.cancel()
            pullTimer = nil
            pushTimer?.cancel()
            pushTimer = nil
        }
    }

    /// Called by the editor after every committed keystroke (via the
    /// coalescer path); debounces pushes to 2s after the last save.
    public func schedulePush() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pushTimer?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.pushPull() }
            self.pushTimer = item
            self.queue.asyncAfter(deadline: .now() + self.config.pushDebounce,
                                  execute: item)
        }
    }

    func pull() {
        Task { [weak self] in
            _ = await self?.pullAsync()
        }
    }

    func pullAndWait() async -> SyncState {
        await pullAsync()
    }

    func pushAndWait() async -> SyncState {
        await pushPullAsync()
    }

    /// Every state callback lands on the main queue (the badge publishes
    /// from there).
    private func notify(_ state: SyncState) {
        DispatchQueue.main.async { [weak self] in
            self?.onState?(state)
        }
    }

    private func pushPull() {
        Task { [weak self] in
            _ = await self?.pushPullAsync()
        }
    }

    private func pullAsync() async -> SyncState {
        notify(.syncing)
        do {
            var req = URLRequest(url: config.serverURL
                .appendingPathComponent("v1/sync"))
            req.setValue("Bearer " + (try config.bearer()),
                         forHTTPHeaderField: "Authorization")
            if let etag = lastETag {
                req.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw SyncError.offline("no response")
            }
            lastETag = (http.allHeaderFields["ETag"] as? String)
                ?? (http.value(forHTTPHeaderField: "Etag"))
            if http.statusCode == 304 {
                return await pushPullAsync()
            }
            guard http.statusCode == 200 else {
                let state = SyncState.failed("HTTP \(http.statusCode)")
                notify(state)
                return state
            }
            let summary = try applyMergedData(data, pushed: false)
            onAppliedNotes?(summary.applied)
            return await pushPullAsync()
        } catch let error as SyncError {
            let state = SyncState.failed(error.description)
            onState?(state)
            return state
        } catch {
            let state = SyncState.failed(error.localizedDescription)
            onState?(state)
            return state
        }
    }

    private func pushPullAsync() async -> SyncState {
        notify(.syncing)
        do {
            let bundle = try conn.exportBundle()
            var req = URLRequest(url: config.serverURL
                .appendingPathComponent("v1/sync"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer " + (try config.bearer()),
                         forHTTPHeaderField: "Authorization")
            if let etag = lastETag {
                req.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: bundle)
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw SyncError.offline("no response")
            }
            guard http.statusCode == 200 else {
                // Report once here; the catch arms below stay for the
                // thrown-path errors only.
                let state = SyncState.failed("HTTP \(http.statusCode)")
                notify(state)
                return state
            }
            lastETag = (http.allHeaderFields["ETag"] as? String)
                ?? (http.value(forHTTPHeaderField: "Etag"))
            let summary = try applyMergedData(data, pushed: true)
            onAppliedNotes?(summary.applied)
            let state = SyncState.ok(Date())
            notify(state)
            _ = (summary.created, summary.updated, summary.conflicted)
            return state
        } catch let error as SyncError {
            // 304 handling: URLSession throws nothing; the server answers
            // 200 with the merged bundle either way (POST contract).
            let state = SyncState.failed(error.description)
            onState?(state)
            return state
        } catch {
            let state = SyncState.failed(error.localizedDescription)
            onState?(state)
            return state
        }
    }

    private func applyMergedData(_ data: Data, pushed: Bool) throws
        -> MergeSummary {
        guard let merged = try? JSONSerialization.jsonObject(
            with: data) as? [String: Any] else {
            throw SyncError.badPayload("not a bundle")
        }
        let summary = try conn.merge(merged, now: Date())
        if pushed {
            // Stamp the pushed notes: they are now on the server, so a
            // local sweep of their empty placeholders cannot resurrect
            // from a re-push. The stamp is the note's own `modified` —
            // `synced_at` doubles as the `base` the next push sends, and a
            // wall-clock value would over-claim it past the server's real
            // stored version and mask a genuine conflict.
            try conn.exec(
                "UPDATE notes SET synced_at=modified WHERE synced_at IS NULL")
        }
        return summary
    }
}

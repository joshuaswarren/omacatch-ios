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
        public var tokenPath: String
        public var pushDebounce: TimeInterval

        public init(serverURL: URL, tokenPath: String,
                    pushDebounce: TimeInterval = 2.0) {
            self.serverURL = serverURL
            self.tokenPath = tokenPath
            self.pushDebounce = pushDebounce
        }
    }

    public enum SyncState: Equatable, Sendable {
        case idle
        case syncing
        case ok(Date)
        case failed(String)
    }

    private let store: NoteStore
    private let config: Config
    private let queue = DispatchQueue(label: "omacatch.livesync")
    private var pushTimer: DispatchWorkItem?
    private var pullTimer: DispatchSourceTimer?
    public private(set) var lastETag: String?
    public var onState: ((SyncState) -> Void)?

    public init(store: NoteStore, config: Config) {
        self.store = store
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
        pushPull()
    }

    private func pushPull() {
        Task { [weak self] in
            await self?.pushPullAsync()
        }
    }

    private func pushPullAsync() async {
        onState?(.syncing)
        do {
            let token = try String(contentsOfFile: config.tokenPath,
                                   encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let bundle = try SyncBundle.export(store)
            var req = URLRequest(url: config.serverURL
                .appendingPathComponent("v1/sync"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if let etag = lastETag {
                req.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: bundle)
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw SyncError.offline("no response")
            }
            guard http.statusCode == 200 else {
                onState?(.failed("HTTP \(http.statusCode)"))
                throw SyncError.http(http.statusCode, "")
            }
            lastETag = (http.allHeaderFields["ETag"] as? String)
                ?? (http.value(forHTTPHeaderField: "Etag"))
            guard let merged = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any] else {
                throw SyncError.badPayload("not a bundle")
            }
            let summary = try SyncBundle.merge(merged, into: store)
            DispatchQueue.main.async { [weak self] in
                self?.onState?(.ok(Date()))
            }
            _ = (summary.created, summary.updated, summary.conflicted)
        } catch let error as SyncError {
            // 304 handling: URLSession throws nothing; the server answers
            // 200 with the merged bundle either way (POST contract).
            onState?(.failed(error.description))
        } catch {
            onState?(.failed(error.localizedDescription))
        }
    }
}

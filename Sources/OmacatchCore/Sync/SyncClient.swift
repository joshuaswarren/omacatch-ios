import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The sync client contract (spec section 5): self-hosted HTTPS on the
/// user's own machine, tailnet-only, token via file path. Push/pull by
/// `modified` watermark; last-writer-wins per note with the loser copied
/// aside as a conflict titled `note (conflict YYYY-MM-DD HHMM)`. Additive
/// reconciliation, never destructive; fully offline-first.
public struct SyncConfig: Sendable {
    public var baseURL: URL
    /// The bearer token, read from a file path at sync time so the secret
    /// never enters the store or the settings UI.
    public var tokenPath: String
    public var peer: String

    public init(baseURL: URL, tokenPath: String, peer: String = "ios") {
        self.baseURL = baseURL
        self.tokenPath = tokenPath
        self.peer = peer
    }

    public func token() throws -> String {
        let raw = try String(contentsOfFile: tokenPath, encoding: .utf8)
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The wire row type. Same shape as the store's ChangedNote; the alias
/// keeps the two sides from drifting.
public typealias SyncChange = ChangedNote

public struct SyncPushRequest: Codable, Sendable {
    public var peer: String
    public var changes: [SyncChange]
    public init(peer: String, changes: [SyncChange]) {
        self.peer = peer
        self.changes = changes
    }
}

public struct SyncPullResponse: Codable, Sendable {
    public var watermark: Double
    public var changes: [SyncChange]
    public init(watermark: Double, changes: [SyncChange]) {
        self.watermark = watermark
        self.changes = changes
    }
}

public enum SyncError: Error, CustomStringConvertible {
    case http(Int, String)
    case badPayload(String)
    case offline(String)

    public var description: String {
        switch self {
        case .http(let code, let d): return "sync HTTP \(code): \(d)"
        case .badPayload(let d): return "bad sync payload: \(d)"
        case .offline(let d): return "sync offline: \(d)"
        }
    }
}

public protocol SyncTransport: Sendable {
    func post(path: String, body: Data) async throws -> (Data, Int)
}

public struct URLSessionTransport: SyncTransport {
    let config: SyncConfig
    public init(config: SyncConfig) { self.config = config }

    public func post(path: String, body: Data) async throws -> (Data, Int) {
        var req = URLRequest(url: config.baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer " + (try config.token()), forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        #if canImport(FoundationNetworking)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        #else
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        #endif
        return (data, code)
    }
}

public final class SyncClient {
    let store: NoteStore
    let config: SyncConfig
    let transport: SyncTransport

    public init(store: NoteStore, config: SyncConfig, transport: SyncTransport? = nil) {
        self.store = store
        self.config = config
        self.transport = transport ?? URLSessionTransport(config: config)
    }

    // MARK: - Watermarks

    func watermark(_ direction: String) throws -> Double {
        return try store.readWatermark(peer: config.peer, direction: direction)
    }

    func setWatermark(_ direction: String, _ value: Double) throws {
        try store.writeWatermark(peer: config.peer, direction: direction, value: value)
    }

    /// Changed notes since the pushed watermark, newest last.
    func pendingChanges() throws -> [SyncChange] {
        let wm = try watermark("pushed_watermark")
        let rows = try store.changedSince(wm)
        return rows
    }

    // MARK: - Sync round trip

    /// One additive reconciliation pass. Local edits push; remote edits pull.
    /// A conflict (both sides changed the same note since the watermark)
    /// keeps the remote content in the note and copies the local content
    /// aside as a new note titled `note (conflict YYYY-MM-DD HHMM)`.
    @discardableResult
    public func syncOnce(now: Date = Date()) async throws -> (pushed: Int, pulled: Int) {
        let changes = try pendingChanges()
        let pushedWatermark = try watermark("pushed_watermark")
        let pullReq = SyncPushRequest(peer: config.peer, changes: changes)
        let body = try JSONEncoder().encode(pullReq)
        let (data, code) = try await transport.post(path: "v1/sync", body: body)
        guard code == 200 else {
            throw SyncError.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        let resp: SyncPullResponse
        do {
            resp = try JSONDecoder().decode(SyncPullResponse.self, from: data)
        } catch {
            throw SyncError.badPayload(String(describing: error))
        }
        var pulledCount = 0
        for change in resp.changes {
            if try store.applyRemote(change: change, peer: config.peer,
                                     conflictTitle: Self.conflictTitle(now: now)) {
                pulledCount += 1
            }
        }
        try setWatermark("pushed_watermark", max(pushedWatermark, Double(resp.watermark)))
        try setWatermark("pulled_watermark", resp.watermark)
        return (changes.count, pulledCount)
    }

    public static func conflictTitle(now: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmm"
        return "note (conflict " + f.string(from: now) + ")"
    }
}

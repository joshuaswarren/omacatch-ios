import Foundation

/// The wire contract the desktop server serves (spec section 5). The client
/// only ever POSTs; GET-equivalents ride the same endpoint with an empty
/// change list. The server assigns the watermark; conflicts resolve by the
/// last-writer-wins rule with conflict copies, never deletions.
public enum SyncAPI {
    public static let syncPath = "v1/sync"
}

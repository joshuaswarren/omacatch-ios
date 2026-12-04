#if canImport(SwiftUI)
import SwiftUI
import OmacatchCore

/// The bottom bar: live char + word count + the sync state badge. Hidden
/// while the keyboard is up on Duo - the editor owns 100% of the screen.
struct BottomStatusBar: View {
    let session: CaptureSession
    @ObservedObject var syncState: SyncBadge

    var body: some View {
        HStack(spacing: 10) {
            Text("\(session.content.count) chars")
            Text("\(wordCount) words")
            Spacer()
            syncBadge
        }
        .font(.caption2)
        .foregroundColor(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private var wordCount: Int {
        let words = session.content.split(whereSeparator: { $0.isWhitespace })
        return words.count
    }

    @ViewBuilder
    private var syncBadge: some View {
        switch syncState.state {
        case .idle:
            Label("sync off", systemImage: "bolt.slash")
        case .syncing:
            Label("syncing", systemImage: "arrow.triangle.2.circlepath")
        case .ok:
            Label("synced", systemImage: "checkmark.icloud").foregroundColor(.green)
        case .failed(let why):
            Label("sync failed: \(why)", systemImage: "exclamationmark.icloud")
                .foregroundColor(.red)
        }
    }
}

/// Observable bridge for the sync state. @unchecked: the published state
/// mutates on the main actor only (the bind hop guarantees it); the class
/// holds no other mutable state.
final class SyncBadge: ObservableObject, @unchecked Sendable {
    @Published var state: LiveSync.SyncState = .idle

    func bind(_ sync: LiveSync) {
        sync.onState = { [weak self] state in
            // The sync engine fires from a background queue; hop to the
            // main actor instead of assumeIsolated (which would crash if
            // the state ever landed off-main).
            Task { @MainActor in
                self?.state = state
            }
        }
    }
}
#endif

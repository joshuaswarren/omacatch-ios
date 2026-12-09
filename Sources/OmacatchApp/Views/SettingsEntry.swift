#if canImport(SwiftUI)
import SwiftUI
import OmacatchCore

/// The settings entry point (Toolbar "gear" / Settings tab target).
/// Settings persists to settings.json beside the SQLite path, so this view
/// always opens even if SQLite failed to initialize.
struct SettingsEntry: View {
    @ObservedObject var model: AppModel

    var body: some View {
        SettingsView(
            storePath: model.storePath,
            storeError: model.store == nil
                ? (model.storeError ?? "Store not yet opened")
                : nil,
            onRetryStore: model.store == nil ? { model.retryStore() } : nil,
            onSaved: { model.restartSync() }
        )
    }
}
#endif

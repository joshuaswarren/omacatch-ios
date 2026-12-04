#if canImport(SwiftUI)
import SwiftUI
import OmacatchCore

/// The settings entry point over the real store (Toolbar "gear" target).
struct SettingsEntry: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Group {
            if let store = model.store {
                SettingsView(store: store, onSaved: { model.restartSync() })
            } else {
                Text("Store unavailable")
            }
        }
    }
}
#endif

import Foundation

/// The one-time sync bootstrap: a local, gitignored sync-bootstrap.json
/// bundled into the app lets a build provision {syncServerURL, syncToken}
/// without any on-device typing. Applied once into the app-private
/// settings file; zero secrets in git.
public enum SyncBootstrap {
    struct Payload: Codable, Equatable {
        var syncServerURL: String
        var syncToken: String
    }

    public static func resourceURL(bundle: Bundle = .main) -> URL? {
        return bundle.url(forResource: "sync-bootstrap", withExtension: "json")
    }

    /// Apply a bootstrap payload URL into the settings beside the store.
    /// Returns true when the settings were updated.
    @discardableResult
    public static func apply(storePath: String, bootstrapURL: URL) -> Bool {
        // Strictly one-time: once applied, later Settings changes (or a
        // disabled sync) are never overwritten on reactivation.
        guard !NoteStore.bootstrapApplied(path: storePath) else {
            return false
        }
        guard let data = try? Data(contentsOf: bootstrapURL),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              !payload.syncToken.isEmpty,
              URL(string: payload.syncServerURL) != nil else {
            return false
        }
        var settings = NoteStore.loadSettings(path: storePath)
        if settings.syncServerURL == payload.syncServerURL,
           settings.syncToken == payload.syncToken {
            return false
        }
        settings.syncServerURL = payload.syncServerURL
        settings.syncToken = payload.syncToken
        settings.didApplySyncBootstrap = true
        NoteStore.saveSettings(settings, path: storePath)
        return true
    }

    /// The app-side convenience: the bundled resource.
    @discardableResult
    public static func applyBundled(storePath: String,
                                    bundle: Bundle = .main) -> Bool {
        guard let url = resourceURL(bundle: bundle) else { return false }
        return apply(storePath: storePath, bootstrapURL: url)
    }
}

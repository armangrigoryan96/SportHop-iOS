import Foundation

/// Everything that holds one account's private data registers here, so signing out (or a
/// revoked session) leaves nothing behind for the next account on this device:
/// cached messages, photos, inbox and notifications (SC-02 acceptance 4).
///
/// - `disconnect` hooks run while the session is still valid (close realtime channels).
/// - `purge` hooks run after the session ends (drop in-memory stores and disk caches).
@MainActor
final class PrivateDataRegistry {
    typealias Hook = @MainActor () async -> Void

    private var disconnectHooks: [String: Hook] = [:]
    private var purgeHooks: [String: Hook] = [:]

    init(includeSystemCaches: Bool = true) {
        if includeSystemCaches {
            register("system-caches", purge: Self.purgeSystemCaches)
        }
    }

    /// Registering the same name again replaces the earlier hooks.
    func register(_ name: String, disconnect: Hook? = nil, purge: Hook? = nil) {
        disconnectHooks[name] = disconnect
        purgeHooks[name] = purge
    }

    func disconnectAll() async {
        for name in disconnectHooks.keys.sorted() { await disconnectHooks[name]?() }
    }

    func purgeAll() async {
        for name in purgeHooks.keys.sorted() { await purgeHooks[name]?() }
    }

    /// URL responses (API and images), cookies and the private cache folder.
    private static func purgeSystemCaches() async {
        URLCache.shared.removeAllCachedResponses()
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        try? FileManager.default.removeItem(at: privateCacheDirectory)
    }

    /// Put per-account files (downloaded photos etc.) under this folder.
    nonisolated static var privateCacheDirectory: URL {
        URL.cachesDirectory.appending(path: "account", directoryHint: .isDirectory)
    }
}

/// Stable per-installation ID for push tokens; not tied to an account and not personal data.
enum InstallationID {
    static let storageKey = "installationID"

    static func current(defaults: UserDefaults = .standard) -> String {
        if let id = defaults.string(forKey: storageKey) { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: storageKey)
        return id
    }
}

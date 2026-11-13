import Observation
import SwiftUI

/// Loads `/v1/config` at launch and exposes it to the UI. The last answer is kept on disk (it is
/// public reference data), so city and sport names still show offline; the app loads it again
/// once the network is back.
@MainActor
@Observable
final class ConfigStore {
    private(set) var state: LoadState<AppConfig> = .loading
    /// The shown config is the saved copy, not a fresh answer.
    private(set) var isFromCache = false
    private let service: ConfigService
    private let cacheURL: URL?

    init(service: ConfigService, cacheURL: URL? = nil) {
        self.service = service
        self.cacheURL = cacheURL
    }

    static let defaultCacheURL = URL.cachesDirectory.appending(path: "config.json")

    var config: AppConfig? {
        if case .loaded(let config) = state { return config }
        return nil
    }

    func load() async {
        if config == nil { state = .loading }
        do {
            let config = try await service.fetchConfig()
            state = .loaded(config)
            isFromCache = false
            if let cacheURL, let data = try? JSONEncoder().encode(config) {
                try? data.write(to: cacheURL, options: .atomic)
            }
        } catch {
            if config != nil { return }
            if let cacheURL, let data = try? Data(contentsOf: cacheURL),
               let saved = try? JSONDecoder().decode(AppConfig.self, from: data) {
                state = .loaded(saved)
                isFromCache = true
            } else if let error = error as? APIError {
                state = .failed(message: Self.message(for: error))
            } else {
                state = .failed(message: "Check your connection and try again.")
            }
        }
    }

    /// After a failed or cached start, tries again (e.g. when the network comes back).
    func refreshIfStale() async {
        if config == nil || isFromCache { await load() }
    }

    private static func message(for error: APIError) -> LocalizedStringKey {
        switch error {
        case .notConfigured: "The app isn't connected to a server yet."
        case .rateLimited: "Too many requests. Please wait a moment and try again."
        default: "Check your connection and try again."
        }
    }
}

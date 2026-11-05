import Observation
import SwiftUI

/// Loads `/v1/config` once at launch and exposes it to the UI.
@MainActor
@Observable
final class ConfigStore {
    private(set) var state: LoadState<AppConfig> = .loading
    private let service: ConfigService

    init(service: ConfigService) {
        self.service = service
    }

    var config: AppConfig? {
        if case .loaded(let config) = state { return config }
        return nil
    }

    func load() async {
        state = .loading
        do {
            state = .loaded(try await service.fetchConfig())
        } catch let error as APIError {
            state = .failed(message: Self.message(for: error))
        } catch {
            state = .failed(message: "Check your connection and try again.")
        }
    }

    private static func message(for error: APIError) -> LocalizedStringKey {
        switch error {
        case .notConfigured: "The app isn't connected to a server yet."
        case .rateLimited: "Too many requests. Please wait a moment and try again."
        default: "Check your connection and try again."
        }
    }
}

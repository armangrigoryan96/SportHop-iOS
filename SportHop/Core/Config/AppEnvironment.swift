import Foundation

/// Build-time environment from Config/*.xcconfig (via Info.plist).
/// Only public values live here — no service credentials in the app bundle.
struct AppEnvironment: Equatable {
    enum Name: String {
        case dev, staging, production
    }

    let name: Name
    /// Base URL of the `api` Edge Function (…/functions/v1/api). Nil when not configured yet.
    let apiBaseURL: URL?

    static let current = AppEnvironment(infoDictionary: Bundle.main.infoDictionary ?? [:])

    init(name: Name, apiBaseURL: URL?) {
        self.name = name
        self.apiBaseURL = apiBaseURL
    }

    init(infoDictionary: [String: Any]) {
        let rawName = infoDictionary["AppEnvironment"] as? String ?? ""
        let rawURL = (infoDictionary["APIBaseURL"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        name = Name(rawValue: rawName) ?? .dev
        apiBaseURL = rawURL.isEmpty ? nil : URL(string: rawURL)
    }
}

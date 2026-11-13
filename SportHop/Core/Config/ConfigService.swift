import Foundation

/// Source of the public app configuration (`GET /v1/config`).
protocol ConfigService: Sendable {
    func fetchConfig() async throws -> AppConfig
}

struct LiveConfigService: ConfigService {
    let client: APIClient

    func fetchConfig() async throws -> AppConfig {
        let envelope: APIEnvelope<AppConfig> = try await client.get("v1/config")
        return envelope.data
    }
}

/// Used when a build has no API base URL configured (outside Debug).
struct UnconfiguredConfigService: ConfigService {
    func fetchConfig() async throws -> AppConfig {
        throw APIError.notConfigured
    }
}

extension AppEnvironment {
    /// Live backend when a base URL is set; built-in mock data in Debug builds without one.
    func makeConfigService(tokenProvider: @escaping APIClient.TokenProvider = { nil }) -> ConfigService {
        if let apiBaseURL = effectiveAPIBaseURL {
            return LiveConfigService(client: APIClient(baseURL: apiBaseURL, tokenProvider: tokenProvider))
        }
        #if DEBUG
        return MockConfigService()
        #else
        return UnconfiguredConfigService()
        #endif
    }
}

#if DEBUG
/// Development data from the handoff defaults (3 cities, 8 seed sports) until the backend exists.
/// Kept identical to docs/api/v1-config.example.json — a unit test enforces this.
struct MockConfigService: ConfigService {
    var delay: Duration = .milliseconds(400)

    func fetchConfig() async throws -> AppConfig {
        try await Task.sleep(for: delay)
        return try APIClient.decoder.decode(APIEnvelope<AppConfig>.self, from: Data(Self.json.utf8)).data
    }

    static let json = """
    {
      "data": {
        "cities": [
          {"id": "tbilisi", "names": {"en": "Tbilisi", "ru": "Тбилиси"}, "country_code": "GE",
           "timezone": "Asia/Tbilisi", "currency": "GEL", "location": {"lat": 41.7151, "lng": 44.8271},
           "browsing_enabled": true, "publishing_enabled": true},
          {"id": "yerevan", "names": {"en": "Yerevan", "ru": "Ереван"}, "country_code": "AM",
           "timezone": "Asia/Yerevan", "currency": "AMD", "location": {"lat": 40.1792, "lng": 44.4991},
           "browsing_enabled": true, "publishing_enabled": true},
          {"id": "moscow", "names": {"en": "Moscow", "ru": "Москва"}, "country_code": "RU",
           "timezone": "Europe/Moscow", "currency": "RUB", "location": {"lat": 55.7558, "lng": 37.6173},
           "browsing_enabled": false, "publishing_enabled": false}
        ],
        "sports": [
          {"id": "football", "names": {"en": "Football", "ru": "Футбол"}},
          {"id": "tennis", "names": {"en": "Tennis", "ru": "Теннис"}},
          {"id": "basketball", "names": {"en": "Basketball", "ru": "Баскетбол"}},
          {"id": "volleyball", "names": {"en": "Volleyball", "ru": "Волейбол"}},
          {"id": "badminton", "names": {"en": "Badminton", "ru": "Бадминтон"}},
          {"id": "padel", "names": {"en": "Padel", "ru": "Падел"}},
          {"id": "running", "names": {"en": "Running", "ru": "Бег"}},
          {"id": "table_tennis", "names": {"en": "Table tennis", "ru": "Настольный теннис"}}
        ],
        "supported_ui_languages": ["en", "ru"],
        "feature_flags": {"event_creation": true, "waitlist": true, "external_group_links": true},
        "legal_documents": {
          "terms": {"version": "2026-11-05", "url": "https://sporthop.app/terms"},
          "privacy": {"version": "2026-11-05", "url": "https://sporthop.app/privacy"},
          "guidelines": {"version": "2026-11-05", "url": "https://sporthop.app/community-guidelines"}
        },
        "support_email": "support@example.com"
      }
    }
    """
}
#endif

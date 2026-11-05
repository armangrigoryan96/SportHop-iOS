import Foundation

/// Response of `GET /v1/config`: enabled cities, sports, supported UI languages
/// and server feature flags. Contract example: docs/api/v1-config.example.json.
struct AppConfig: Decodable, Equatable, Sendable {
    let cities: [City]
    let sports: [Sport]
    let supportedUiLanguages: [String]
    let featureFlags: [String: Bool]

    /// Cities the user can browse. Disabled cities stay hidden even if the server sends them.
    var browsableCities: [City] { cities.filter(\.browsingEnabled) }

    func isEnabled(_ flag: String) -> Bool { featureFlags[flag] ?? false }

    enum CodingKeys: String, CodingKey {
        case cities, sports
        case supportedUiLanguages = "supported_ui_languages"
        case featureFlags = "feature_flags"
    }
}

struct City: Decodable, Equatable, Identifiable, Sendable {
    struct Location: Decodable, Equatable, Sendable {
        let lat: Double
        let lng: Double
    }

    let id: String
    let names: LocalizedNames
    let countryCode: String
    /// IANA identifier, e.g. "Asia/Tbilisi". Event times use this, never the device timezone.
    let timezone: String
    /// ISO 4217, e.g. "GEL".
    let currency: String
    let location: Location
    let browsingEnabled: Bool
    let publishingEnabled: Bool

    var timeZone: TimeZone? { TimeZone(identifier: timezone) }

    enum CodingKeys: String, CodingKey {
        case id, names, timezone, currency, location
        case countryCode = "country_code"
        case browsingEnabled = "browsing_enabled"
        case publishingEnabled = "publishing_enabled"
    }
}

struct Sport: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let names: LocalizedNames
}

/// Display names keyed by UI language code, with English fallback.
struct LocalizedNames: Decodable, Equatable, Sendable {
    let values: [String: String]

    init(_ values: [String: String]) {
        self.values = values
    }

    init(from decoder: Decoder) throws {
        values = try decoder.singleValueContainer().decode([String: String].self)
    }

    func name(for locale: Locale) -> String {
        let language = locale.language.languageCode?.identifier ?? "en"
        return values[language] ?? values["en"] ?? values.values.sorted().first ?? ""
    }
}

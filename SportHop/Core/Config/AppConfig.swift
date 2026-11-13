import Foundation

/// Response of `GET /v1/config`: enabled cities, sports, supported UI languages
/// and server feature flags. Contract example: docs/api/v1-config.example.json.
struct AppConfig: Codable, Equatable, Sendable {
    let cities: [City]
    let sports: [Sport]
    let supportedUiLanguages: [String]
    let featureFlags: [String: Bool]
    /// Current terms, privacy policy and community guidelines (version + URL), keyed by kind.
    var legalDocuments: [String: LegalDocument] = [:]
    /// Address the Settings "Contact support" row writes to.
    var supportEmail: String?

    /// Cities the user can browse. Disabled cities stay hidden even if the server sends them.
    var browsableCities: [City] { cities.filter(\.browsingEnabled) }

    func isEnabled(_ flag: String) -> Bool { featureFlags[flag] ?? false }

    /// Versions the user accepts at the age gate; nil until all three are known.
    var legalVersions: LegalVersions? {
        guard let terms = legalDocuments["terms"], let privacy = legalDocuments["privacy"],
              let guidelines = legalDocuments["guidelines"] else { return nil }
        return LegalVersions(terms: terms.version, privacy: privacy.version, guidelines: guidelines.version)
    }

    enum CodingKeys: String, CodingKey {
        case cities, sports
        case supportedUiLanguages = "supported_ui_languages"
        case featureFlags = "feature_flags"
        case legalDocuments = "legal_documents"
        case supportEmail = "support_email"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cities = try container.decode([City].self, forKey: .cities)
        sports = try container.decode([Sport].self, forKey: .sports)
        supportedUiLanguages = try container.decode([String].self, forKey: .supportedUiLanguages)
        featureFlags = try container.decode([String: Bool].self, forKey: .featureFlags)
        legalDocuments = try container.decodeIfPresent([String: LegalDocument].self, forKey: .legalDocuments) ?? [:]
        supportEmail = try container.decodeIfPresent(String.self, forKey: .supportEmail)
    }
}

struct LegalDocument: Codable, Equatable, Sendable {
    let version: String
    let url: URL
}

struct City: Codable, Equatable, Identifiable, Sendable {
    struct Location: Codable, Equatable, Sendable {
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

struct Sport: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let names: LocalizedNames
}

/// Display names keyed by UI language code, with English fallback.
struct LocalizedNames: Codable, Equatable, Sendable {
    let values: [String: String]

    init(_ values: [String: String]) {
        self.values = values
    }

    init(from decoder: Decoder) throws {
        values = try decoder.singleValueContainer().decode([String: String].self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(values)
    }

    func name(for locale: Locale) -> String {
        let language = locale.language.languageCode?.identifier ?? "en"
        return values[language] ?? values["en"] ?? values.values.sorted().first ?? ""
    }
}

import Foundation

/// Body of `PATCH /v1/me/onboarding`. Only set fields are sent. The server validates
/// everything; the app checks limits only to show errors early.
struct OnboardingPatch: Encodable, Equatable, Sendable {
    /// `yyyy-MM-dd`, private. Sent once, together with the 18+ confirmation and consents.
    var dateOfBirth: String?
    var confirmAdult: Bool?
    var acceptedTermsVersion: String?
    var acceptedPrivacyVersion: String?
    var acknowledgedGuidelinesVersion: String?
    var displayName: String?
    var homeCityID: String?
    var neighborhood: String?
    var sports: [String]?
    var languages: [String]?
    var about: String?
    var countriesPlayed: [String]?
    var showCountriesPlayed: Bool?
    var skipSteps: [String]?
    /// Profile edit only: sport ID → level, or null to clear it.
    var skillLevels: [String: SkillLevel?]?

    enum CodingKeys: String, CodingKey {
        case about, sports, languages, neighborhood
        case dateOfBirth = "date_of_birth"
        case confirmAdult = "confirm_adult"
        case acceptedTermsVersion = "accepted_terms_version"
        case acceptedPrivacyVersion = "accepted_privacy_version"
        case acknowledgedGuidelinesVersion = "acknowledged_guidelines_version"
        case displayName = "display_name"
        case homeCityID = "home_city_id"
        case countriesPlayed = "countries_played"
        case showCountriesPlayed = "show_countries_played"
        case skipSteps = "skip_steps"
        case skillLevels = "skill_levels"
    }

    /// Age gate plus acceptance of the current legal document versions.
    static func ageGate(dateOfBirth: Date, versions: LegalVersions, calendar: Calendar = .init(identifier: .gregorian)) -> OnboardingPatch {
        var patch = consent(versions)
        patch.dateOfBirth = formatDate(dateOfBirth, calendar: calendar)
        patch.confirmAdult = true
        return patch
    }

    static func consent(_ versions: LegalVersions) -> OnboardingPatch {
        OnboardingPatch(
            acceptedTermsVersion: versions.terms,
            acceptedPrivacyVersion: versions.privacy,
            acknowledgedGuidelinesVersion: versions.guidelines
        )
    }

    /// Calendar date as picked by the user, without any timezone shift.
    static func formatDate(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

struct LegalVersions: Equatable, Sendable {
    let terms: String
    let privacy: String
    let guidelines: String
}

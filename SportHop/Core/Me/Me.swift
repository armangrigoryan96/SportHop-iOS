import Foundation

/// `GET /v1/me`: the signed-in user's own account view. Contains no DOB or email.
/// Contract example: docs/api/v1-me.example.json.
struct Me: Decodable, Equatable, Sendable {
    enum AccountState: String, Decodable, Sendable {
        case pending, active, suspended, unknown
        case ageRejected = "age_rejected"
        case deletionRequested = "deletion_requested"

        init(from decoder: Decoder) throws {
            self = AccountState(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    /// Where onboarding resumes. Computed by the server.
    enum NextStep: String, Decodable, Sendable {
        case ageGate = "age_gate"
        case consentUpdate = "consent_update"
        case profile, photos, about, done, blocked

        init(from decoder: Decoder) throws {
            self = NextStep(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .done
        }
    }

    struct Onboarding: Decodable, Equatable, Sendable {
        let nextStep: NextStep
        let ageVerified: Bool
        let skippedSteps: [String]
        let profileMissing: [String]

        enum CodingKeys: String, CodingKey {
            case nextStep = "next_step"
            case ageVerified = "age_verified"
            case skippedSteps = "skipped_steps"
            case profileMissing = "profile_missing"
        }
    }

    struct Profile: Decodable, Equatable, Sendable {
        var displayName: String?
        var about: String
        var homeCityID: String?
        var neighborhood: String?
        var showCountriesPlayed: Bool
        var sports: [String]
        var languages: [String]
        var countriesPlayed: [String]
        /// Sport ID → level; sports without a level are missing.
        var skillLevels: [String: String]?

        func skillLevel(for sportID: String) -> SkillLevel? {
            skillLevels?[sportID].flatMap(SkillLevel.init(rawValue:))
        }

        enum CodingKeys: String, CodingKey {
            case about, neighborhood, sports, languages
            case displayName = "display_name"
            case homeCityID = "home_city_id"
            case showCountriesPlayed = "show_countries_played"
            case countriesPlayed = "countries_played"
            case skillLevels = "skill_levels"
        }
    }

    struct Photo: Decodable, Equatable, Sendable, Identifiable {
        let id: String
        let slot: Int
        let reviewStatus: PhotoReviewStatus
        var rejectionReason: String?

        enum CodingKeys: String, CodingKey {
            case id, slot
            case reviewStatus = "review_status"
            case rejectionReason = "rejection_reason"
        }
    }

    struct Participation: Decodable, Equatable, Sendable {
        /// Can request to join and host: active account, profile complete, a photo (approved or in review).
        let ready: Bool
        let missing: [String]
        let photoReviewPending: Bool

        enum CodingKeys: String, CodingKey {
            case ready, missing
            case photoReviewPending = "photo_review_pending"
        }
    }

    let id: String
    let accountState: AccountState
    let onboarding: Onboarding
    var profile: Profile
    let photos: [Photo]
    let participation: Participation
    /// Name from Google/Apple to prefill the display name; nil once a name is set.
    let suggestedDisplayName: String?
    /// Whether and where the member is listed in People (off by default).
    var people: PeopleSetting?

    var isOnboardingFinished: Bool { onboarding.nextStep == .done }

    enum CodingKeys: String, CodingKey {
        case id, onboarding, profile, photos, participation, people
        case accountState = "account_state"
        case suggestedDisplayName = "suggested_display_name"
    }
}

enum PhotoReviewStatus: String, Decodable, Sendable {
    case pending, approved, rejected
}

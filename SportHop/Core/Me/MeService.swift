import Foundation

/// The signed-in user's account endpoints.
protocol MeService: Sendable {
    func fetchMe() async throws -> Me
    func updateOnboarding(_ patch: OnboardingPatch) async throws -> Me
    /// Stops pushes to this installation; called before signing out.
    func unregisterDevice(installationID: String) async throws
    /// Throws `APIError.forbidden("REAUTHENTICATION_REQUIRED")` unless the sign-in is recent.
    func checkCanLinkProvider() async throws
}

struct LiveMeService: MeService {
    let client: APIClient

    func fetchMe() async throws -> Me {
        let envelope: APIEnvelope<Me> = try await client.get("v1/me")
        return envelope.data
    }

    func updateOnboarding(_ patch: OnboardingPatch) async throws -> Me {
        let envelope: APIEnvelope<Me> = try await client.send("v1/me/onboarding", method: "PATCH", body: patch)
        return envelope.data
    }

    func unregisterDevice(installationID: String) async throws {
        let _: APIEnvelope<IgnoredData> = try await client.send("v1/me/devices/\(installationID)", method: "DELETE")
    }

    func checkCanLinkProvider() async throws {
        let _: APIEnvelope<IgnoredData> = try await client.send("v1/me/identities/link-check", method: "POST")
    }
}

#if DEBUG
/// In-memory account for local development (no server). Mirrors the server's responses
/// closely enough to walk through onboarding; the server stays the source of truth.
actor MockMeService: MeService {
    static let legalVersion = "2026-11-05"

    private var accounts: [String: Me] = [:]
    private let currentUserID: @Sendable () async -> String?

    init(currentUserID: @escaping @Sendable () async -> String?) {
        self.currentUserID = currentUserID
    }

    /// A finished, ready account (approved photo) — used by "Continue as test user".
    static func readyAccount(id: String) -> Me {
        Me(
            id: id, accountState: .active,
            onboarding: .init(nextStep: .done, ageVerified: true, skippedSteps: [], profileMissing: []),
            profile: .init(displayName: "Test user", about: "", homeCityID: "tbilisi", neighborhood: nil,
                           showCountriesPlayed: false, sports: ["tennis"], languages: ["en"], countriesPlayed: []),
            photos: [.init(id: "photo-1", slot: 1, reviewStatus: .approved)],
            participation: .init(ready: true, missing: [], photoReviewPending: false),
            suggestedDisplayName: nil
        )
    }

    func seed(_ me: Me) { accounts[me.id] = me }

    func fetchMe() async throws -> Me {
        let id = try await userID()
        if let me = accounts[id] { return me }
        let me = Draft(id: id, suggested: "Alex").me
        accounts[id] = me
        return me
    }

    func updateOnboarding(_ patch: OnboardingPatch) async throws -> Me {
        try await Task.sleep(for: .milliseconds(300))
        var draft = Draft(try await fetchMe())
        if draft.state == .ageRejected { throw APIError.forbidden(code: "AGE_REQUIREMENT_NOT_MET") }
        if let dob = patch.dateOfBirth {
            guard Self.isAdult(dob) else {
                draft.state = .ageRejected
                accounts[draft.id] = draft.me
                throw APIError.forbidden(code: "AGE_REQUIREMENT_NOT_MET")
            }
            draft.ageVerified = true
        }
        if let name = patch.displayName?.trimmingCharacters(in: .whitespaces) {
            guard (2...40).contains(name.count) else {
                throw APIError.validation(code: "VALIDATION", fieldErrors: ["display_name": name.count < 2 ? "too_short" : "too_long"])
            }
            draft.profile.displayName = name
        }
        draft.apply(patch)
        accounts[draft.id] = draft.me
        return draft.me
    }

    private static func isAdult(_ dob: String) -> Bool {
        let calendar = Calendar(identifier: .gregorian)
        let parts = dob.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let birth = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return false }
        return (calendar.dateComponents([.year], from: birth, to: .now).year ?? 0) >= 18
    }

    /// Mutable account state; `me` recomputes the server-derived fields.
    private struct Draft {
        let id: String
        var state: Me.AccountState = .pending
        var ageVerified = false
        var profile = Me.Profile(displayName: nil, about: "", homeCityID: nil, neighborhood: nil,
                                 showCountriesPlayed: false, sports: [], languages: [], countriesPlayed: [])
        var skipped: [String] = []
        var photos: [Me.Photo] = []
        var suggested: String?

        init(id: String, suggested: String?) {
            self.id = id
            self.suggested = suggested
        }

        init(_ me: Me) {
            id = me.id
            state = me.accountState
            ageVerified = me.onboarding.ageVerified
            profile = me.profile
            skipped = me.onboarding.skippedSteps
            photos = me.photos
            suggested = me.suggestedDisplayName
        }

        mutating func apply(_ patch: OnboardingPatch) {
            if let city = patch.homeCityID { profile.homeCityID = city }
            if let sports = patch.sports { profile.sports = sports }
            if let languages = patch.languages { profile.languages = languages }
            if let about = patch.about { profile.about = about }
            if let countries = patch.countriesPlayed { profile.countriesPlayed = countries }
            if let show = patch.showCountriesPlayed { profile.showCountriesPlayed = show }
            skipped = Array(Set(skipped + (patch.skipSteps ?? [])))
            if ageVerified && missing.isEmpty && state == .pending { state = .active }
        }

        var missing: [String] {
            [("display_name", profile.displayName == nil), ("home_city", profile.homeCityID == nil),
             ("sports", profile.sports.isEmpty), ("languages", profile.languages.isEmpty)]
                .filter(\.1).map(\.0)
        }

        var nextStep: Me.NextStep {
            if state == .ageRejected { return .blocked }
            if !ageVerified { return .ageGate }
            if !missing.isEmpty { return .profile }
            if photos.isEmpty && !skipped.contains("photos") { return .photos }
            if profile.about.isEmpty && !skipped.contains("about") { return .about }
            return .done
        }

        var me: Me {
            let approved = photos.contains { $0.reviewStatus == .approved }
            let participationMissing = (ageVerified ? [] : ["age_verification"]) + missing + (approved ? [] : ["approved_photo"])
            return Me(
                id: id, accountState: state,
                onboarding: .init(nextStep: nextStep, ageVerified: ageVerified, skippedSteps: skipped, profileMissing: missing),
                profile: profile, photos: photos,
                participation: .init(ready: state == .active && participationMissing.isEmpty, missing: participationMissing,
                                     photoReviewPending: !approved && photos.contains { $0.reviewStatus == .pending }),
                suggestedDisplayName: profile.displayName == nil ? suggested : nil
            )
        }
    }

    func unregisterDevice(installationID: String) async throws {}

    func checkCanLinkProvider() async throws {}

    private func userID() async throws -> String {
        guard let id = await currentUserID() else { throw APIError.unauthorized }
        return id
    }
}
#endif

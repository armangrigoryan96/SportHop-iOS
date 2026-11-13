import Foundation

/// The signed-in user's account endpoints.
protocol MeService: Sendable {
    func fetchMe() async throws -> Me
    func updateOnboarding(_ patch: OnboardingPatch) async throws -> Me
    /// Stops pushes to this installation; called before signing out.
    func unregisterDevice(installationID: String) async throws
    /// Throws `APIError.forbidden("REAUTHENTICATION_REQUIRED")` unless the sign-in is recent.
    func checkCanLinkProvider() async throws
    /// `PATCH /v1/me/profile`: same fields as onboarding, without age, consent or skip steps.
    func updateProfile(_ patch: OnboardingPatch) async throws -> Me
    /// `PUT /v1/me/people`: whether and where the member is listed in People.
    func updatePeople(_ setting: PeopleSetting) async throws -> Me
    /// Uploads a JPEG made by `PhotoEncoder` into a slot (replacing what's there) and returns
    /// the updated account. The server checks the file and strips its metadata.
    func uploadPhoto(_ jpeg: Data, slot: Int) async throws -> Me
    /// All photo IDs in their new order; the first one becomes the avatar.
    func reorderPhotos(_ ids: [String]) async throws -> Me
    func deletePhoto(id: String) async throws -> Me
    /// Short-lived signed URL (5 minutes) for a photo the user may see; `thumbnail` asks for the
    /// ~200 px avatar copy (the server falls back to the full photo for older uploads).
    func photoURL(id: String, thumbnail: Bool) async throws -> URL
    /// `POST /v1/me/delete-account`. Throws `APIError.forbidden("REAUTHENTICATION_REQUIRED")`
    /// unless the sign-in is recent. The server revokes every session.
    func deleteAccount() async throws
}

/// Defaults for services without profile editing (unconfigured builds, test stubs).
extension MeService {
    func updateProfile(_ patch: OnboardingPatch) async throws -> Me { throw APIError.notConfigured }
    func updatePeople(_ setting: PeopleSetting) async throws -> Me { throw APIError.notConfigured }
    func uploadPhoto(_ jpeg: Data, slot: Int) async throws -> Me { throw APIError.notConfigured }
    func reorderPhotos(_ ids: [String]) async throws -> Me { throw APIError.notConfigured }
    func deletePhoto(id: String) async throws -> Me { throw APIError.notConfigured }
    func photoURL(id: String, thumbnail: Bool) async throws -> URL { throw APIError.notConfigured }
    func deleteAccount() async throws { throw APIError.notConfigured }
}

/// `POST /v1/me/photos/upload-intent` response.
struct PhotoUploadIntent: Decodable, Sendable {
    let uploadID: String
    let uploadURL: URL

    enum CodingKeys: String, CodingKey {
        case uploadID = "upload_id"
        case uploadURL = "upload_url"
    }
}

/// `GET /v1/photos/:id` response.
struct PhotoAccess: Decodable, Sendable {
    let url: URL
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

    func updateProfile(_ patch: OnboardingPatch) async throws -> Me {
        let envelope: APIEnvelope<Me> = try await client.send("v1/me/profile", method: "PATCH", body: patch)
        return envelope.data
    }

    func updatePeople(_ setting: PeopleSetting) async throws -> Me {
        let envelope: APIEnvelope<Me> = try await client.send("v1/me/people", method: "PUT", body: setting)
        return envelope.data
    }

    func uploadPhoto(_ jpeg: Data, slot: Int) async throws -> Me {
        let intent: APIEnvelope<PhotoUploadIntent> = try await client.post("v1/me/photos/upload-intent", body: ["slot": slot])
        try await client.upload(jpeg, to: intent.data.uploadURL, contentType: "image/jpeg")
        let envelope: APIEnvelope<Me> = try await client.send("v1/me/photos/\(intent.data.uploadID)/finalize", method: "POST")
        return envelope.data
    }

    func reorderPhotos(_ ids: [String]) async throws -> Me {
        let envelope: APIEnvelope<Me> = try await client.send("v1/me/photos/order", method: "PATCH", body: ["photo_ids": ids])
        return envelope.data
    }

    func deletePhoto(id: String) async throws -> Me {
        let envelope: APIEnvelope<Me> = try await client.send("v1/me/photos/\(id)", method: "DELETE")
        return envelope.data
    }

    func photoURL(id: String, thumbnail: Bool) async throws -> URL {
        let envelope: APIEnvelope<PhotoAccess> = try await client.get(
            "v1/photos/\(id)", query: thumbnail ? [URLQueryItem(name: "size", value: "thumb")] : [])
        return envelope.data.url
    }

    func deleteAccount() async throws {
        let _: APIEnvelope<IgnoredData> = try await client.send("v1/me/delete-account", method: "POST")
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
            var levels = profile.skillLevels ?? [:]
            for (sport, level) in patch.skillLevels ?? [:] where profile.sports.contains(sport) {
                levels[sport] = level?.rawValue
            }
            profile.skillLevels = levels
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

    func updateProfile(_ patch: OnboardingPatch) async throws -> Me {
        try await updateOnboarding(patch)
    }

    /// Photos are kept as temporary files so `photoURL` can hand out file URLs.
    func uploadPhoto(_ jpeg: Data, slot: Int) async throws -> Me {
        try await Task.sleep(for: .milliseconds(300))
        var draft = Draft(try await fetchMe())
        let id = UUID().uuidString
        try jpeg.write(to: Self.photoFile(id))
        draft.photos.removeAll { $0.slot == slot }
        draft.photos.append(.init(id: id, slot: slot, reviewStatus: .approved))
        draft.photos.sort { $0.slot < $1.slot }
        accounts[draft.id] = draft.me
        return draft.me
    }

    func reorderPhotos(_ ids: [String]) async throws -> Me {
        var draft = Draft(try await fetchMe())
        draft.photos = ids.enumerated().compactMap { index, id in
            draft.photos.first { $0.id == id }.map { Me.Photo(id: $0.id, slot: index + 1, reviewStatus: $0.reviewStatus) }
        }
        accounts[draft.id] = draft.me
        return draft.me
    }

    func deletePhoto(id: String) async throws -> Me {
        var draft = Draft(try await fetchMe())
        draft.photos.removeAll { $0.id == id }
        accounts[draft.id] = draft.me
        return draft.me
    }

    func photoURL(id: String, thumbnail: Bool) async throws -> URL { Self.photoFile(id) }

    func deleteAccount() async throws {
        let id = try await userID()
        accounts[id] = nil
    }

    private static func photoFile(_ id: String) -> URL {
        URL.temporaryDirectory.appending(path: "mock-photo-\(id).jpg")
    }

    private func userID() async throws -> String {
        guard let id = await currentUserID() else { throw APIError.unauthorized }
        return id
    }
}
#endif

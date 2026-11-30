import Foundation
import SwiftUI

/// Skill level per sport, chosen by the member on their profile.
enum SkillLevel: String, CaseIterable, Codable, Sendable {
    case beginner, intermediate, advanced

    var title: LocalizedStringResource {
        switch self {
        case .beginner: "Beginner"
        case .intermediate: "Intermediate"
        case .advanced: "Advanced"
        }
    }

    /// For strings built outside `Text`, such as "Football · Beginner".
    func localized(_ locale: Locale) -> String {
        var resource = title
        resource.locale = locale
        return String(localized: resource)
    }
}

/// One member in `GET /v1/cities/:id/people`. Never carries a location below the city.
struct PersonSummary: Decodable, Equatable, Identifiable, Sendable {
    struct Sport: Decodable, Equatable, Sendable {
        let id: String
        let level: String?

        var skillLevel: SkillLevel? { level.flatMap(SkillLevel.init(rawValue:)) }
    }

    let id: String
    let firstName: String
    let photoID: String?
    let sports: [Sport]
    /// `yyyy-MM-dd`; a future date means "arriving soon".
    let hereFrom: String?
    let hereUntil: String?
    let about: String

    enum CodingKeys: String, CodingKey {
        case id, sports, about
        case firstName = "first_name"
        case photoID = "photo_id"
        case hereFrom = "here_from"
        case hereUntil = "here_until"
    }
}

/// Filters of the People list. `when` nil = both here now and arriving within 30 days.
struct PeopleQuery: Equatable, Sendable {
    enum When: String, CaseIterable, Sendable {
        case now, soon
    }

    var cityID: String
    var sportID: String?
    var level: SkillLevel?
    var when: When?

    var activeCount: Int { (level == nil ? 0 : 1) + (when == nil ? 0 : 1) }

    func queryItems(cursor: String?) -> [URLQueryItem] {
        [("cursor", cursor), ("sport_id", sportID), ("level", level?.rawValue), ("when", when?.rawValue)]
            .compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
    }
}

struct PeoplePage: Equatable, Sendable {
    let items: [PersonSummary]
    let nextCursor: String?
}

/// Body of `PUT /v1/me/people`. `cityID` is a stay in another city (nil = listed at home); the
/// dates go with the stay and are local calendar days (`yyyy-MM-dd`).
struct PeopleSetting: Codable, Equatable, Sendable {
    var visible: Bool
    var cityID: String?
    var from: String?
    var until: String?

    static let shown = PeopleSetting(visible: true)

    enum CodingKeys: String, CodingKey {
        case visible, from, until
        case cityID = "city_id"
    }

    /// Sends nil dates as null so clearing a date reaches the server.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(visible, forKey: .visible)
        try container.encode(cityID, forKey: .cityID)
        try container.encode(from, forKey: .from)
        try container.encode(until, forKey: .until)
    }
}

/// People in a city and inviting them to your events. Signed-in active members only.
protocol PeopleService: Sendable {
    /// 20 people per page.
    func people(_ query: PeopleQuery, cursor: String?) async throws -> PeoplePage
    /// `POST /v1/events/:id/invites`: the host invites someone from People to an upcoming event.
    func invite(userID: String, toEvent eventID: String) async throws
}

struct LivePeopleService: PeopleService {
    let client: APIClient

    func people(_ query: PeopleQuery, cursor: String?) async throws -> PeoplePage {
        let envelope: APIEnvelope<[PersonSummary]> = try await client.get(
            "v1/cities/\(query.cityID)/people", query: query.queryItems(cursor: cursor))
        return PeoplePage(items: envelope.data, nextCursor: envelope.nextCursor)
    }

    func invite(userID: String, toEvent eventID: String) async throws {
        let _: APIEnvelope<IgnoredData> = try await client.post("v1/events/\(eventID)/invites", body: ["user_id": userID])
    }
}

struct UnconfiguredPeopleService: PeopleService {
    func people(_ query: PeopleQuery, cursor: String?) async throws -> PeoplePage { throw APIError.notConfigured }
    func invite(userID: String, toEvent eventID: String) async throws { throw APIError.notConfigured }
}

extension AppEnvironment {
    func makePeopleService(auth: AuthService) -> PeopleService {
        guard let apiBaseURL = effectiveAPIBaseURL else { return UnconfiguredPeopleService() }
        return LivePeopleService(client: APIClient(baseURL: apiBaseURL, tokenProvider: { await auth.accessToken() }))
    }
}

private struct PeopleServiceKey: EnvironmentKey {
    static let defaultValue: PeopleService = UnconfiguredPeopleService()
}

extension EnvironmentValues {
    var peopleService: PeopleService {
        get { self[PeopleServiceKey.self] }
        set { self[PeopleServiceKey.self] = newValue }
    }
}

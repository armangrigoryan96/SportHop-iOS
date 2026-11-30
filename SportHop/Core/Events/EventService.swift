import Foundation
import SwiftUI

/// Event discovery endpoints. Guests may call them; a signed-in session adds member-only
/// fields (avatars, rosters).
protocol EventService: Sendable {
    /// `GET /v1/events?view=list`: 20 events per page, ordered by start time.
    func search(_ query: EventQuery, cursor: String?) async throws -> EventPage
    /// `GET /v1/events?view=map`: same events, at most 200.
    func searchMap(_ query: EventQuery) async throws -> EventMapResult
    /// `GET /v1/events/:id`; also answers for ended and cancelled events (old links).
    func event(id: String) async throws -> EventDetail
    /// `GET /v1/profiles/:id`; signed-in members only.
    func memberProfile(id: String) async throws -> MemberProfile
    /// `GET /v1/profiles/:id/games`: upcoming 20 a page, past 10 a page (ticket 28).
    func memberGames(id: String, when: ProfileGames.When, cursor: String?) async throws -> ProfileGames
}

struct LiveEventService: EventService {
    let client: APIClient

    func search(_ query: EventQuery, cursor: String?) async throws -> EventPage {
        let envelope: APIEnvelope<[EventSummary]> = try await client.get("v1/events", query: query.queryItems(view: .list, cursor: cursor))
        return EventPage(items: envelope.data, nextCursor: envelope.nextCursor)
    }

    func searchMap(_ query: EventQuery) async throws -> EventMapResult {
        let envelope: APIEnvelope<EventMapResult> = try await client.get("v1/events", query: query.queryItems(view: .map))
        return envelope.data
    }

    func event(id: String) async throws -> EventDetail {
        let envelope: APIEnvelope<EventDetail> = try await client.get("v1/events/\(id)")
        return envelope.data
    }

    func memberProfile(id: String) async throws -> MemberProfile {
        let envelope: APIEnvelope<MemberProfile> = try await client.get("v1/profiles/\(id)")
        return envelope.data
    }

    func memberGames(id: String, when: ProfileGames.When, cursor: String?) async throws -> ProfileGames {
        var query = [URLQueryItem(name: "when", value: when.rawValue)]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let envelope: APIEnvelope<[ProfileGames.Game]> = try await client.get("v1/profiles/\(id)/games", query: query)
        return ProfileGames(items: envelope.data, nextCursor: envelope.nextCursor)
    }
}

/// No server: discovery shows an error with retry rather than made-up events.
struct UnconfiguredEventService: EventService {
    func search(_ query: EventQuery, cursor: String?) async throws -> EventPage { throw APIError.notConfigured }
    func searchMap(_ query: EventQuery) async throws -> EventMapResult { throw APIError.notConfigured }
    func event(id: String) async throws -> EventDetail { throw APIError.notConfigured }
    func memberProfile(id: String) async throws -> MemberProfile { throw APIError.notConfigured }
    func memberGames(id: String, when: ProfileGames.When, cursor: String?) async throws -> ProfileGames {
        throw APIError.notConfigured
    }
}

extension AppEnvironment {
    func makeEventService(auth: AuthService) -> EventService {
        guard let apiBaseURL = effectiveAPIBaseURL else { return UnconfiguredEventService() }
        return LiveEventService(client: APIClient(baseURL: apiBaseURL, tokenProvider: { await auth.accessToken() }))
    }
}

private struct EventServiceKey: EnvironmentKey {
    static let defaultValue: EventService = UnconfiguredEventService()
}

extension EnvironmentValues {
    var eventService: EventService {
        get { self[EventServiceKey.self] }
        set { self[EventServiceKey.self] = newValue }
    }
}

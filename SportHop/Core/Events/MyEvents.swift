import Foundation
import SwiftUI

/// Tabs of My events (`GET /v1/me/events?section=`). The server decides where each event goes, so
/// an event moves to Past at its venue-local end without the app doing time math.
enum MyEventsSection: String, CaseIterable, Codable, Sendable {
    case upcoming, hosting, past
    /// The host's own ended and cancelled events, reached from Hosting.
    case hostedPast = "hosted_past"
}

/// One card of My events. Drafts may miss most fields; everything else is complete.
struct MyEventCard: Codable, Equatable, Identifiable, Sendable {
    enum Role: String, Codable, Sendable {
        case host, participant
    }

    /// Where the event itself stands, from the server's clock.
    enum Phase: String, Codable, Sendable {
        case draft, upcoming, inProgress = "in_progress", ended, cancelled
    }

    /// The private "play again?" question: open after the end, or already answered.
    enum Feedback: String, Codable, Sendable {
        case open, answered
    }

    let id: String
    let title: String?
    let sportID: String?
    let cityID: String?
    let venueName: String?
    let startAt: Date?
    let endAt: Date?
    let timezone: String?
    let priceMinor: Int
    let currency: String?
    let capacity: Int
    /// Accepted members, host included.
    let participantCount: Int
    let role: Role
    /// Nil for drafts.
    let membershipStatus: MembershipStatus?
    let phase: Phase
    /// Host only.
    let requestCount: Int?
    /// Host only: attendance can be marked (seven days after the end).
    let attendanceOpen: Bool?
    /// The caller's own mark from the organizer; nil while unknown.
    let attendance: AttendanceStatus?
    let feedback: Feedback?

    enum CodingKeys: String, CodingKey {
        case id, title, timezone, currency, capacity, role, phase, attendance, feedback
        case sportID = "sport_id"
        case cityID = "city_id"
        case venueName = "venue_name"
        case startAt = "start_at"
        case endAt = "end_at"
        case priceMinor = "price_minor"
        case participantCount = "participant_count"
        case membershipStatus = "membership_status"
        case requestCount = "request_count"
        case attendanceOpen = "attendance_open"
    }

    var isHost: Bool { role == .host }
    var eventTimeZone: TimeZone { timezone.flatMap(TimeZone.init(identifier:)) ?? .gmt }
    var price: Money? { currency.map { Money(minorUnits: priceMinor, currencyCode: $0) } }
}

struct MyEventsPage: Equatable, Sendable {
    let items: [MyEventCard]
    let nextCursor: String?
}

protocol MyEventsService: Sendable {
    func page(_ section: MyEventsSection, cursor: String?) async throws -> MyEventsPage
}

struct LiveMyEventsService: MyEventsService {
    let client: APIClient

    func page(_ section: MyEventsSection, cursor: String?) async throws -> MyEventsPage {
        var query = [URLQueryItem(name: "section", value: section.rawValue)]
        if let cursor { query.append(.init(name: "cursor", value: cursor)) }
        let envelope: APIEnvelope<[MyEventCard]> = try await client.get("v1/me/events", query: query)
        return MyEventsPage(items: envelope.data, nextCursor: envelope.nextCursor)
    }
}

struct UnconfiguredMyEventsService: MyEventsService {
    func page(_ section: MyEventsSection, cursor: String?) async throws -> MyEventsPage { throw APIError.notConfigured }
}

extension AppEnvironment {
    func makeMyEventsService(auth: AuthService) -> MyEventsService {
        guard let apiBaseURL = effectiveAPIBaseURL else { return UnconfiguredMyEventsService() }
        return LiveMyEventsService(client: APIClient(baseURL: apiBaseURL, tokenProvider: { await auth.accessToken() }))
    }
}

private struct MyEventsServiceKey: EnvironmentKey {
    static let defaultValue: MyEventsService = UnconfiguredMyEventsService()
}

extension EnvironmentValues {
    var myEventsService: MyEventsService {
        get { self[MyEventsServiceKey.self] }
        set { self[MyEventsServiceKey.self] = newValue }
    }
}

/// The first page of each tab as last seen online, shown (clearly labeled) while offline. Lives in
/// the account's private cache folder, which signing out removes.
struct MyEventsCache: Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let items: [MyEventCard]
        let savedAt: Date
    }

    var directory: URL = PrivateDataRegistry.privateCacheDirectory

    private func url(_ section: MyEventsSection) -> URL {
        directory.appending(path: "my-events-\(section.rawValue).json")
    }

    func save(_ items: [MyEventCard], for section: MyEventsSection, at date: Date = .now) {
        guard let data = try? JSONEncoder().encode(Entry(items: items, savedAt: date)) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url(section), options: [.atomic, .completeFileProtection])
    }

    func load(_ section: MyEventsSection) -> Entry? {
        guard let data = try? Data(contentsOf: url(section)) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }
}

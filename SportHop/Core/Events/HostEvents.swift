import Foundation
import SwiftUI

/// The host's own view of an event (`GET /v1/events/:id/edit` and every authoring command).
/// Includes the private payment instructions and group link, which only the host and accepted
/// members ever receive.
struct HostEvent: Decodable, Equatable, Identifiable, Sendable {
    struct Venue: Decodable, Equatable, Sendable {
        let id: String?
        let name: String
        let address: String?
        let lat: Double
        let lng: Double
    }

    let id: String
    let status: EventDetail.Status
    let version: Int
    let title: String?
    let description: String?
    let sportID: String?
    let cityID: String?
    let venue: Venue?
    let startAt: Date?
    let endAt: Date?
    let timezone: String?
    let capacity: Int
    let beginnerFriendly: Bool
    let eventLanguages: [String]
    let equipmentNotes: String
    let bookingStatus: EventDetail.BookingStatus
    let paymentMode: EventDetail.PaymentMode
    let priceMinor: Int
    let currency: String?
    let cancellationNote: String
    let waitlistEnabled: Bool
    /// Players take a free place at once; nil from servers before ticket 21 (host approves).
    let autoAccept: Bool?
    /// False: the host organises without playing and takes no place (ticket 22).
    let hostPlays: Bool?
    let paymentInstructions: String
    let externalGroupURL: String?
    /// Accepted members, host included.
    let participantCount: Int
    /// Someone besides the host is accepted: sport, city, venue, times, price and cancellation
    /// terms can no longer change, and capacity can only grow.
    let locked: Bool
    /// False once the event has started or was cancelled.
    let editable: Bool
    let cancelReason: String?

    enum CodingKeys: String, CodingKey {
        case id, status, version, title, description, venue, timezone, capacity, currency, locked, editable
        case sportID = "sport_id"
        case cityID = "city_id"
        case startAt = "start_at"
        case endAt = "end_at"
        case beginnerFriendly = "beginner_friendly"
        case eventLanguages = "event_languages"
        case equipmentNotes = "equipment_notes"
        case bookingStatus = "booking_status"
        case paymentMode = "payment_mode"
        case priceMinor = "price_minor"
        case cancellationNote = "cancellation_note"
        case waitlistEnabled = "waitlist_enabled"
        case autoAccept = "auto_accept"
        case hostPlays = "host_plays"
        case paymentInstructions = "payment_instructions"
        case externalGroupURL = "external_group_url"
        case participantCount = "participant_count"
        case cancelReason = "cancel_reason"
    }

    var isDraft: Bool { status == .draft }
    var eventTimeZone: TimeZone { timezone.flatMap(TimeZone.init(identifier:)) ?? .gmt }
}

/// A venue for the picker: curated (`admin`) or a pin the host placed before (`manual`).
struct Venue: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let address: String
    let source: String
    let lat: Double
    let lng: Double
}

/// Where the event happens: a listed venue, or a pin the host placed with a name and address.
/// Placing a pin never books anything.
enum VenueChoice: Equatable, Sendable {
    case listed(id: String, name: String, address: String?, lat: Double, lng: Double)
    case pin(name: String, address: String, lat: Double, lng: Double)

    var name: String {
        switch self {
        case .listed(_, let name, _, _, _), .pin(let name, _, _, _): name
        }
    }

    var address: String? {
        switch self {
        case .listed(_, _, let address, _, _): address
        case .pin(_, let address, _, _): address
        }
    }

    var lat: Double {
        switch self {
        case .listed(_, _, _, let lat, _), .pin(_, _, let lat, _): lat
        }
    }

    var lng: Double {
        switch self {
        case .listed(_, _, _, _, let lng), .pin(_, _, _, let lng): lng
        }
    }
}

/// Everything the event form edits. Sent whole on every save, so the server always gets one
/// consistent picture; it keeps the rules (limits, locks, currency, time checks).
struct EventDraft: Equatable, Sendable {
    static let titleLimit = CharacterLimit(min: 5, max: 80)
    static let descriptionLimit = CharacterLimit(min: 20, max: 2000)
    static let equipmentLimit = CharacterLimit(min: 0, max: 300)
    static let cancellationLimit = CharacterLimit(min: 0, max: 500)
    static let instructionsLimit = CharacterLimit(min: 0, max: 1000)
    static let capacityRange = 2...50
    static let maxLanguages = 5
    /// Allowed lengths in minutes: 15 minutes to 12 hours.
    static let durations = [15, 30, 45, 60, 90, 120, 150, 180, 240, 300, 360, 480, 720]

    var title = ""
    var description = ""
    var sportID: String?
    var cityID: String?
    var venue: VenueChoice?
    var startAt: Date?
    var durationMinutes = 90
    var capacity = 10
    var beginnerFriendly = false
    var languages: [String] = []
    var equipmentNotes = ""
    var bookingStatus: EventDetail.BookingStatus = .notNeeded
    var paymentMode: EventDetail.PaymentMode = .free
    var priceMinor = 0
    var cancellationNote = ""
    var waitlistEnabled = false
    /// Off: the host accepts each request (ticket 21).
    var autoAccept = true
    var hostPlays = true
    var paymentInstructions = ""
    var groupLink = ""

    var endAt: Date? { startAt.map { $0.addingTimeInterval(TimeInterval(durationMinutes * 60)) } }

    /// Tomorrow at 19:00 in the event city's time.
    static func defaultStart(in timeZone: TimeZone, now: Date = .now) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now
        return calendar.date(bySettingHour: 19, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }

    init() {}

    init(_ event: HostEvent) {
        title = event.title ?? ""
        description = event.description ?? ""
        sportID = event.sportID
        cityID = event.cityID
        if let venue = event.venue {
            self.venue = if let id = venue.id {
                .listed(id: id, name: venue.name, address: venue.address, lat: venue.lat, lng: venue.lng)
            } else {
                .pin(name: venue.name, address: venue.address ?? "", lat: venue.lat, lng: venue.lng)
            }
        }
        startAt = event.startAt
        if let start = event.startAt, let end = event.endAt {
            durationMinutes = Int(end.timeIntervalSince(start) / 60)
        }
        capacity = event.capacity
        beginnerFriendly = event.beginnerFriendly
        languages = event.eventLanguages
        equipmentNotes = event.equipmentNotes
        bookingStatus = event.bookingStatus
        paymentMode = event.paymentMode
        priceMinor = event.priceMinor
        cancellationNote = event.cancellationNote
        waitlistEnabled = event.waitlistEnabled
        autoAccept = event.autoAccept ?? false
        hostPlays = event.hostPlays ?? true
        paymentInstructions = event.paymentInstructions
        groupLink = event.externalGroupURL ?? ""
    }

    /// Same allowlist as the server: https Telegram or WhatsApp group invites, nothing else.
    static func isAllowedGroupLink(_ link: String) -> Bool {
        let link = link.trimmingCharacters(in: .whitespaces)
        return link.isEmpty
            || link.wholeMatch(of: /https:\/\/t\.me\/[A-Za-z0-9_+\/-]+/) != nil
            || link.wholeMatch(of: /https:\/\/chat\.whatsapp\.com\/[A-Za-z0-9_-]+/) != nil
    }

    /// JSON body for `POST /v1/events` and `PATCH /v1/events/:id`. Empty texts go as null or ""
    /// so clearing a field really clears it.
    func payload(expectedVersion: Int? = nil) -> EventPayload {
        EventPayload(draft: self, expectedVersion: expectedVersion)
    }
}

struct EventPayload: Encodable, Equatable, Sendable {
    let draft: EventDraft
    let expectedVersion: Int?

    private enum Keys: String, CodingKey {
        case title, description, venue, capacity
        case sportID = "sport_id"
        case cityID = "city_id"
        case startAt = "start_at"
        case endAt = "end_at"
        case beginnerFriendly = "beginner_friendly"
        case eventLanguages = "event_languages"
        case equipmentNotes = "equipment_notes"
        case bookingStatus = "booking_status"
        case paymentMode = "payment_mode"
        case priceMinor = "price_minor"
        case cancellationNote = "cancellation_note"
        case waitlistEnabled = "waitlist_enabled"
        case autoAccept = "auto_accept"
        case hostPlays = "host_plays"
        case paymentInstructions = "payment_instructions"
        case externalGroupURL = "external_group_url"
        case expectedVersion = "expected_version"
    }

    private enum VenueKeys: String, CodingKey {
        case id, name, address, lat, lng
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        let trimmed = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let orNull = { (text: String) in trimmed(text).isEmpty ? nil : trimmed(text) }
        try container.encode(orNull(draft.title), forKey: .title)
        try container.encode(orNull(draft.description), forKey: .description)
        try container.encode(draft.sportID, forKey: .sportID)
        if let cityID = draft.cityID { try container.encode(cityID, forKey: .cityID) }
        switch draft.venue {
        case nil:
            try container.encodeNil(forKey: .venue)
        case .listed(let id, _, _, _, _):
            var venue = container.nestedContainer(keyedBy: VenueKeys.self, forKey: .venue)
            try venue.encode(id, forKey: .id)
        case .pin(let name, let address, let lat, let lng):
            var venue = container.nestedContainer(keyedBy: VenueKeys.self, forKey: .venue)
            try venue.encode(trimmed(name), forKey: .name)
            try venue.encode(trimmed(address), forKey: .address)
            try venue.encode(lat, forKey: .lat)
            try venue.encode(lng, forKey: .lng)
        }
        try container.encode(draft.startAt, forKey: .startAt)
        try container.encode(draft.endAt, forKey: .endAt)
        try container.encode(draft.capacity, forKey: .capacity)
        try container.encode(draft.beginnerFriendly, forKey: .beginnerFriendly)
        try container.encode(draft.languages, forKey: .eventLanguages)
        try container.encode(trimmed(draft.equipmentNotes), forKey: .equipmentNotes)
        try container.encode(draft.bookingStatus.rawValue, forKey: .bookingStatus)
        try container.encode(draft.paymentMode.rawValue, forKey: .paymentMode)
        try container.encode(draft.paymentMode == .free ? 0 : draft.priceMinor, forKey: .priceMinor)
        try container.encode(trimmed(draft.cancellationNote), forKey: .cancellationNote)
        try container.encode(draft.waitlistEnabled, forKey: .waitlistEnabled)
        try container.encode(draft.autoAccept, forKey: .autoAccept)
        try container.encode(draft.hostPlays, forKey: .hostPlays)
        try container.encode(trimmed(draft.paymentInstructions), forKey: .paymentInstructions)
        try container.encode(orNull(draft.groupLink), forKey: .externalGroupURL)
        if let expectedVersion { try container.encode(expectedVersion, forKey: .expectedVersion) }
    }
}

/// Host commands: drafts, editing, publishing, cancelling, plus the venue list.
protocol HostEventService: Sendable {
    /// `POST /v1/events`; a retry with the same key returns the same draft.
    func create(_ draft: EventDraft, idempotencyKey: UUID) async throws -> HostEvent
    /// `PATCH /v1/events/:id`; 409 `VERSION_CONFLICT` when someone saved in between.
    func update(id: String, _ draft: EventDraft, expectedVersion: Int) async throws -> HostEvent
    func publish(id: String, expectedVersion: Int) async throws -> HostEvent
    func cancel(id: String, reason: String) async throws -> HostEvent
    /// Drafts only.
    func delete(id: String) async throws
    func editable(id: String) async throws -> HostEvent
    /// `POST /v1/events/:id/duplicate`: a new private draft with descriptive fields and venue only.
    func duplicate(id: String, idempotencyKey: UUID) async throws -> HostEvent
    func venues(cityID: String, search: String?) async throws -> [Venue]
}

struct LiveHostEventService: HostEventService {
    let client: APIClient

    private struct PublishBody: Encodable {
        let expectedVersion: Int

        enum CodingKeys: String, CodingKey {
            case expectedVersion = "expected_version"
        }
    }

    private struct CancelBody: Encodable {
        let reason: String
    }

    func create(_ draft: EventDraft, idempotencyKey: UUID) async throws -> HostEvent {
        let envelope: APIEnvelope<HostEvent> = try await client.send(
            "v1/events", method: "POST", body: draft.payload(),
            headers: ["Idempotency-Key": idempotencyKey.uuidString.lowercased()])
        return envelope.data
    }

    func update(id: String, _ draft: EventDraft, expectedVersion: Int) async throws -> HostEvent {
        let envelope: APIEnvelope<HostEvent> = try await client.send(
            "v1/events/\(id)", method: "PATCH", body: draft.payload(expectedVersion: expectedVersion))
        return envelope.data
    }

    func publish(id: String, expectedVersion: Int) async throws -> HostEvent {
        let envelope: APIEnvelope<HostEvent> = try await client.post(
            "v1/events/\(id)/publish", body: PublishBody(expectedVersion: expectedVersion))
        return envelope.data
    }

    func cancel(id: String, reason: String) async throws -> HostEvent {
        let envelope: APIEnvelope<HostEvent> = try await client.post("v1/events/\(id)/cancel", body: CancelBody(reason: reason))
        return envelope.data
    }

    func delete(id: String) async throws {
        let _: APIEnvelope<IgnoredData> = try await client.send("v1/events/\(id)", method: "DELETE")
    }

    func editable(id: String) async throws -> HostEvent {
        let envelope: APIEnvelope<HostEvent> = try await client.get("v1/events/\(id)/edit")
        return envelope.data
    }

    func duplicate(id: String, idempotencyKey: UUID) async throws -> HostEvent {
        let envelope: APIEnvelope<HostEvent> = try await client.send(
            "v1/events/\(id)/duplicate", method: "POST", body: [String: String](),
            headers: ["Idempotency-Key": idempotencyKey.uuidString.lowercased()])
        return envelope.data
    }

    func venues(cityID: String, search: String?) async throws -> [Venue] {
        var query = [URLQueryItem(name: "city_id", value: cityID)]
        if let search, !search.isEmpty { query.append(.init(name: "q", value: search)) }
        let envelope: APIEnvelope<[Venue]> = try await client.get("v1/venues", query: query)
        return envelope.data
    }
}

struct UnconfiguredHostEventService: HostEventService {
    func create(_ draft: EventDraft, idempotencyKey: UUID) async throws -> HostEvent { throw APIError.notConfigured }
    func update(id: String, _ draft: EventDraft, expectedVersion: Int) async throws -> HostEvent { throw APIError.notConfigured }
    func publish(id: String, expectedVersion: Int) async throws -> HostEvent { throw APIError.notConfigured }
    func cancel(id: String, reason: String) async throws -> HostEvent { throw APIError.notConfigured }
    func delete(id: String) async throws { throw APIError.notConfigured }
    func editable(id: String) async throws -> HostEvent { throw APIError.notConfigured }
    func duplicate(id: String, idempotencyKey: UUID) async throws -> HostEvent { throw APIError.notConfigured }
    func venues(cityID: String, search: String?) async throws -> [Venue] { throw APIError.notConfigured }
}

extension AppEnvironment {
    func makeHostEventService(auth: AuthService) -> HostEventService {
        guard let apiBaseURL = effectiveAPIBaseURL else { return UnconfiguredHostEventService() }
        return LiveHostEventService(client: APIClient(baseURL: apiBaseURL, tokenProvider: { await auth.accessToken() }))
    }
}

private struct HostEventServiceKey: EnvironmentKey {
    static let defaultValue: HostEventService = UnconfiguredHostEventService()
}

extension EnvironmentValues {
    var hostEventService: HostEventService {
        get { self[HostEventServiceKey.self] }
        set { self[HostEventServiceKey.self] = newValue }
    }
}

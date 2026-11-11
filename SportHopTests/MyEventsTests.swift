import Foundation
@testable import SportHop
import Testing

@MainActor
struct MyEventsTests {
    static let pastJSON = """
    {"data":[{"id":"e1","title":"Sunday football","sport_id":"football","city_id":"tbilisi",
    "venue_name":"Vake Park pitch","venue_address":"Chavchavadze Ave","location":{"lat":41.71,"lng":44.75},
    "start_at":"2026-11-10T15:00:00+00:00","end_at":"2026-11-10T17:00:00+00:00","timezone":"Asia/Tbilisi",
    "beginner_friendly":false,"event_languages":["en"],"price_minor":1500,"currency":"GEL","payment_mode":"pay_organizer",
    "booking_status":"host_reserved","capacity":6,"waitlist_enabled":false,"status":"completed","participant_count":3,
    "spots_left":3,"role":"participant","membership_status":"accepted","phase":"ended","cancelled_at":null,
    "updated_at":"2026-11-10T17:00:00.12345+00:00","request_count":null,"attendance_open":null,
    "attendance":"no_show","feedback":"open"}],"next_cursor":"abc"}
    """

    static let draftJSON = """
    {"data":[{"id":"d1","title":null,"sport_id":null,"city_id":"tbilisi","venue_name":null,"venue_address":null,
    "location":{"lat":null,"lng":null},"start_at":null,"end_at":null,"timezone":"Asia/Tbilisi","beginner_friendly":false,
    "event_languages":[],"price_minor":0,"currency":"GEL","payment_mode":"free","booking_status":"not_needed",
    "capacity":10,"waitlist_enabled":false,"status":"draft","participant_count":0,"spots_left":10,"role":"host",
    "membership_status":null,"phase":"draft","cancelled_at":null,"updated_at":"2026-11-11T10:00:00+00:00",
    "request_count":0,"attendance_open":false,"attendance":null,"feedback":null}]}
    """

    private static func cards(_ json: String) throws -> APIEnvelope<[MyEventCard]> {
        try APIClient.decoder.decode(APIEnvelope<[MyEventCard]>.self, from: Data(json.utf8))
    }

    private static func card(_ json: String = pastJSON, replacing old: String = "", with new: String = "") throws -> MyEventCard {
        try cards(old.isEmpty ? json : json.replacingOccurrences(of: old, with: new)).data[0]
    }

    @Test func decodesCardsAndCursor() throws {
        let page = try Self.cards(Self.pastJSON)
        let card = page.data[0]
        #expect(page.nextCursor == "abc")
        #expect(card.phase == .ended && card.membershipStatus == .accepted && card.role == .participant)
        #expect(card.attendance == .noShow && card.feedback == .open)
        #expect(card.price == Money(minorUnits: 1500, currencyCode: "GEL"))
        #expect(card.eventTimeZone.identifier == "Asia/Tbilisi")
    }

    @Test func decodesIncompleteDrafts() throws {
        let draft = try Self.card(Self.draftJSON)
        #expect(draft.phase == .draft && draft.isHost && draft.title == nil && draft.startAt == nil)
        #expect(MyEventStatusBadge.text(draft) == "Draft")
    }

    @Test func statusShowsWhyAnEventIsHistory() throws {
        #expect(MyEventStatusBadge.text(try Self.card()) == "Ended")
        #expect(MyEventStatusBadge.text(try Self.card(replacing: #""phase":"ended""#, with: #""phase":"cancelled""#)) == "Cancelled")
        #expect(MyEventStatusBadge.text(try Self.card(replacing: #""membership_status":"accepted","phase":"ended""#,
                                                     with: #""membership_status":"left","phase":"upcoming""#)) == "You left")
        #expect(MyEventStatusBadge.text(try Self.card(replacing: #""membership_status":"accepted","phase":"ended""#,
                                                     with: #""membership_status":"waitlisted","phase":"upcoming""#)) == "On the waitlist")
    }

    @Test func detailsCarryAttendanceAndTheQuestion() throws {
        let json = EventDetailDecodingTests.guestJSON
            .replacingOccurrences(of: #""viewer":{"action":"sign_in","membership_status":null}"#, with: """
            "viewer":{"action":"ended","membership_status":"accepted","payment_status":null,"request_count":null,\
            "attendance_open":null,"attendance":"no_show","feedback":"open"}
            """)
        let event = try APIClient.decoder.decode(APIEnvelope<EventDetail>.self, from: Data(json.utf8)).data
        #expect(event.viewer.attendance == .noShow && event.viewer.feedback == .open && !event.viewer.isHost)
        #expect(ManageMembersView.attendanceTitle(.noShow) == "No-show")
    }

    @Test func feedbackAnswersUseTheServerWords() throws {
        let encoded = try JSONEncoder().encode([FeedbackAnswer.yes, .notAgain, .skip])
        #expect(String(bytes: encoded, encoding: .utf8) == #"["yes","no","skip"]"#)
    }

    @Test func configNamesSurviveAnOfflineStart() async throws {
        let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let online = ConfigStore(service: MockConfigService(delay: .zero), cacheURL: file)
        await online.load()
        #expect(online.config != nil && !online.isFromCache)

        let offline = ConfigStore(service: FailingConfigService(), cacheURL: file)
        await offline.load()
        #expect(offline.config == online.config && offline.isFromCache)
    }

    @Test func cacheRoundTripsInItsFolder() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = MyEventsCache(directory: folder)
        #expect(cache.load(.past) == nil)
        let items = try Self.cards(Self.pastJSON).data
        cache.save(items, for: .past, at: Date(timeIntervalSince1970: 1000))
        #expect(cache.load(.past) == .init(items: items, savedAt: Date(timeIntervalSince1970: 1000)))
        #expect(cache.load(.upcoming) == nil)
    }

    @Test func offlineShowsTheSavedCopyLabeled() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let items = try Self.cards(Self.pastJSON).data
        let model = MyEventsModel(cache: MyEventsCache(directory: folder))
        await model.load(.past, StubMyEventsService(result: .success(.init(items: items, nextCursor: nil))))
        #expect(model.tab(.past).items == items && model.tab(.past).cachedAt == nil)

        let offline = MyEventsModel(cache: MyEventsCache(directory: folder))
        await offline.load(.past, StubMyEventsService(result: .failure(URLError(.notConnectedToInternet))))
        #expect(offline.tab(.past).items == items && offline.tab(.past).cachedAt != nil)

        await offline.load(.upcoming, StubMyEventsService(result: .failure(URLError(.notConnectedToInternet))))
        #expect(offline.tab(.upcoming).failed)
    }

    @Test func nextPageAppendsWithoutDuplicates() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try Self.cards(Self.pastJSON).data
        let second = try Self.cards(Self.draftJSON).data
        let model = MyEventsModel(cache: MyEventsCache(directory: folder))
        await model.load(.past, StubMyEventsService(result: .success(.init(items: first, nextCursor: "abc"))))
        await model.loadMore(.past, StubMyEventsService(result: .success(.init(items: first + second, nextCursor: nil))))
        #expect(model.tab(.past).items.map(\.id) == ["e1", "d1"] && model.tab(.past).nextCursor == nil)
    }
}

private struct StubMyEventsService: MyEventsService {
    let result: Result<MyEventsPage, Error>

    func page(_ section: MyEventsSection, cursor: String?) async throws -> MyEventsPage { try result.get() }
}

private struct FailingConfigService: ConfigService {
    func fetchConfig() async throws -> AppConfig { throw URLError(.notConnectedToInternet) }
}

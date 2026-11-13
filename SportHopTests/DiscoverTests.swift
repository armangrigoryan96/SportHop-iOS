import CoreLocation
import Foundation
@testable import SportHop
import Testing

/// Records queries and answers with fixed results.
private actor RecordingEventService: EventService {
    private(set) var listQueries: [EventQuery] = []
    private(set) var mapQueries: [EventQuery] = []
    var failing = false
    var capped = false

    func setFailing(_ value: Bool) { failing = value }
    func setCapped(_ value: Bool) { capped = value }

    func search(_ query: EventQuery, cursor: String?) async throws -> EventPage {
        listQueries.append(query)
        if failing { throw APIError.temporarilyUnavailable }
        return EventPage(items: [], nextCursor: nil)
    }

    func searchMap(_ query: EventQuery) async throws -> EventMapResult {
        mapQueries.append(query)
        if failing { throw APIError.temporarilyUnavailable }
        return EventMapResult(items: [], capped: capped)
    }

    func event(id: String) async throws -> EventDetail { throw APIError.notFound }
    func memberProfile(id: String) async throws -> MemberProfile { throw APIError.notFound }
}

@MainActor
private final class StubLocation: LocationProvider {
    var result: Result<CLLocationCoordinate2D, LocationFailure>
    var isAuthorized: Bool { (try? result.get()) != nil }

    init(_ result: Result<CLLocationCoordinate2D, LocationFailure>) { self.result = result }

    func currentLocation() async throws -> CLLocationCoordinate2D { try result.get() }
}

struct EventQueryTests {
    private func dict(_ items: [URLQueryItem]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test func listAndMapSendTheSameFilters() {
        var query = EventQuery(cityID: "tbilisi")
        query.filters = EventFilters(sportIDs: ["tennis", "football"], fromDay: "2026-11-10", toDay: "2026-11-20",
                                     beginnerOnly: true, language: "ru", price: .paid, availableOnly: true)
        query.bounds = MapBounds(centerLat: 41.7, centerLng: 44.8, latSpan: 0.1, lngSpan: 0.1)
        var list = dict(query.queryItems(view: .list, cursor: "abc"))
        var map = dict(query.queryItems(view: .map))
        #expect(list["view"] == "list" && list["cursor"] == "abc" && map["view"] == "map" && map["cursor"] == nil)
        list["view"] = nil; list["cursor"] = nil; map["view"] = nil
        #expect(list == map)
        #expect(list["sport"] == "football,tennis")
        #expect(list["beginner"] == "true" && list["available"] == "true" && list["price"] == "paid")
        #expect(list["from"] == "2026-11-10" && list["to"] == "2026-11-20" && list["language"] == "ru")
        #expect(list["bbox"]?.split(separator: ",").count == 4)
    }

    @Test func defaultsSendOnlyTheCity() {
        #expect(dict(EventQuery(cityID: "yerevan").queryItems(view: .list)) == ["city": "yerevan", "view": "list"])
    }

    @Test func distanceReplacesTheMapArea() {
        var query = EventQuery(cityID: "tbilisi")
        query.filters.radiusKm = 5
        query.near = .init(lat: 41.7, lng: 44.8)
        query.bounds = MapBounds(centerLat: 41.7, centerLng: 44.8, latSpan: 0.1, lngSpan: 0.1)
        let items = dict(query.queryItems(view: .map))
        #expect(items["radius_km"] == "5" && items["lat"] == "41.7" && items["bbox"] == nil)
    }

    @Test func mapBoundsAreTrimmedToWhatTheServerAccepts() {
        let bounds = MapBounds(centerLat: 41.7, centerLng: 44.8, latSpan: 10, lngSpan: 3)
        #expect(abs((bounds.maxLat - bounds.minLat) - MapBounds.maxSpan) < 1e-9)
        #expect(abs((bounds.maxLng - bounds.minLng) - MapBounds.maxSpan) < 1e-9)
    }

    @Test func dayFormatRoundTrips() {
        let date = DayFormat.date(from: "2026-03-09")!
        #expect(DayFormat.string(from: date) == "2026-03-09")
    }
}

struct EventSummaryDecodingTests {
    /// Shape of a real `GET /v1/events` answer (PostgreSQL timestamps, with and without fractions).
    static let json = """
    {"data": [{"id": "632d9959-eeae-44d5-975d-b44f143adb9a", "title": "Doubles at Mtatsminda",
      "sport_id": "tennis", "city_id": "tbilisi", "venue_name": "Mtatsminda courts", "venue_address": "Mtatsminda Park",
      "location": {"lat": 41.6945, "lng": 44.787}, "start_at": "2026-11-11T06:00:00+00:00",
      "end_at": "2026-11-11T08:00:00.123456+00:00", "timezone": "Asia/Tbilisi", "beginner_friendly": false,
      "event_languages": ["en"], "price_minor": 2500, "currency": "GEL", "payment_mode": "pay_at_venue",
      "booking_status": "host_reserved", "capacity": 4, "waitlist_enabled": false, "status": "published",
      "participant_count": 1, "spots_left": 3}],
     "next_cursor": "MTc5"}
    """

    @Test func decodesServerAnswer() throws {
        let envelope = try APIClient.decoder.decode(APIEnvelope<[EventSummary]>.self, from: Data(Self.json.utf8))
        let event = try #require(envelope.data.first)
        #expect(envelope.nextCursor == "MTc5")
        #expect(event.startAt == Date(timeIntervalSince1970: 1_794_376_800))
        #expect(abs(event.endAt.timeIntervalSince(event.startAt) - 7_200.123456) < 0.001)
        #expect(event.price == Money(minorUnits: 2_500, currencyCode: "GEL"))
        #expect(event.avatars == nil, "guest answers have no avatars")
        #expect(event.eventTimeZone.identifier == "Asia/Tbilisi")
    }

    @Test func decodesMemberAvatars() throws {
        let member = Self.json.replacingOccurrences(of: #""spots_left": 3}"#, with:
            #""spots_left": 3, "avatars": [{"photo_id": "p1", "initial": "N"}, {"photo_id": null, "initial": "D"}]}"#)
        let envelope = try APIClient.decoder.decode(APIEnvelope<[EventSummary]>.self, from: Data(member.utf8))
        #expect(envelope.data.first?.avatars == [.init(photoID: "p1", initial: "N"), .init(photoID: nil, initial: "D")])
    }
}

@MainActor
struct DiscoverModelTests {
    private struct Fixture {
        let model: DiscoverModel
        let service: RecordingEventService
        let defaults: UserDefaults
    }

    private func makeFixture(location: StubLocation = StubLocation(.failure(.denied))) -> Fixture {
        let defaults = UserDefaults(suiteName: "discover-tests-\(UUID().uuidString)")!
        let service = RecordingEventService()
        return Fixture(model: DiscoverModel(service: service, location: location, defaults: defaults), service: service, defaults: defaults)
    }

    private func makeModel(location: StubLocation = StubLocation(.failure(.denied))) -> (DiscoverModel, RecordingEventService) {
        let fixture = makeFixture(location: location)
        return (fixture.model, fixture.service)
    }

    @Test func firstRunDefaultsToTbilisiAndRemembersTheCity() async {
        let fixture = makeFixture()
        #expect(fixture.model.cityID == "tbilisi")
        fixture.model.selectCity("yerevan")
        #expect(fixture.defaults.string(forKey: DiscoverModel.cityKey) == "yerevan")
        let reopened = DiscoverModel(service: RecordingEventService(), location: StubLocation(.failure(.denied)),
                                     defaults: fixture.defaults)
        #expect(reopened.cityID == "yerevan")
    }

    @Test func homeCityIsUsedUntilTheMemberPicksOne() async {
        let fixture = makeFixture()
        fixture.model.useHomeCity("yerevan")
        #expect(fixture.model.cityID == "yerevan" && fixture.defaults.string(forKey: DiscoverModel.cityKey) == nil)
        fixture.model.selectCity("tbilisi")
        fixture.model.useHomeCity("yerevan")
        #expect(fixture.model.cityID == "tbilisi")
    }

    @Test func switchingTabsKeepsFiltersAndQueriesMatch() async {
        let (model, service) = makeModel()
        await model.applyFilters(EventFilters(beginnerOnly: true, price: .free))
        model.selectSport("tennis")
        await model.loadIfNeeded()
        model.mode = .list
        await model.loadIfNeeded()
        #expect(model.filters.beginnerOnly && model.filters.sportIDs == ["tennis"])
        let map = await service.mapQueries.last
        let list = await service.listQueries.last
        #expect(map != nil && map == list)
    }

    @Test func cityChangeResetsMapAreaAndDistance() async {
        let (model, service) = makeModel(location: StubLocation(.success(.init(latitude: 41.7, longitude: 44.8))))
        await service.setCapped(true)
        await model.loadIfNeeded()
        model.mapRegionChanged(to: MapBounds(centerLat: 41.7, centerLng: 44.8, latSpan: 0.1, lngSpan: 0.1))
        model.searchPendingArea()
        #expect(model.isAreaSearch)
        model.selectCity("yerevan")
        #expect(model.query.bounds == nil && model.query.near == nil && !model.isAreaSearch)

        await model.applyFilters(EventFilters(beginnerOnly: true, radiusKm: 5))
        #expect(model.isNearSearch)
        model.selectCity("tbilisi")
        #expect(model.query.near == nil && model.filters.radiusKm == nil && model.filters.beginnerOnly)
    }

    @Test func searchThisAreaOnlyWhenTheMapShowsUnsearchedPlaces() async {
        let (model, service) = makeModel()
        await model.loadIfNeeded()
        let area = MapBounds(centerLat: 41.7, centerLng: 44.8, latSpan: 0.1, lngSpan: 0.1)
        model.mapRegionChanged(to: area)
        #expect(model.pendingBounds == nil, "the whole city is already on the map")

        await service.setCapped(true)
        await model.reload()
        model.mapRegionChanged(to: area)
        #expect(model.pendingBounds == area, "capped results may miss events here")
        model.searchPendingArea()
        #expect(model.pendingBounds == nil)

        model.mapRegionChanged(to: MapBounds(centerLat: 41.7, centerLng: 44.8, latSpan: 0.03, lngSpan: 0.03))
        #expect(model.pendingBounds == nil, "zooming in stays inside the searched area")
        model.mapRegionChanged(to: MapBounds(centerLat: 41.705, centerLng: 44.805, latSpan: 0.1, lngSpan: 0.1))
        #expect(model.pendingBounds == nil, "a small drag isn't a new area")
        model.mapRegionChanged(to: MapBounds(centerLat: 41.8, centerLng: 44.8, latSpan: 0.1, lngSpan: 0.1))
        #expect(model.pendingBounds != nil, "panning away offers a new search")
    }

    @Test func deniedLocationFallsBackToTheCity() async {
        let (model, _) = makeModel()
        await model.applyFilters(EventFilters(radiusKm: 10))
        #expect(model.filters.radiusKm == nil && model.query.near == nil)
        #expect(model.locationNotice != nil)
    }

    @Test func failureShowsRetryAndRetryReloads() async {
        let (model, service) = makeModel()
        await service.setFailing(true)
        await model.loadIfNeeded()
        #expect(model.mapPhase == .failed && model.mapItems.isEmpty)
        await service.setFailing(false)
        await model.reload()
        #expect(model.mapPhase == .loaded)
    }
}

struct EventDetailDecodingTests {
    /// Real guest answer from the Dev server (`GET /v1/events/:id` without a session).
    static let guestJSON = """
    {"data":{"id":"1387814f-a875-436f-98fd-e9348d3ef601","host":{"first_name":"Nino"},"title":"Friendly 5-a-side after work",
    "end_at":"2026-11-11T17:00:00+00:00","roster":null,"status":"published","viewer":{"action":"sign_in","membership_status":null},
    "city_id":"tbilisi","version":1,"capacity":10,"currency":"GEL","location":{"lat":41.709,"lng":44.7525},"sport_id":"football",
    "start_at":"2026-11-11T15:00:00+00:00","timezone":"Asia/Tbilisi","spots_left":7,"venue_name":"Vake Park pitch",
    "description":"Friendly 5-a-side after work. Demo event to try Discover: nothing really happens here.","price_minor":0,
    "cancelled_at":null,"payment_mode":"free","venue_address":"Chavchavadze Ave, Vake Park","booking_status":"not_needed",
    "equipment_notes":"","event_languages":["en","ru"],"waitlist_enabled":false,"beginner_friendly":true,
    "cancellation_note":"","participant_count":3}}
    """

    @Test func decodesGuestAnswer() throws {
        let event = try APIClient.decoder.decode(APIEnvelope<EventDetail>.self, from: Data(Self.guestJSON.utf8)).data
        #expect(event.viewer.action == .signIn)
        #expect(event.host.name == "Nino" && event.host.id == nil)
        #expect(event.roster == nil)
        #expect(event.paymentMode == .free && event.bookingStatus == .notNeeded)
        #expect(event.participantCount == 3 && event.spotsLeft == 7)
    }

    @Test func decodesMemberAnswerWithCancelledTimestamp() throws {
        let member = Self.guestJSON
            .replacingOccurrences(of: #""host":{"first_name":"Nino"}"#,
                                  with: #""host":{"id":"h1","display_name":"Nino K","photo_id":null}"#)
            .replacingOccurrences(of: #""roster":null"#,
                                  with: #""roster":[{"user_id":"h1","display_name":"Nino K","photo_id":"p1","role":"host"}]"#)
            .replacingOccurrences(of: #""action":"sign_in""#, with: #""action":"cancelled""#)
            .replacingOccurrences(of: #""cancelled_at":null"#, with: #""cancelled_at":"2026-11-10T12:34:56.789012+00:00""#)
        let event = try APIClient.decoder.decode(APIEnvelope<EventDetail>.self, from: Data(member.utf8)).data
        #expect(event.host.name == "Nino K" && event.host.id == "h1")
        #expect(event.roster?.first?.isHost == true)
        #expect(event.viewer.action == .cancelled)
    }

    @Test func translationIsOfferedOnlyForAnotherLanguage() {
        let ru = Locale(identifier: "ru")
        #expect(TextLanguage.differs("Friendly football after work, all levels welcome", from: ru))
        #expect(!TextLanguage.differs("Дружеский футбол после работы, приходите все", from: ru))
    }
}

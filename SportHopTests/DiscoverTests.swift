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
    func memberGames(id: String, when: ProfileGames.When, cursor: String?) async throws -> ProfileGames {
        throw APIError.notFound
    }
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
        var query = EventQuery()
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

    @Test func noCityIsSentOnlyTheMapArea() {
        let query = EventQuery(bounds: MapBounds(centerLat: 40.18, centerLng: 44.5, latSpan: 0.2, lngSpan: 0.2))
        let items = dict(query.queryItems(view: .list))
        #expect(items["city"] == nil && items["view"] == "list" && items["bbox"] != nil && items.count == 2)
    }

    @Test func distanceReplacesTheMapArea() {
        var query = EventQuery()
        query.filters.radiusKm = 5
        query.near = .init(lat: 41.7, lng: 44.8)
        query.bounds = MapBounds(centerLat: 41.7, centerLng: 44.8, latSpan: 0.1, lngSpan: 0.1)
        let items = dict(query.queryItems(view: .map))
        #expect(items["radius_km"] == "5" && items["lat"] == "41.7" && items["bbox"] == nil)
    }

    @Test func mapBoundsAreTrimmedToWhatTheServerAccepts() {
        let bounds = MapBounds(centerLat: 41.7, centerLng: 44.8, latSpan: 100, lngSpan: 3)
        #expect(abs((bounds.maxLat - bounds.minLat) - MapBounds.maxSpan) < 1e-9)
        #expect(abs((bounds.maxLng - bounds.minLng) - 3) < 1e-9)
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

    /// Ticket 28: a profile game is the same card plus the member's role.
    @Test func decodesProfileGames() throws {
        let host = Self.json.replacingOccurrences(of: #""spots_left": 3}"#, with: #""spots_left": 3, "role": "host"}"#)
        let player = Self.json.replacingOccurrences(of: #""spots_left": 3}"#, with: #""spots_left": 3, "role": "participant"}"#)
        let hosted = try #require(try APIClient.decoder.decode(APIEnvelope<[ProfileGames.Game]>.self, from: Data(host.utf8)).data.first)
        let joined = try #require(try APIClient.decoder.decode(APIEnvelope<[ProfileGames.Game]>.self, from: Data(player.utf8)).data.first)
        #expect(hosted.isHost && !joined.isHost)
        #expect(hosted.event.title == "Doubles at Mtatsminda")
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
    private func makeModel(location: StubLocation = StubLocation(.failure(.denied))) -> (DiscoverModel, RecordingEventService) {
        let service = RecordingEventService()
        return (DiscoverModel(service: service, location: location), service)
    }

    private func city(_ id: String, lat: Double, lng: Double) throws -> City {
        let json = """
        {"id": "\(id)", "names": {"en": "\(id)"}, "country_code": "GE", "timezone": "Asia/Tbilisi", "currency": "GEL",
         "location": {"lat": \(lat), "lng": \(lng)}, "browsing_enabled": true, "publishing_enabled": true}
        """
        return try JSONDecoder().decode(City.self, from: Data(json.utf8))
    }

    @Test func startsOnTbilisiThenTheHomeCityUntilTheMapMoves() throws {
        let (model, _) = makeModel()
        #expect(abs(model.areaCenter!.latitude - 41.7151) < 1e-6)
        model.useHomeCity(try city("yerevan", lat: 40.18, lng: 44.51))
        #expect(abs(model.areaCenter!.latitude - 40.18) < 1e-6 && model.recenterToken == 1)
        model.mapRegionChanged(to: MapBounds(centerLat: 43, centerLng: 41, latSpan: 0.1, lngSpan: 0.1))
        model.useHomeCity(try city("tbilisi", lat: 41.7, lng: 44.8))
        #expect(abs(model.areaCenter!.latitude - 43) < 1e-6, "the map the user moved stays")
    }

    @Test func startsOnTheUserWhenLocationIsAllowed() async {
        let (model, _) = makeModel(location: StubLocation(.success(.init(latitude: 40.18, longitude: 44.51))))
        await model.placeAtUser()
        #expect(abs(model.center.latitude - 40.18) < 1e-6 && abs(model.areaCenter!.latitude - 40.18) < 1e-6)
    }

    @Test func nearestCityIsWithinTheEventRadius() throws {
        let cities = [try city("tbilisi", lat: 41.7151, lng: 44.8271), try city("yerevan", lat: 40.1792, lng: 44.4991)]
        #expect(City.nearest(to: 40.2, 44.52, in: cities, within: City.eventRadiusMeters)?.id == "yerevan")
        #expect(City.nearest(to: 41.69, 44.8, in: cities, within: City.eventRadiusMeters)?.id == "tbilisi")
        #expect(City.nearest(to: 43.0, 41.0, in: cities, within: City.eventRadiusMeters) == nil, "Batumi is not open")
        #expect(City.nearest(to: 43.0, 41.0, in: cities)?.id == "tbilisi", "People use the closest city anyway")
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

    @Test func movingTheMapLoadsGamesThereOnlyWhenNeeded() async {
        let (model, service) = makeModel()
        await model.loadIfNeeded()
        let searched = model.query.bounds!
        model.mapRegionChanged(to: MapBounds(centerLat: searched.centerLat, centerLng: searched.centerLng, latSpan: 0.05, lngSpan: 0.05))
        #expect(model.query.bounds == searched, "zooming in stays inside the searched area")

        model.mapRegionChanged(to: MapBounds(centerLat: 40.18, centerLng: 44.5, latSpan: 0.14, lngSpan: 0.14))
        #expect(model.query.bounds!.contains(MapBounds(centerLat: 40.18, centerLng: 44.5, latSpan: 0.14, lngSpan: 0.14)),
                "panning to Yerevan searches there")
        await model.loadIfNeeded()
        #expect(await service.mapQueries.count == 2)

        await service.setCapped(true)
        await model.reload()
        let capped = model.query.bounds!
        model.mapRegionChanged(to: MapBounds(centerLat: 40.18, centerLng: 44.5, latSpan: 0.05, lngSpan: 0.05))
        #expect(model.query.bounds != capped, "capped results may miss games, so zooming in searches again")
    }

    @Test func distanceSearchIgnoresTheMapAndClearsBackToIt() async {
        let (model, _) = makeModel(location: StubLocation(.success(.init(latitude: 41.7, longitude: 44.8))))
        await model.applyFilters(EventFilters(beginnerOnly: true, radiusKm: 5))
        #expect(model.isNearSearch)
        let bounds = model.query.bounds
        model.mapRegionChanged(to: MapBounds(centerLat: 40.18, centerLng: 44.5, latSpan: 0.1, lngSpan: 0.1))
        #expect(model.query.bounds == bounds)
        model.clearArea()
        #expect(model.query.near == nil && model.filters.radiusKm == nil && model.filters.beginnerOnly && model.query.bounds != nil)
    }

    @Test func deniedLocationFallsBackToTheMapArea() async {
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

    /// Ticket 30: guests get the numbers, members the sides too.
    @Test func decodesScore() throws {
        let scored = Self.guestJSON.replacingOccurrences(
            of: #""participant_count":3"#,
            with: #""participant_count":3,"score":{"sets":[[6,3],[4,6],[7,5]],"winner":"a","side_a":["h1"],"side_b":["u2"]}"#)
        let score = try #require(try APIClient.decoder.decode(APIEnvelope<EventDetail>.self, from: Data(scored.utf8)).data.score)
        #expect(score.text == "6-3 4-6 7-5")
        #expect(score.winner == .sideA && score.sideB == ["u2"])
        let guest = try APIClient.decoder.decode(APIEnvelope<EventDetail>.self, from: Data(Self.guestJSON.utf8)).data
        #expect(guest.score == nil)
    }

    @Test func translationIsOfferedOnlyForAnotherLanguage() {
        let ru = Locale(identifier: "ru")
        #expect(TextLanguage.differs("Friendly football after work, all levels welcome", from: ru))
        #expect(!TextLanguage.differs("Дружеский футбол после работы, приходите все", from: ru))
    }
}

/// Ticket 27: Google and Yandex links point at the event's coordinates (Yandex wants lng,lat).
struct MapAppTests {
    @Test func linksOpenTheAppFirstThenTheWebsite() {
        let place = CLLocationCoordinate2D(latitude: 40.18, longitude: 44.51)
        #expect(MapApp.google.urls(for: place).map(\.absoluteString) == [
            "comgooglemaps://?q=40.18,44.51&center=40.18,44.51&zoom=16",
            "https://www.google.com/maps/search/?api=1&query=40.18,44.51",
        ])
        #expect(MapApp.yandex.urls(for: place).map(\.absoluteString) == [
            "yandexmaps://maps.yandex.ru/?pt=44.51,40.18&z=16&l=map",
            "https://yandex.com/maps/?pt=44.51,40.18&z=16&l=map",
        ])
        #expect(MapApp.apple.urls(for: place).isEmpty)
    }
}

/// Names under the court places: "First L", but a non-name last part stays whole.
struct CourtNameTests {
    @Test func shortensOnlyRealLastNames() {
        #expect(ParticipantsCourt.shortName("Sergei Lebedev") == "Sergei L")
        #expect(ParticipantsCourt.shortName("Ani (demo)") == "Ani (demo)")
        #expect(ParticipantsCourt.shortName("Ani") == "Ani")
    }
}

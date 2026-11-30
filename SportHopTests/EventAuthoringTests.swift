import Foundation
@testable import SportHop
import Testing

/// SC-05 client side: the JSON the form sends, the editor view it reads back, and the small
/// checks that only help the host (the server decides).
struct EventAuthoringTests {
    private func json(_ payload: EventPayload) throws -> [String: Any] {
        let data = try APIClient.encoder.encode(payload)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func payloadSendsEveryFieldWithServerNames() throws {
        var draft = EventDraft()
        draft.title = "  Sunday football  "
        draft.description = "Friendly five-a-side, all levels."
        draft.sportID = "football"
        draft.cityID = "tbilisi"
        draft.venue = .pin(name: " Vake pitch ", address: "Chavchavadze Ave", lat: 41.71, lng: 44.75)
        draft.startAt = Date(timeIntervalSince1970: 1_800_000_000)
        draft.durationMinutes = 90
        draft.languages = ["en", "ru"]
        draft.paymentMode = .payAtVenue
        draft.priceMinor = 1500
        draft.groupLink = "https://t.me/+AbC"

        let body = try json(draft.payload(expectedVersion: 3))
        #expect(body["title"] as? String == "Sunday football")
        #expect(body["sport_id"] as? String == "football")
        #expect(body["start_at"] as? String == "2027-01-15T08:00:00Z")
        #expect(body["end_at"] as? String == "2027-01-15T09:30:00Z")
        #expect(body["payment_mode"] as? String == "pay_at_venue")
        #expect(body["price_minor"] as? Int == 1500)
        #expect(body["event_languages"] as? [String] == ["en", "ru"])
        #expect(body["external_group_url"] as? String == "https://t.me/+AbC")
        #expect(body["expected_version"] as? Int == 3)
        let venue = try #require(body["venue"] as? [String: Any])
        #expect(venue["name"] as? String == "Vake pitch")
        #expect(venue["lat"] as? Double == 41.71)
        #expect(body["currency"] == nil, "currency always comes from the city on the server")
        #expect(body["auto_accept"] as? Bool == true, "players join right away unless the host turns it off")
    }

    @Test func emptyFieldsAreSentAsNullSoTheyClear() throws {
        var draft = EventDraft()
        draft.paymentMode = .free
        draft.priceMinor = 900
        let body = try json(draft.payload())
        #expect(body["title"] is NSNull)
        #expect(body["venue"] is NSNull)
        #expect(body["external_group_url"] is NSNull)
        #expect(body["price_minor"] as? Int == 0, "free is always 0")
        #expect(body["expected_version"] == nil)
    }

    @Test func listedVenueSendsOnlyItsID() throws {
        var draft = EventDraft()
        draft.venue = .listed(id: "v1", name: "Dinamo", address: "Tsereteli 2", lat: 41.7, lng: 44.8)
        let venue = try #require(try json(draft.payload())["venue"] as? [String: Any])
        #expect(venue.keys.sorted() == ["id"])
    }

    @Test func groupLinksMatchTheServerAllowlist() {
        let allowed = ["", "https://t.me/+AbC123", "https://t.me/joinchat/AbC_d-e", "https://chat.whatsapp.com/AbC123"]
        let refused = ["http://t.me/+AbC", "https://t.me.evil.com/+AbC", "https://evil.t.me/+AbC",
                       "https://user:pass@t.me/+AbC", "https://t.me:8443/+AbC", "https://t.me/+AbC?x=1",
                       "https://whatsapp.com/AbC", "https://example.com", "javascript:alert(1)"]
        for link in allowed { #expect(EventDraft.isAllowedGroupLink(link), "\(link)") }
        for link in refused { #expect(!EventDraft.isAllowedGroupLink(link), "\(link)") }
    }

    @Test func editorViewDecodesAndRoundTripsIntoTheForm() throws {
        let data = Data("""
        {"data": {"id": "e1", "status": "published", "version": 4, "title": "Sunday football",
          "description": "Friendly five-a-side, all levels.", "sport_id": "football", "city_id": "tbilisi",
          "venue": {"id": "v1", "name": "Vake pitch", "address": "Chavchavadze Ave", "lat": 41.71, "lng": 44.75},
          "start_at": "2027-01-15T08:00:00+00:00", "end_at": "2027-01-15T10:00:00+00:00", "timezone": "Asia/Tbilisi",
          "capacity": 10, "beginner_friendly": true, "event_languages": ["en"], "equipment_notes": "",
          "booking_status": "host_reserved", "payment_mode": "pay_organizer", "price_minor": 2000, "currency": "GEL",
          "cancellation_note": "", "waitlist_enabled": false, "auto_accept": true, "payment_instructions": "Cash",
          "external_group_type": "telegram", "external_group_url": "https://t.me/+AbC", "participant_count": 2,
          "locked": true, "editable": true, "published_at": "2026-11-10T12:00:00.123+00:00", "cancelled_at": null,
          "cancel_reason": null, "updated_at": "2026-11-10T12:00:00.123+00:00"}}
        """.utf8)
        let event = try APIClient.decoder.decode(APIEnvelope<HostEvent>.self, from: data).data
        #expect(event.locked)
        #expect(event.eventTimeZone.identifier == "Asia/Tbilisi")

        let draft = EventDraft(event)
        #expect(draft.durationMinutes == 120)
        #expect(draft.venue == .listed(id: "v1", name: "Vake pitch", address: "Chavchavadze Ave", lat: 41.71, lng: 44.75))
        #expect(draft.groupLink == "https://t.me/+AbC")
        #expect(draft.paymentMode == .payOrganizer)
        #expect(draft.autoAccept)
    }

    @Test func draftsMayHaveNoVenueOrTimes() throws {
        let data = Data("""
        {"id": "d1", "status": "draft", "version": 1, "title": null, "description": null, "sport_id": null,
         "city_id": "tbilisi", "venue": null, "start_at": null, "end_at": null, "timezone": "Asia/Tbilisi",
         "capacity": 10, "beginner_friendly": false, "event_languages": [], "equipment_notes": "",
         "booking_status": "not_needed", "payment_mode": "free", "price_minor": 0, "currency": "GEL",
         "cancellation_note": "", "waitlist_enabled": false, "payment_instructions": "", "external_group_type": null,
         "external_group_url": null, "participant_count": 0, "locked": false, "editable": true, "cancel_reason": null}
        """.utf8)
        let event = try APIClient.decoder.decode(HostEvent.self, from: data)
        #expect(event.isDraft)
        #expect(EventDraft(event).venue == nil)
        #expect(!EventDraft(event).autoAccept, "an event saved before ticket 21 keeps host approval")
    }

    @Test func priceInputUsesMinorUnits() {
        #expect(PriceInput.minorUnits(from: "15", currency: "GEL") == 1500)
        #expect(PriceInput.minorUnits(from: "15,5", currency: "GEL") == 1550)
        #expect(PriceInput.minorUnits(from: "abc", currency: "GEL") == 0)
        #expect(PriceInput.minorUnits(from: "1.2.3", currency: "GEL") == 0)
        #expect(PriceInput.text(from: 1550, currency: "GEL") == "15.5")
        #expect(PriceInput.text(from: 0, currency: "GEL") == "")
    }

    @Test func defaultStartIsTomorrowEveningInTheCity() throws {
        let tbilisi = try #require(TimeZone(identifier: "Asia/Tbilisi"))
        let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 12:00 in Tbilisi
        let start = EventDraft.defaultStart(in: tbilisi, now: now)
        #expect(start.formatted(Date.ISO8601FormatStyle(timeZone: tbilisi)) == "2027-01-16T19:00:00+0400")
    }
}

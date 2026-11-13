import Foundation
@testable import SportHop
import Testing

/// Pages of people by cursor; records every query.
private actor RecordingPeopleService: PeopleService {
    private(set) var calls: [(PeopleQuery, String?)] = []
    var failure: APIError?

    func setFailure(_ error: APIError?) { failure = error }

    func people(_ query: PeopleQuery, cursor: String?) async throws -> PeoplePage {
        calls.append((query, cursor))
        if let failure { throw failure }
        let ids = cursor == nil ? ["a", "b"] : ["b", "c"]
        return PeoplePage(items: ids.map(Self.person), nextCursor: cursor == nil ? "next" : nil)
    }

    func invite(userID: String, toEvent eventID: String) async throws {}

    static func person(_ id: String) -> PersonSummary {
        PersonSummary(id: id, firstName: id, photoID: nil, sports: [], hereFrom: nil, hereUntil: nil, about: "")
    }
}

struct PeopleContractTests {
    @Test func decodesAPersonWithoutLocation() throws {
        let json = Data("""
        {"data": [{"id": "u1", "first_name": "Ann", "photo_id": "p1", "about": "Hi",
          "sports": [{"id": "football", "level": "advanced"}, {"id": "tennis"}],
          "here_from": null, "here_until": "2026-11-20"}], "next_cursor": "abc"}
        """.utf8)
        let envelope = try APIClient.decoder.decode(APIEnvelope<[PersonSummary]>.self, from: json)
        let person = try #require(envelope.data.first)
        #expect(person.firstName == "Ann" && person.photoID == "p1" && envelope.nextCursor == "abc")
        #expect(person.sports.map(\.skillLevel) == [.advanced, nil])
    }

    @Test func queryOmitsUnsetFilters() {
        #expect(PeopleQuery(cityID: "tbilisi").queryItems(cursor: nil).isEmpty)
        let query = PeopleQuery(cityID: "tbilisi", sportID: "football", level: .beginner, when: .soon)
        let items = Dictionary(uniqueKeysWithValues: query.queryItems(cursor: "c").map { ($0.name, $0.value ?? "") })
        #expect(items == ["cursor": "c", "sport_id": "football", "level": "beginner", "when": "soon"])
    }

    @Test func settingSendsClearedDatesAsNull() throws {
        let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PeopleSetting(visible: true, cityID: "tbilisi")))
        let dict = try #require(body as? [String: Any])
        #expect(dict["visible"] as? Bool == true && dict["city_id"] as? String == "tbilisi")
        #expect(dict["from"] is NSNull && dict["until"] is NSNull)
    }

    @Test func profilePatchClearsALevelWithNull() throws {
        var patch = OnboardingPatch()
        patch.skillLevels = ["football": .beginner, "tennis": nil]
        let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(patch)) as? [String: Any]
        let levels = try #require(body?["skill_levels"] as? [String: Any])
        #expect(levels["football"] as? String == "beginner" && levels["tennis"] is NSNull)
    }

    @Test func meDecodesPeopleAndLevels() throws {
        let json = Data("""
        {"id": "u1", "account_state": "active",
         "onboarding": {"next_step": "done", "age_verified": true, "skipped_steps": [], "profile_missing": []},
         "profile": {"display_name": "Ann", "about": "", "home_city_id": "tbilisi", "neighborhood": null,
           "show_countries_played": false, "sports": ["football"], "languages": ["en"], "countries_played": [],
           "skill_levels": {"football": "intermediate"}},
         "photos": [], "participation": {"ready": true, "missing": [], "photo_review_pending": false},
         "suggested_display_name": null,
         "people": {"visible": true, "city_id": "yerevan", "from": "2026-12-01", "until": null}}
        """.utf8)
        let me = try APIClient.decoder.decode(Me.self, from: json)
        #expect(me.profile.skillLevel(for: "football") == .intermediate)
        #expect(me.people == PeopleSetting(visible: true, cityID: "yerevan", from: "2026-12-01", until: nil))
    }

    @Test func stayPrefersArrivalThenLeavingDate() {
        func person(from: String?, until: String?) -> PersonSummary {
            PersonSummary(id: "u", firstName: "A", photoID: nil, sports: [], hereFrom: from, hereUntil: until, about: "")
        }
        let today = "2026-11-13"
        #expect(person(from: nil, until: nil).stay(today: today) == .hereNow)
        #expect(person(from: "2026-11-13", until: nil).stay(today: today) == .hereNow)
        #expect(person(from: "2026-11-20", until: "2026-11-30").stay(today: today) == .arriving(PersonSummary.day("2026-11-20")!))
        #expect(person(from: "2026-11-01", until: "2026-11-30").stay(today: today) == .hereUntil(PersonSummary.day("2026-11-30")!))
    }
}

@MainActor
struct PeopleModelTests {
    @Test func pagesWithoutRepeatsAndStopsAtTheEnd() async {
        let service = RecordingPeopleService()
        let model = PeopleModel(service: service, cityID: "tbilisi")
        await model.loadIfNeeded()
        #expect(model.phase == .loaded && model.items.map(\.id) == ["a", "b"])
        await model.loadMoreIfNeeded(after: model.items[0])
        #expect(await service.calls.count == 1)
        await model.loadMoreIfNeeded(after: model.items[1])
        #expect(model.items.map(\.id) == ["a", "b", "c"] && model.nextCursor == nil)
        await model.loadMoreIfNeeded(after: model.items[2])
        #expect(await service.calls.count == 2)
    }

    @Test func aFilterReloadsFromTheFirstPageInTheSameCity() async throws {
        let service = RecordingPeopleService()
        let model = PeopleModel(service: service, cityID: "tbilisi")
        await model.loadIfNeeded()
        model.setLevel(.advanced)
        model.setLevel(.advanced)
        try await Task.sleep(for: .milliseconds(50))
        let calls = await service.calls
        #expect(calls.count == 2)
        #expect(calls.last?.0 == PeopleQuery(cityID: "tbilisi", level: .advanced) && calls.last?.1 == nil)
        model.setCity("yerevan")
        try await Task.sleep(for: .milliseconds(50))
        #expect(await service.calls.last?.0 == PeopleQuery(cityID: "yerevan", level: .advanced))
    }

    @Test func failuresExplainWhatToDo() async {
        let service = RecordingPeopleService()
        await service.setFailure(.forbidden(code: "PROFILE_INCOMPLETE"))
        let model = PeopleModel(service: service, cityID: "tbilisi")
        await model.loadIfNeeded()
        #expect(model.phase == .failed("Finish your profile to see people."))
        await service.setFailure(nil)
        await model.loadIfNeeded()
        #expect(model.phase == .loaded)
    }
}

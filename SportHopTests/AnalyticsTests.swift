import Foundation
@testable import SportHop
import Testing

private actor RecordingSink: AnalyticsSink {
    private(set) var batches: [[AnalyticsEvent]] = []
    var shouldFail = false

    func setShouldFail(_ value: Bool) { shouldFail = value }

    func send(_ events: [AnalyticsEvent]) async throws {
        if shouldFail { throw APIError.temporarilyUnavailable }
        batches.append(events)
    }
}

@MainActor
struct AnalyticsTests {
    private let fixedDate = Date(timeIntervalSince1970: 1_794_139_200)

    private func makeAnalytics(_ sink: AnalyticsSink) -> Analytics {
        Analytics(sink: sink, appVersion: "1.2.3", now: { [fixedDate] in fixedDate })
    }

    @Test func payloadContainsOnlyAllowlistedKeys() throws {
        let event = AnalyticsEvent(name: .createEventOpened, cityID: "tbilisi", sportID: "tennis", eventID: "e1",
                                   appVersion: "1.2.3", platform: "ios", timestamp: fixedDate)
        let data = try APIClient.encoder.encode(AnalyticsBatch(events: [event]))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]])
        let keys = Set(try #require(json["events"]?.first).keys)

        let allowlist: Set = ["event_name", "city_id", "sport_id", "event_id", "app_version", "platform", "timestamp"]
        #expect(keys.isSubset(of: allowlist))
        #expect(keys == allowlist)
    }

    @Test func emptyOptionalFieldsAreOmitted() throws {
        let event = AnalyticsEvent(name: .appOpened, appVersion: "1.2.3", platform: "ios", timestamp: fixedDate)
        let json = try #require(JSONSerialization.jsonObject(with: APIClient.encoder.encode(event)) as? [String: Any])
        #expect(Set(json.keys) == ["event_name", "app_version", "platform", "timestamp"])
    }

    @Test func trackStampsVersionPlatformAndTime() {
        let analytics = makeAnalytics(RecordingSink())
        analytics.track(.signInPrompted, cityID: "yerevan")

        #expect(analytics.buffer == [AnalyticsEvent(
            name: .signInPrompted, cityID: "yerevan",
            appVersion: "1.2.3", platform: "ios", timestamp: fixedDate
        )])
    }

    @Test func flushSendsBufferedEventsOnce() async {
        let sink = RecordingSink()
        let analytics = makeAnalytics(sink)
        analytics.track(.appOpened)
        analytics.track(.signInPrompted)

        await analytics.flush()
        await analytics.flush()

        let batches = await sink.batches
        #expect(batches.count == 1)
        #expect(batches.first?.map(\.name) == [.appOpened, .signInPrompted])
        #expect(analytics.buffer.isEmpty)
    }

    @Test func failedFlushKeepsEventsForRetry() async {
        let sink = RecordingSink()
        await sink.setShouldFail(true)
        let analytics = makeAnalytics(sink)
        analytics.track(.appOpened)

        await analytics.flush()
        #expect(analytics.buffer.map(\.name) == [.appOpened])

        await sink.setShouldFail(false)
        await analytics.flush()
        #expect(analytics.buffer.isEmpty)
        #expect(await sink.batches.count == 1)
    }

    @Test func bufferIsCappedDroppingOldestEvents() async {
        let sink = RecordingSink()
        await sink.setShouldFail(true)
        let analytics = makeAnalytics(sink)

        for _ in 0..<(Analytics.bufferLimit + 5) {
            analytics.track(.signInPrompted)
        }
        await analytics.flush()

        #expect(analytics.buffer.count == Analytics.bufferLimit)
    }

    @Test func analyticsContractExampleUsesAllowlistedKeysOnly() throws {
        let bundle = Bundle(for: BundleToken.self)
        let url = try #require(bundle.url(forResource: "v1-analytics-events.example", withExtension: "json"))
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [[String: Any]]])
        let allowlist: Set = ["event_name", "city_id", "sport_id", "event_id", "app_version", "platform", "timestamp"]
        for event in try #require(json["events"]) {
            #expect(Set(event.keys).isSubset(of: allowlist))
        }
    }
}

private final class BundleToken {}

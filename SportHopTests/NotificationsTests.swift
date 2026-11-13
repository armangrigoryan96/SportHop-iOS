import Foundation
@testable import SportHop
import Testing

/// In-memory inbox server with 20-item pages, like the real one.
actor FakeNotificationService: NotificationService {
    var items: [InboxItem] = []
    var failNext = false
    var readCalls: [[String]?] = []
    var devices: [String] = []
    var stored = NotificationSettings(eventUpdates: true, reminders: true, chatMessages: true)

    func seed(_ count: Int) {
        items = (1...count).map { index in
            InboxItem(id: "n\(index)", type: "join_request", createdAt: Date(timeIntervalSince1970: 1_800_000_000 - Double(index)),
                      readAt: nil, event: nil)
        }
    }

    func setFailNext() { failNext = true }

    private func check() throws {
        if failNext { failNext = false; throw APIError.temporarilyUnavailable }
    }

    private var unread: Int { items.filter(\.isUnread).count }

    func inbox(cursor: String?) async throws -> InboxPage {
        try check()
        let start = cursor.flatMap(Int.init) ?? 0
        let page = Array(items.dropFirst(start).prefix(20))
        let next = start + 20 < items.count ? String(start + 20) : nil
        return InboxPage(items: page, nextCursor: next, unreadCount: unread)
    }

    func markRead(ids: [String]?) async throws -> Int {
        try check()
        readCalls.append(ids)
        for index in items.indices where ids?.contains(items[index].id) ?? true { items[index].readAt = items[index].readAt ?? .now }
        return unread
    }

    func settings() async throws -> NotificationSettings { try check(); return stored }

    func updateSettings(_ settings: NotificationSettings) async throws -> NotificationSettings {
        try check()
        stored = settings
        return settings
    }

    func registerDevice(installationID: String, token: String) async throws { devices.append(token) }
}

@MainActor
struct InboxStoreTests {
    @Test func pagesAppendWithoutDuplicates() async {
        let service = FakeNotificationService()
        await service.seed(25)
        let store = InboxStore(service: service)
        await store.refresh()
        #expect(store.items.count == 20)
        #expect(store.unreadCount == 25)
        #expect(store.nextCursor == "20")
        await store.loadMore()
        #expect(store.items.map(\.id) == (1...25).map { "n\($0)" })
        #expect(store.nextCursor == nil)
    }

    @Test func markingOneReadUsesTheServerCount() async {
        let service = FakeNotificationService()
        await service.seed(3)
        let store = InboxStore(service: service)
        await store.refresh()
        await store.markRead(store.items[1])
        #expect(store.unreadCount == 2)
        #expect(!store.items[1].isUnread)
        #expect(await service.readCalls == [["n2"]])
        // Already read: no second call.
        await store.markRead(store.items[1])
        #expect(await service.readCalls.count == 1)
    }

    @Test func readAllFailingPutsTheItemsBack() async {
        let service = FakeNotificationService()
        await service.seed(3)
        let store = InboxStore(service: service)
        await store.refresh()
        await service.setFailNext()
        await store.markAllRead()
        #expect(store.unreadCount == 3)
        #expect(store.items.allSatisfy { $0.isUnread })
        await store.markAllRead()
        #expect(store.unreadCount == 0)
        #expect(await service.readCalls == [nil])
    }

    @Test func aFailedRefreshKeepsWhatIsShown() async {
        let service = FakeNotificationService()
        await service.seed(2)
        let store = InboxStore(service: service)
        await store.refresh()
        await service.setFailNext()
        await store.refresh()
        #expect(store.items.count == 2)
        #expect(!store.failed)
        store.clear()
        #expect(store.items.isEmpty && store.unreadCount == 0 && !store.loaded)
    }

    @Test func firstLoadFailureShowsTheError() async {
        let service = FakeNotificationService()
        await service.setFailNext()
        let store = InboxStore(service: service)
        await store.refresh()
        #expect(store.failed)
    }
}

struct InboxDecodingTests {
    @Test func pageDecodesItemsCursorAndUnreadCount() throws {
        let json = """
        {"data": [{"id": "a1", "type": "chat_activity", "created_at": "2026-11-11T16:00:00.123456+00:00", "read_at": null,
                   "event": {"id": "e1", "title": "Beach volleyball", "sport_id": "volleyball",
                             "start_at": "2026-11-12T15:00:00+00:00", "end_at": "2026-11-12T17:00:00+00:00",
                             "timezone": "Asia/Tbilisi", "status": "published"}},
                  {"id": "a2", "type": "reminder_2h", "created_at": "2026-11-11T15:00:00+00:00",
                   "read_at": "2026-11-11T15:30:00+00:00", "event": null}],
         "next_cursor": "abc", "unread_count": 4}
        """
        let envelope = try APIClient.decoder.decode(APIEnvelope<[InboxItem]>.self, from: Data(json.utf8))
        #expect(envelope.unreadCount == 4)
        #expect(envelope.nextCursor == "abc")
        let chat = try #require(envelope.data.first)
        #expect(chat.isUnread && chat.opensChat)
        #expect(chat.event?.eventTimeZone.identifier == "Asia/Tbilisi")
        #expect(!envelope.data[1].isUnread && envelope.data[1].event == nil && !envelope.data[1].opensChat)
    }

    @Test func settingsUseServerKeys() throws {
        let encoded = try APIClient.encoder.encode(NotificationSettings(eventUpdates: true, reminders: false, chatMessages: true))
        #expect(String(bytes: encoded, encoding: .utf8) == #"{"chat_messages":true,"event_updates":true,"reminders":false}"#)
    }

    /// The worker sends `push.<type>`; iOS shows the key itself if the app lacks it.
    @Test func everyPushTypeHasAText() {
        let types = ["join_request", "request_accepted", "request_declined", "request_expired", "member_removed", "member_left",
                     "waitlist_place_open", "event_cancelled", "event_updated", "payment_updated", "payment_reported",
                     "chat_activity", "reminder_24h", "reminder_2h", "generic"]
        for type in types {
            let text = Bundle.main.localizedString(forKey: "push.\(type)", value: "MISSING", table: nil)
            #expect(text != "MISSING" && !text.hasPrefix("push."), "push.\(type)")
        }
        for (language, text) in [("en", "New messages in your event"), ("ru", "Новые сообщения в вашем событии")] {
            let bundle = Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:))
            #expect(bundle?.localizedString(forKey: "push.chat_activity", value: nil, table: nil) == text, "\(language)")
        }
    }
}

struct DeepLinkTests {
    private let id = "11111111-2222-4333-8444-555555555555"

    @Test func eventAndChatLinksParse() throws {
        #expect(DeepLink(url: try #require(URL(string: "sporthop://events/\(id)"))) == .event(id: id))
        #expect(DeepLink(url: try #require(URL(string: "sporthop://events/\(id)/chat"))) == .chat(eventID: id))
        #expect(DeepLink(url: try #require(URL(string: "SportHop://events/\(id.uppercased())"))) == .event(id: id))
    }

    @Test func anythingElseIsIgnored() throws {
        let rejected = [
            "sporthop://events/not-an-id", "sporthop://events/", "sporthop://profiles/\(id)",
            "sporthop://events/\(id)/members", "sporthop://events/\(id)/chat/extra",
            "https://evil.example/events/\(id)", "com.googleusercontent.apps.123:/oauth2redirect",
        ]
        for text in rejected {
            #expect(DeepLink(url: try #require(URL(string: text))) == nil, "\(text)")
        }
    }

    @Test func pushPayloadsOpenEventOrChat() {
        #expect(DeepLink(eventID: id, type: "chat_activity") == .chat(eventID: id))
        #expect(DeepLink(eventID: id, type: "reminder_2h") == .event(id: id))
        #expect(DeepLink(eventID: "https://evil.example", type: "join_request") == nil)
        #expect(DeepLink(eventID: nil, type: "chat_activity") == nil)
    }

    @MainActor
    @Test func linksWaitUntilTheSessionIsRestored() {
        let router = NotificationRouter()
        router.pending = .event(id: id)
        #expect(router.takePending() == nil)
        router.isReady = true
        #expect(router.takePending() == .event(id: id))
        #expect(router.takePending() == nil)
    }
}

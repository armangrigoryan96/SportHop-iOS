import Foundation
@testable import SportHop
import Testing

/// In-memory chat server: stores by client_message_id like the real one and can fail on demand.
actor FakeChatService: ChatService {
    var stored: [ChatMessage] = []
    var failNext: APIError?
    var failSends: APIError?
    var marked: [Int64] = []
    var requestedMembers: [String?] = []
    private var sequence: Int64 = 0

    func seed(_ count: Int, author: String = "u2") {
        for index in 1...count { stored.append(make("m\(index)", author: author)) }
    }

    func setFailNext(_ error: APIError?) { failNext = error }
    func setFailSends(_ error: APIError?) { failSends = error }

    func make(_ body: String, author: String, clientID: String? = nil) -> ChatMessage {
        sequence += 1
        return ChatMessage(id: "id\(sequence)", sequence: sequence, kind: .user,
                           author: .init(id: author, displayName: author, photoID: nil), mine: author == "me", body: body,
                           removed: false, createdAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(sequence) * 60),
                           clientMessageID: clientID)
    }

    private func check() throws {
        if let failNext { self.failNext = nil; throw failNext }
    }

    func chats() async throws -> [ChatSummary] { [] }

    func messages(eventID: String, memberID: String?, _ request: ChatPageRequest) async throws -> ChatPage {
        try check()
        requestedMembers.append(memberID)
        let size = 30
        switch request {
        case .latest, .before:
            var older = stored
            if case .before(let cursor) = request { older = stored.filter { $0.sequence < cursor } }
            let page = Array(older.suffix(size))
            return ChatPage(messages: page, nextCursor: older.count > size ? page.first?.sequence : nil)
        case .after(let cursor):
            let page = Array(stored.filter { $0.sequence > cursor }.prefix(size))
            return ChatPage(messages: page, nextCursor: page.count == size ? page.last?.sequence : nil)
        }
    }

    func send(eventID: String, memberID: String?, text: String, clientMessageID: String) async throws -> ChatMessage {
        try check()
        if let failSends { throw failSends }
        if let existing = stored.first(where: { $0.clientMessageID == clientMessageID }) { return existing }
        let message = make(text, author: "me", clientID: clientMessageID)
        stored.append(message)
        return message
    }

    func delete(messageID: String) async throws -> ChatMessage {
        try check()
        guard let index = stored.firstIndex(where: { $0.id == messageID }) else { throw APIError.notFound }
        let old = stored[index]
        stored[index] = ChatMessage(id: old.id, sequence: old.sequence, kind: old.kind, author: old.author, mine: old.mine,
                                    body: nil, removed: true, createdAt: old.createdAt, clientMessageID: old.clientMessageID)
        return stored[index]
    }

    func edit(messageID: String, text: String) async throws -> ChatMessage {
        try check()
        guard let index = stored.firstIndex(where: { $0.id == messageID }) else { throw APIError.notFound }
        let old = stored[index]
        stored[index] = ChatMessage(id: old.id, sequence: old.sequence, kind: old.kind, author: old.author, mine: old.mine,
                                    body: text, removed: false, createdAt: old.createdAt, clientMessageID: old.clientMessageID,
                                    edited: true)
        return stored[index]
    }

    func react(messageID: String, emoji: String?) async throws -> ChatMessage {
        try check()
        guard let index = stored.firstIndex(where: { $0.id == messageID }) else { throw APIError.notFound }
        stored[index].reactions = emoji.map { [.init(emoji: $0, count: 1, mine: true)] } ?? []
        return stored[index]
    }

    func hide(messageID: String) async throws {
        try check()
        stored.removeAll { $0.id == messageID }
    }

    func markRead(eventID: String, memberID: String?, through sequence: Int64) async throws { marked.append(sequence) }
    func setMuted(eventID: String, _ muted: Bool) async throws -> Bool { muted }
}

@MainActor
struct ChatTests {
    private static func cache() -> ChatCache {
        ChatCache(directory: FileManager.default.temporaryDirectory.appending(path: "chat-tests-\(UUID().uuidString)"))
    }

    @Test func decodesMessagesTombstonesAndSystemCodes() throws {
        let json = """
        {"data":[{"id":"a","event_id":"e","sequence":7,"kind":"system","mine":false,"body":"event_cancelled","removed":false,
        "created_at":"2026-11-11T10:00:00.123+00:00"},
        {"id":"b","event_id":"e","sequence":8,"kind":"user","author":{"id":"u1","display_name":"Ann","photo_id":null},
        "mine":true,"removed":true,"created_at":"2026-11-11T10:01:00+00:00","client_message_id":"c1"}],"next_cursor":"7"}
        """
        let page = try APIClient.decoder.decode(APIEnvelope<[ChatMessage]>.self, from: Data(json.utf8))
        #expect(page.nextCursor == "7")
        #expect(page.data[0].systemText == "The host cancelled this event." && page.data[0].author == nil)
        #expect(page.data[1].removed && page.data[1].body == nil && page.data[1].clientMessageID == "c1")
    }

    @Test func loadsLatestThenOlderAndMarksRead() async throws {
        let service = FakeChatService()
        await service.seed(65)
        let model = ConversationModel(eventID: "e", service: service, cache: Self.cache())
        await model.refresh()
        #expect(model.messages.map(\.body) == (36...65).map { "m\($0)" })
        #expect(model.hasOlder)
        #expect(await service.marked == [65])
        await model.loadOlder()
        await model.loadOlder()
        #expect(model.messages.count == 65 && !model.hasOlder)
        #expect(model.messages.map(\.sequence) == model.messages.map(\.sequence).sorted())
    }

    @Test func catchUpFetchesTheGapWithoutDuplicates() async throws {
        let service = FakeChatService()
        await service.seed(3)
        let model = ConversationModel(eventID: "e", service: service, cache: Self.cache())
        await model.refresh()
        await service.seed(40, author: "u3")
        await model.catchUp()
        await model.catchUp()
        #expect(model.messages.count == 43)
        #expect(Set(model.messages.map(\.id)).count == 43)
    }

    @Test func failedSendKeepsTheMessageAndRetryNeverDuplicates() async throws {
        let service = FakeChatService()
        let model = ConversationModel(eventID: "e", service: service, cache: Self.cache())
        await model.refresh()
        await service.setFailSends(.temporarilyUnavailable)
        await model.send("See you at 7")
        #expect(model.outgoing.count == 1 && model.outgoing[0].failed)
        #expect(model.sendErrors[model.outgoing[0].id] == "Not sent. Check your connection.")
        await service.setFailSends(nil)
        let id = model.outgoing[0].id
        await model.retry(id)
        await model.retry(id)
        #expect(model.outgoing.isEmpty)
        #expect(model.messages.map(\.body) == ["See you at 7"])
        #expect(await service.stored.count == 1)
    }

    @Test func aStoredCopyReplacesItsPendingMessage() async throws {
        let service = FakeChatService()
        let cache = Self.cache()
        // The app closed while sending; the server had already stored the message.
        await service.insert(await service.make("On my way", author: "me", clientID: "c-1"))
        await service.seed(1)
        cache.save(.init(messages: [], outgoing: [OutgoingMessage(id: "c-1", text: "On my way", createdAt: .now, failed: false)],
                         savedAt: .now), eventID: "e")
        let model = ConversationModel(eventID: "e", service: service, cache: cache)
        #expect(model.outgoing.first?.failed == true)
        await model.refresh()
        #expect(model.outgoing.isEmpty)
        #expect(model.messages.filter { $0.body == "On my way" }.count == 1)
    }

    @Test func losingAccessClearsTheChatOnScreenAndOnDisk() async throws {
        let service = FakeChatService()
        await service.seed(5)
        let cache = Self.cache()
        let model = ConversationModel(eventID: "e", service: service, cache: cache)
        await model.refresh()
        #expect(cache.load(eventID: "e")?.messages.count == 5)
        await service.setFailSends(.notFound)
        await model.send("Still here?")
        #expect(model.status == .unavailable && model.messages.isEmpty && model.outgoing.isEmpty)
        #expect(cache.load(eventID: "e") == nil)
        // Reopening offline shows nothing from before.
        #expect(ConversationModel(eventID: "e", service: service, cache: cache).messages.isEmpty)
    }

    @Test func deletingLeavesATombstone() async throws {
        let service = FakeChatService()
        let model = ConversationModel(eventID: "e", service: service, cache: Self.cache())
        await model.send("Typo")
        let sent = try #require(model.messages.first)
        #expect(await model.delete(sent))
        #expect(model.messages.count == 1 && model.messages[0].removed && model.messages[0].body == nil)
    }

    @Test func deleteForMeRemovesItFromThisViewOnly() async throws {
        let service = FakeChatService()
        await service.seed(3)
        let model = ConversationModel(eventID: "e", service: service, cache: Self.cache())
        await model.refresh()
        let other = model.messages[1]
        #expect(await model.hide(other))
        #expect(!model.messages.contains { $0.id == other.id } && model.messages.count == 2)
        await model.refresh()
        #expect(!model.messages.contains { $0.id == other.id })
    }

    @Test func offlineShowsTheSavedCopy() async throws {
        let service = FakeChatService()
        await service.seed(2)
        let cache = Self.cache()
        let first = ConversationModel(eventID: "e", service: service, cache: cache)
        await first.refresh()
        await service.setFailNext(.temporarilyUnavailable)
        let reopened = ConversationModel(eventID: "e", service: service, cache: cache)
        await reopened.refresh()
        #expect(reopened.status == .ready && reopened.cachedAt != nil && reopened.messages.count == 2)
    }

    @Test func realtimeSignalsUpdateOnlyThisChat() async throws {
        let service = FakeChatService()
        await service.seed(2)
        let model = ConversationModel(eventID: "e", service: service, cache: Self.cache())
        await model.refresh()
        await service.seed(1, author: "u3")
        await model.handle(.message(eventID: "other"))
        #expect(model.messages.count == 2)
        await model.handle(.message(eventID: "e"))
        #expect(model.messages.count == 3)
        await model.handle(.removed(eventID: "e", messageID: model.messages[0].id))
        #expect(model.messages[0].removed && model.messages[0].body == nil)
        await model.handle(.membership(eventID: "other", status: "removed"))
        await model.handle(.membership(eventID: "e", status: "accepted"))
        #expect(model.status == .ready)
        await model.handle(.membership(eventID: "e", status: "removed"))
        #expect(model.status == .unavailable && model.messages.isEmpty)
    }

    @Test func editsAndReactionsReplaceTheMessageInPlace() async throws {
        let service = FakeChatService()
        await service.seed(2)
        let model = ConversationModel(eventID: "e", service: service, cache: Self.cache())
        await model.refresh()
        let first = model.messages[0]
        await model.react(first, emoji: "👍")
        #expect(model.messages[0].myReaction == "👍")
        // The same emoji again takes it back.
        await model.react(model.messages[0], emoji: "👍")
        #expect(model.messages[0].reactions.isEmpty)
        #expect(await model.edit(model.messages[1], text: "changed"))
        #expect(model.messages[1].body == "changed" && model.messages[1].edited && model.messages.count == 2)
        #expect(!(await model.edit(model.messages[1], text: "   ")))
    }

    @Test func changedSignalReloadsAMessageAlreadyOnScreen() async throws {
        let service = FakeChatService()
        await service.seed(3)
        let model = ConversationModel(eventID: "e", service: service, cache: Self.cache())
        await model.refresh()
        _ = try await service.edit(messageID: model.messages[0].id, text: "new text")
        await model.handle(.changed(eventID: "e", sequence: model.messages[0].sequence))
        #expect(model.messages[0].body == "new text" && model.messages.count == 3)
    }

    @Test func privateChatAsksForItsMember() async throws {
        let service = FakeChatService()
        await service.seed(1)
        let model = ConversationModel(eventID: "e", memberID: "ann", service: service, cache: Self.cache())
        await model.refresh()
        #expect(await service.requestedMembers == ["ann"])
    }

    @Test func oldSavedMessagesDecodeWithoutEditsAndReactions() throws {
        let json = #"{"id":"a","sequence":1,"kind":"user","mine":false,"body":"x","removed":false,"created_at":0}"#
        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        #expect(!message.edited && message.reactions.isEmpty)
    }

    @Test func muteComesFromTheServer() async throws {
        let model = ConversationModel(eventID: "e", service: FakeChatService(), cache: Self.cache())
        #expect(!model.muted)
        #expect(await model.setMuted(true))
        #expect(model.muted)
    }

    @Test func groupsByDayAndMarksOnlyWebLinks() {
        let calendar = Calendar(identifier: .gregorian)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func message(_ id: String, _ offset: TimeInterval) -> ChatMessage {
            ChatMessage(id: id, sequence: 1, kind: .user, author: nil, mine: false, body: "x", removed: false,
                        createdAt: base.addingTimeInterval(offset), clientMessageID: nil)
        }
        let days = ChatTimeline.days([message("a", 0), message("b", 60), message("c", 86_400 * 2)], calendar: calendar)
        #expect(days.map { $0.messages.count } == [2, 1])

        let text = ChatTimeline.linked("Map: https://maps.example.com/x <b>bold</b> mailto:a@b.c")
        let links = text.runs.compactMap(\.link)
        #expect(links == [URL(string: "https://maps.example.com/x")!])
        #expect(String(text.characters).contains("<b>bold</b>"))
    }
}

extension FakeChatService {
    func insert(_ message: ChatMessage) { stored.append(message) }
}

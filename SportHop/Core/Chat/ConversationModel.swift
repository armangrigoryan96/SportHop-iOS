import Foundation
import SwiftUI

/// A message typed here and not stored yet. Kept on disk until sent or discarded, so it survives
/// the app closing; every retry goes back to the server, which rechecks membership.
struct OutgoingMessage: Codable, Equatable, Identifiable, Sendable {
    /// Also the `client_message_id`, so a retry never creates a second copy.
    let id: String
    let text: String
    let createdAt: Date
    var failed: Bool
}

/// The chat list and each conversation as last seen online, in the account's private cache folder
/// (removed on sign-out). A conversation is dropped as soon as access ends.
struct ChatCache: Sendable {
    struct Conversation: Codable, Equatable, Sendable {
        var messages: [ChatMessage]
        var outgoing: [OutgoingMessage]
        var savedAt: Date
    }

    struct List: Codable, Equatable, Sendable {
        let chats: [ChatSummary]
        let savedAt: Date
    }

    /// The newest messages kept per chat.
    static let keptMessages = 100

    var directory: URL = PrivateDataRegistry.privateCacheDirectory.appending(path: "chat")

    private func url(_ name: String) -> URL { directory.appending(path: "\(name).json") }

    func saveList(_ chats: [ChatSummary], at date: Date = .now) {
        write(List(chats: chats, savedAt: date), to: url("chats"))
    }

    func loadList() -> List? { read(url("chats")) }

    func save(_ conversation: Conversation, eventID: String) {
        var trimmed = conversation
        trimmed.messages = Array(conversation.messages.suffix(Self.keptMessages))
        write(trimmed, to: url("event-\(eventID)"))
    }

    func load(eventID: String) -> Conversation? { read(url("event-\(eventID)")) }

    func remove(eventID: String) {
        try? FileManager.default.removeItem(at: url("event-\(eventID)"))
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func write<Value: Encodable>(_ value: Value, to url: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    private func read<Value: Decodable>(_ url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }
}

/// One event chat: stored messages by server sequence, local pending ones after them, paging
/// back in time and catching up after a gap. Losing access (404) clears everything at once.
@MainActor
@Observable
final class ConversationModel {
    enum Status: Equatable {
        case loading
        case ready
        /// Removed, left, suspended, or the archive closed: nothing is kept.
        case unavailable
        /// Never loaded and nothing saved.
        case failed
    }

    let eventID: String
    private(set) var status: Status = .loading
    private(set) var messages: [ChatMessage] = []
    private(set) var outgoing: [OutgoingMessage] = []
    /// Why a pending message failed, while this screen is open.
    private(set) var sendErrors: [String: LocalizedStringKey] = [:]
    /// Set while showing the saved copy because the server can't be reached.
    private(set) var cachedAt: Date?
    private(set) var hasOlder = false
    private(set) var isLoadingOlder = false
    /// Stored on the server, so it survives reinstall and sign-in.
    private(set) var muted = false

    @ObservationIgnored private let service: ChatService
    @ObservationIgnored private let cache: ChatCache
    @ObservationIgnored private var olderCursor: Int64?
    @ObservationIgnored private var markedRead: Int64 = 0
    @ObservationIgnored private var isCatchingUp = false

    /// Called when a message fails to send, for the release metrics.
    @ObservationIgnored var onSendFailed: (() -> Void)?

    init(eventID: String, service: ChatService, cache: ChatCache = ChatCache()) {
        self.eventID = eventID
        self.service = service
        self.cache = cache
        if let saved = cache.load(eventID: eventID) {
            messages = saved.messages
            outgoing = saved.outgoing.map { var item = $0; item.failed = true; return item }
            cachedAt = saved.savedAt
            status = .ready
        }
    }

    var lastSequence: Int64 { messages.last?.sequence ?? 0 }

    /// The latest page from the server replaces what is on screen, so deletions and blocks made
    /// meanwhile show the same everywhere.
    func refresh() async {
        do {
            let page = try await service.messages(eventID: eventID, .latest)
            messages = page.messages
            olderCursor = page.nextCursor
            hasOlder = page.nextCursor != nil
            cachedAt = nil
            status = .ready
            dropDelivered()
            save()
            await markRead()
        } catch APIError.notFound {
            becomeUnavailable()
        } catch {
            if status == .loading { status = .failed }
        }
    }

    /// Everything newer than what is on screen (after a reconnect or a realtime signal).
    func catchUp() async {
        guard status == .ready, cachedAt == nil, !isCatchingUp else { return }
        isCatchingUp = true
        defer { isCatchingUp = false }
        do {
            var after = lastSequence
            while true {
                let page = try await service.messages(eventID: eventID, .after(after))
                merge(page.messages)
                guard let next = page.nextCursor, next > after else { break }
                after = next
            }
            dropDelivered()
            save()
            await markRead()
        } catch APIError.notFound {
            becomeUnavailable()
        } catch {
            // The next signal or refresh tries again.
        }
    }

    func loadOlder() async {
        guard let cursor = olderCursor, !isLoadingOlder else { return }
        isLoadingOlder = true
        defer { isLoadingOlder = false }
        do {
            let page = try await service.messages(eventID: eventID, .before(cursor))
            merge(page.messages)
            olderCursor = page.nextCursor
            hasOlder = page.nextCursor != nil
        } catch APIError.notFound {
            becomeUnavailable()
        } catch {
            // Tapping again retries.
        }
    }

    func send(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, text.count <= 2000, status != .unavailable else { return }
        let message = OutgoingMessage(id: UUID().uuidString.lowercased(), text: text, createdAt: .now, failed: false)
        outgoing.append(message)
        save()
        await deliver(message.id)
    }

    func retry(_ id: String) async {
        guard let index = outgoing.firstIndex(where: { $0.id == id }) else { return }
        outgoing[index].failed = false
        sendErrors[id] = nil
        await deliver(id)
    }

    func discard(_ id: String) {
        outgoing.removeAll { $0.id == id }
        sendErrors[id] = nil
        save()
    }

    func loadMuted() async {
        if let chat = try? await service.chats().first(where: { $0.eventID == eventID }) { muted = chat.muted }
    }

    func setMuted(_ value: Bool) async -> Bool {
        do {
            muted = try await service.setMuted(eventID: eventID, value)
            return true
        } catch APIError.notFound {
            becomeUnavailable()
            return false
        } catch {
            return false
        }
    }

    /// Realtime: a message arrived, was deleted, or the caller's own membership changed.
    func handle(_ signal: ChatSignal) async {
        switch signal {
        case .message(let id) where id == eventID: await catchUp()
        case .removed(let id, let messageID) where id == eventID: markRemoved(messageID: messageID)
        case .membership(let id, let status) where id == eventID && status != "accepted": becomeUnavailable()
        case .reconnected: await catchUp()
        default: break
        }
    }

    /// Deletes an own message; it stays in place as a tombstone.
    func delete(_ message: ChatMessage) async -> Bool {
        do {
            let tombstone = try await service.delete(messageID: message.id)
            merge([tombstone])
            save()
            return true
        } catch APIError.notFound {
            becomeUnavailable()
            return false
        } catch {
            return false
        }
    }

    /// Hides a message from this member's view only; others keep seeing it.
    func hide(_ message: ChatMessage) async -> Bool {
        do {
            try await service.hide(messageID: message.id)
            messages.removeAll { $0.id == message.id }
            save()
            return true
        } catch APIError.notFound {
            becomeUnavailable()
            return false
        } catch {
            return false
        }
    }

    /// A realtime signal that a message was deleted.
    func markRemoved(messageID: String) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }), !messages[index].removed else { return }
        let old = messages[index]
        messages[index] = ChatMessage(id: old.id, sequence: old.sequence, kind: old.kind, author: old.author, mine: old.mine,
                                      body: nil, removed: true, createdAt: old.createdAt, clientMessageID: old.clientMessageID)
        save()
    }

    /// Access ended: nothing of this chat stays on the device.
    func becomeUnavailable() {
        status = .unavailable
        messages = []
        outgoing = []
        sendErrors = [:]
        hasOlder = false
        olderCursor = nil
        cache.remove(eventID: eventID)
    }

    private func deliver(_ id: String) async {
        guard let pending = outgoing.first(where: { $0.id == id }) else { return }
        do {
            let stored = try await service.send(eventID: eventID, text: pending.text, clientMessageID: pending.id)
            outgoing.removeAll { $0.id == id }
            merge([stored])
            save()
            // Sending moved the server's read position; keep ours in step.
            markedRead = max(markedRead, stored.sequence)
        } catch APIError.notFound {
            becomeUnavailable()
        } catch {
            if let index = outgoing.firstIndex(where: { $0.id == id }) {
                outgoing[index].failed = true
            }
            sendErrors[id] = ChatMessages.send(error)
            save()
            onSendFailed?()
        }
    }

    private func markRead() async {
        let latest = lastSequence
        guard latest > markedRead else { return }
        markedRead = latest
        try? await service.markRead(eventID: eventID, through: latest)
    }

    /// Adds or replaces by ID, keeping server order.
    private func merge(_ incoming: [ChatMessage]) {
        guard !incoming.isEmpty else { return }
        var byID = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        for message in incoming { byID[message.id] = message }
        messages = byID.values.sorted { $0.sequence < $1.sequence }
    }

    /// A pending message whose stored copy has arrived (e.g. the answer was lost but the message
    /// was saved) is not shown twice.
    private func dropDelivered() {
        let delivered = Set(messages.compactMap(\.clientMessageID))
        outgoing.removeAll { delivered.contains($0.id) }
    }

    private func save() {
        guard status != .unavailable else { return }
        cache.save(.init(messages: messages, outgoing: outgoing, savedAt: cachedAt ?? .now), eventID: eventID)
    }
}

/// The Chat tab's list, with the saved copy while offline.
@MainActor
@Observable
final class ChatListModel {
    private(set) var chats: [ChatSummary] = []
    private(set) var loaded = false
    private(set) var failed = false
    private(set) var cachedAt: Date?
    @ObservationIgnored private let cache: ChatCache

    init(cache: ChatCache = ChatCache()) {
        self.cache = cache
    }

    func load(_ service: ChatService) async {
        do {
            chats = try await service.chats()
            loaded = true
            failed = false
            cachedAt = nil
            cache.saveList(chats)
        } catch {
            if !loaded || cachedAt != nil, let saved = cache.loadList() {
                chats = saved.chats
                loaded = true
                cachedAt = saved.savedAt
            } else if !loaded {
                failed = true
            }
        }
    }

    /// Opening a chat reads it through its latest message.
    func markOpened(_ eventID: String) {
        guard let index = chats.firstIndex(where: { $0.eventID == eventID }) else { return }
        let chat = chats[index]
        chats[index] = ChatSummary(
            eventID: chat.eventID, title: chat.title, sportID: chat.sportID, cityID: chat.cityID, startAt: chat.startAt,
            endAt: chat.endAt, timezone: chat.timezone, phase: chat.phase, role: chat.role, readOnly: chat.readOnly,
            availableUntil: chat.availableUntil, lastActivityAt: chat.lastActivityAt, lastSequence: chat.lastSequence,
            lastReadSequence: chat.lastSequence, unreadCount: 0, muted: chat.muted)
    }
}

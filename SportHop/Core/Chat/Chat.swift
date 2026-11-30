import Foundation
import SwiftUI

/// One row of the Chat tab (`GET /v1/me/chats`). Never carries message text. A private chat between
/// the host and one member has `threadMemberID` and the other person in `peer`.
struct ChatSummary: Codable, Equatable, Identifiable, Sendable {
    let eventID: String
    let title: String
    let sportID: String
    let cityID: String?
    let startAt: Date
    let endAt: Date
    let timezone: String
    let phase: MyEventCard.Phase
    let role: MyEventCard.Role
    /// Ended or cancelled: readable, no new messages.
    let readOnly: Bool
    /// After this the chat closes for everyone.
    let availableUntil: Date
    let lastActivityAt: Date
    let lastSequence: Int64
    var lastReadSequence: Int64
    var unreadCount: Int
    let muted: Bool
    var threadMemberID: String?
    var peer: ChatMessage.Author?

    var id: String { eventID + "/" + (threadMemberID ?? "") }
    var eventTimeZone: TimeZone { TimeZone(identifier: timezone) ?? .gmt }

    enum CodingKeys: String, CodingKey {
        case title, timezone, phase, role, muted
        case eventID = "event_id"
        case sportID = "sport_id"
        case cityID = "city_id"
        case startAt = "start_at"
        case endAt = "end_at"
        case readOnly = "read_only"
        case availableUntil = "available_until"
        case lastActivityAt = "last_activity_at"
        case lastSequence = "last_sequence"
        case lastReadSequence = "last_read_sequence"
        case unreadCount = "unread_count"
        case threadMemberID = "thread_member_id"
        case peer
    }
}

/// A stored message. Text is plain: it is shown as typed, links only after a confirmation.
struct ChatMessage: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case user, system
    }

    struct Author: Codable, Equatable, Sendable {
        let id: String
        let displayName: String
        let photoID: String?

        enum CodingKeys: String, CodingKey {
            case id
            case displayName = "display_name"
            case photoID = "photo_id"
        }
    }

    let id: String
    let sequence: Int64
    let kind: Kind
    /// Nil for system messages and deleted accounts.
    let author: Author?
    let mine: Bool
    /// Nil once deleted (a tombstone).
    let body: String?
    let removed: Bool
    let createdAt: Date
    /// Own messages only: matches a local pending message to its stored copy.
    let clientMessageID: String?
    var edited = false
    /// One entry per emoji, in the order they were first used.
    var reactions: [Reaction] = []

    struct Reaction: Codable, Equatable, Sendable {
        let emoji: String
        let count: Int
        /// The caller's own reaction (one per member).
        let mine: Bool
    }

    /// The reactions members can pick; a double tap gives the first.
    static let reactionChoices = ["👍", "❤️", "😂", "😮", "😢", "🔥", "👏", "👎"]

    var myReaction: String? { reactions.first(where: \.mine)?.emoji }

    enum CodingKeys: String, CodingKey {
        case id, sequence, kind, author, mine, body, removed, edited, reactions
        case createdAt = "created_at"
        case clientMessageID = "client_message_id"
    }

    /// System messages carry a code; the app words them.
    var systemText: LocalizedStringKey? {
        guard kind == .system else { return nil }
        switch body {
        case "event_cancelled": return "The host cancelled this event."
        case "event_time_changed": return "The event time changed. Check the details."
        case "event_venue_changed": return "The venue changed. Check the details."
        default: return "The event was updated."
        }
    }
}

extension ChatMessage {
    /// Saved copies from before edits and reactions have neither field.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        sequence = try container.decode(Int64.self, forKey: .sequence)
        kind = try container.decode(Kind.self, forKey: .kind)
        author = try container.decodeIfPresent(Author.self, forKey: .author)
        mine = try container.decode(Bool.self, forKey: .mine)
        body = try container.decodeIfPresent(String.self, forKey: .body)
        removed = try container.decode(Bool.self, forKey: .removed)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        clientMessageID = try container.decodeIfPresent(String.self, forKey: .clientMessageID)
        edited = try container.decodeIfPresent(Bool.self, forKey: .edited) ?? false
        reactions = try container.decodeIfPresent([Reaction].self, forKey: .reactions) ?? []
    }
}

struct ChatPage: Equatable, Sendable {
    let messages: [ChatMessage]
    let nextCursor: Int64?
}

/// Pages from `GET /v1/events/:id/messages`.
enum ChatPageRequest: Equatable, Sendable {
    case latest
    /// The page just older than this sequence.
    case before(Int64)
    /// Everything newer than this sequence (catching up).
    case after(Int64)
}

/// `memberID` picks the private chat between the host and that member; nil is the event chat.
protocol ChatService: Sendable {
    func chats() async throws -> [ChatSummary]
    func messages(eventID: String, memberID: String?, _ request: ChatPageRequest) async throws -> ChatPage
    func send(eventID: String, memberID: String?, text: String, clientMessageID: String) async throws -> ChatMessage
    func delete(messageID: String) async throws -> ChatMessage
    /// Own messages only, while the chat is writable.
    func edit(messageID: String, text: String) async throws -> ChatMessage
    /// Sets the caller's one reaction; nil removes it.
    func react(messageID: String, emoji: String?) async throws -> ChatMessage
    /// "Delete for me": hidden from the caller's own view on every device.
    func hide(messageID: String) async throws
    func markRead(eventID: String, memberID: String?, through sequence: Int64) async throws
    func setMuted(eventID: String, _ muted: Bool) async throws -> Bool
}

struct LiveChatService: ChatService {
    let client: APIClient

    private struct SendBody: Encodable {
        let text: String
        let clientMessageID: String
        let memberID: String?

        enum CodingKeys: String, CodingKey {
            case text
            case clientMessageID = "client_message_id"
            case memberID = "member_id"
        }
    }

    private struct ReadBody: Encodable {
        let lastReadSequence: Int64
        let memberID: String?

        enum CodingKeys: String, CodingKey {
            case lastReadSequence = "last_read_sequence"
            case memberID = "member_id"
        }
    }

    private struct EditBody: Encodable {
        let text: String
    }

    /// Sends `null` to remove the reaction.
    private struct ReactBody: Encodable {
        let emoji: String?

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(["emoji": emoji])
        }
    }

    private struct MuteBody: Codable {
        let muted: Bool
    }

    func chats() async throws -> [ChatSummary] {
        let envelope: APIEnvelope<[ChatSummary]> = try await client.get("v1/me/chats")
        return envelope.data
    }

    func messages(eventID: String, memberID: String?, _ request: ChatPageRequest) async throws -> ChatPage {
        var query: [URLQueryItem] = switch request {
        case .latest: []
        case .before(let sequence): [URLQueryItem(name: "before", value: String(sequence))]
        case .after(let sequence): [URLQueryItem(name: "after", value: String(sequence))]
        }
        if let memberID { query.append(URLQueryItem(name: "member", value: memberID)) }
        let envelope: APIEnvelope<[ChatMessage]> = try await client.get("v1/events/\(eventID)/messages", query: query)
        return ChatPage(messages: envelope.data, nextCursor: envelope.nextCursor.flatMap { Int64($0) })
    }

    func send(eventID: String, memberID: String?, text: String, clientMessageID: String) async throws -> ChatMessage {
        let envelope: APIEnvelope<ChatMessage> = try await client.post(
            "v1/events/\(eventID)/messages", body: SendBody(text: text, clientMessageID: clientMessageID, memberID: memberID))
        return envelope.data
    }

    func edit(messageID: String, text: String) async throws -> ChatMessage {
        let envelope: APIEnvelope<ChatMessage> = try await client.send(
            "v1/messages/\(messageID)", method: "PATCH", body: EditBody(text: text))
        return envelope.data
    }

    func react(messageID: String, emoji: String?) async throws -> ChatMessage {
        let envelope: APIEnvelope<ChatMessage> = try await client.send(
            "v1/messages/\(messageID)/reaction", method: "PUT", body: ReactBody(emoji: emoji))
        return envelope.data
    }

    func delete(messageID: String) async throws -> ChatMessage {
        let envelope: APIEnvelope<ChatMessage> = try await client.send("v1/messages/\(messageID)", method: "DELETE")
        return envelope.data
    }

    func hide(messageID: String) async throws {
        let _: APIEnvelope<IgnoredData> = try await client.send("v1/messages/\(messageID)/hide", method: "POST")
    }

    func markRead(eventID: String, memberID: String?, through sequence: Int64) async throws {
        let _: APIEnvelope<IgnoredData> = try await client.send(
            "v1/events/\(eventID)/chat-read", method: "PATCH", body: ReadBody(lastReadSequence: sequence, memberID: memberID))
    }

    func setMuted(eventID: String, _ muted: Bool) async throws -> Bool {
        let envelope: APIEnvelope<MuteBody> = try await client.send(
            "v1/events/\(eventID)/chat-mute", method: "PATCH", body: MuteBody(muted: muted))
        return envelope.data.muted
    }
}

struct UnconfiguredChatService: ChatService {
    func chats() async throws -> [ChatSummary] { throw APIError.notConfigured }
    func messages(eventID: String, memberID: String?, _ request: ChatPageRequest) async throws -> ChatPage {
        throw APIError.notConfigured
    }
    func send(eventID: String, memberID: String?, text: String, clientMessageID: String) async throws -> ChatMessage {
        throw APIError.notConfigured
    }
    func delete(messageID: String) async throws -> ChatMessage { throw APIError.notConfigured }
    func edit(messageID: String, text: String) async throws -> ChatMessage { throw APIError.notConfigured }
    func react(messageID: String, emoji: String?) async throws -> ChatMessage { throw APIError.notConfigured }
    func hide(messageID: String) async throws { throw APIError.notConfigured }
    func markRead(eventID: String, memberID: String?, through sequence: Int64) async throws { throw APIError.notConfigured }
    func setMuted(eventID: String, _ muted: Bool) async throws -> Bool { throw APIError.notConfigured }
}

extension AppEnvironment {
    func makeChatService(auth: AuthService) -> ChatService {
        guard let apiBaseURL = effectiveAPIBaseURL else { return UnconfiguredChatService() }
        return LiveChatService(client: APIClient(baseURL: apiBaseURL, tokenProvider: { await auth.accessToken() }))
    }
}

private struct ChatServiceKey: EnvironmentKey {
    static let defaultValue: ChatService = UnconfiguredChatService()
}

extension EnvironmentValues {
    var chatService: ChatService {
        get { self[ChatServiceKey.self] }
        set { self[ChatServiceKey.self] = newValue }
    }
}

/// User-facing texts for chat command errors.
enum ChatMessages {
    static func send(_ error: Error) -> LocalizedStringKey {
        switch error as? APIError {
        case .conflict("CHAT_READ_ONLY"): "This chat is read-only now."
        case .rateLimited: "You're sending messages too fast. Wait a minute."
        case .validation("TEXT_NOT_ALLOWED", _): "Not sent: remove offensive words or spam."
        case .validation: "Messages can be 1–2000 characters."
        case .notFound: "You no longer have access to this chat."
        default: "Not sent. Check your connection."
        }
    }
}

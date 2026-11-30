import Foundation
import SwiftUI

/// One inbox item (`GET /v1/me/notifications`). The server is the record across devices; pushes
/// are only a nudge to look here.
struct InboxItem: Codable, Equatable, Identifiable, Sendable {
    /// Public event fields. Nil when the event is no longer available to the owner.
    struct Event: Codable, Equatable, Sendable {
        let id: String
        let title: String
        let sportID: String
        let startAt: Date
        let endAt: Date
        let timezone: String
        let status: String

        var eventTimeZone: TimeZone { TimeZone(identifier: timezone) ?? .gmt }

        enum CodingKeys: String, CodingKey {
            case id, title, timezone, status
            case sportID = "sport_id"
            case startAt = "start_at"
            case endAt = "end_at"
        }
    }

    let id: String
    let type: String
    let createdAt: Date
    var readAt: Date?
    let event: Event?

    var isUnread: Bool { readAt == nil }
    /// Chat activity opens the conversation; everything else opens the event.
    var opensChat: Bool { type == "chat_activity" }

    enum CodingKeys: String, CodingKey {
        case id, type, event
        case createdAt = "created_at"
        case readAt = "read_at"
    }

    /// The same words as the push (`push.<type>` in the catalog), so lock screen and inbox match.
    var text: LocalizedStringKey {
        switch type {
        case "join_request": "New request to join"
        case "member_joined": "A player joined your event"
        case "request_accepted": "Your request was accepted"
        case "request_declined": "Your request was declined"
        case "request_expired": "Your request expired when the event started"
        case "member_removed": "You were removed from the event"
        case "member_left": "A player left your event"
        case "waitlist_place_open": "A place opened up and someone is on the waitlist"
        case "event_cancelled": "The event was cancelled"
        case "event_updated": "The event details changed"
        case "payment_updated": "The host updated your payment status"
        case "payment_reported": "A player marked their payment as sent"
        case "chat_activity": "New messages in your event"
        case "reminder_24h": "Starts in 24 hours"
        case "reminder_2h": "Starts in 2 hours"
        case "event_invite": "You're invited to a game"
        default: "Event update"
        }
    }

    var systemImage: String {
        switch type {
        case "join_request", "waitlist_place_open", "member_joined": "person.badge.plus"
        case "request_accepted": "checkmark.circle"
        case "request_declined", "request_expired", "member_removed", "member_left": "person.badge.minus"
        case "event_cancelled": "xmark.circle"
        case "payment_updated", "payment_reported": "creditcard"
        case "chat_activity": "bubble.left"
        case "reminder_24h", "reminder_2h": "alarm"
        case "event_invite": "envelope"
        default: "calendar"
        }
    }
}

struct InboxPage: Equatable, Sendable {
    let items: [InboxItem]
    let nextCursor: String?
    let unreadCount: Int
}

/// Which pushes to send. Inbox items are kept either way.
struct NotificationSettings: Codable, Equatable, Sendable {
    var eventUpdates: Bool
    var reminders: Bool
    var chatMessages: Bool

    enum CodingKeys: String, CodingKey {
        case reminders
        case eventUpdates = "event_updates"
        case chatMessages = "chat_messages"
    }
}

protocol NotificationService: Sendable {
    func inbox(cursor: String?) async throws -> InboxPage
    /// Marks these items read, or all of them when `ids` is nil. Returns the unread count left.
    func markRead(ids: [String]?) async throws -> Int
    func settings() async throws -> NotificationSettings
    func updateSettings(_ settings: NotificationSettings) async throws -> NotificationSettings
    func registerDevice(installationID: String, token: String) async throws
}

struct LiveNotificationService: NotificationService {
    let client: APIClient

    private struct ReadBody: Encodable {
        let ids: [String]?
    }

    private struct ReadResult: Decodable {
        let unreadCount: Int

        enum CodingKeys: String, CodingKey {
            case unreadCount = "unread_count"
        }
    }

    private struct DeviceBody: Encodable {
        let installationID: String
        let platform = "ios"
        let token: String

        enum CodingKeys: String, CodingKey {
            case platform, token
            case installationID = "installation_id"
        }
    }

    func inbox(cursor: String?) async throws -> InboxPage {
        let query = cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? []
        let envelope: APIEnvelope<[InboxItem]> = try await client.get("v1/me/notifications", query: query)
        return InboxPage(items: envelope.data, nextCursor: envelope.nextCursor, unreadCount: envelope.unreadCount ?? 0)
    }

    func markRead(ids: [String]?) async throws -> Int {
        let envelope: APIEnvelope<ReadResult> = try await client.send(
            "v1/me/notifications/read", method: "PATCH", body: ReadBody(ids: ids))
        return envelope.data.unreadCount
    }

    func settings() async throws -> NotificationSettings {
        let envelope: APIEnvelope<NotificationSettings> = try await client.get("v1/me/notification-settings")
        return envelope.data
    }

    func updateSettings(_ settings: NotificationSettings) async throws -> NotificationSettings {
        let envelope: APIEnvelope<NotificationSettings> = try await client.send(
            "v1/me/notification-settings", method: "PATCH", body: settings)
        return envelope.data
    }

    func registerDevice(installationID: String, token: String) async throws {
        let _: APIEnvelope<IgnoredData> = try await client.post(
            "v1/me/devices", body: DeviceBody(installationID: installationID, token: token))
    }
}

struct UnconfiguredNotificationService: NotificationService {
    func inbox(cursor: String?) async throws -> InboxPage { throw APIError.notConfigured }
    func markRead(ids: [String]?) async throws -> Int { throw APIError.notConfigured }
    func settings() async throws -> NotificationSettings { throw APIError.notConfigured }
    func updateSettings(_ settings: NotificationSettings) async throws -> NotificationSettings { throw APIError.notConfigured }
    func registerDevice(installationID: String, token: String) async throws { throw APIError.notConfigured }
}

extension AppEnvironment {
    func makeNotificationService(auth: AuthService) -> NotificationService {
        guard let apiBaseURL = effectiveAPIBaseURL else { return UnconfiguredNotificationService() }
        return LiveNotificationService(client: APIClient(baseURL: apiBaseURL, tokenProvider: { await auth.accessToken() }))
    }
}

private struct NotificationServiceKey: EnvironmentKey {
    static let defaultValue: NotificationService = UnconfiguredNotificationService()
}

extension EnvironmentValues {
    var notificationService: NotificationService {
        get { self[NotificationServiceKey.self] }
        set { self[NotificationServiceKey.self] = newValue }
    }
}

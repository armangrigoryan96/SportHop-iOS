import Foundation

/// First-party funnel event names. Add new names here as features land (SC-02…SC-09).
enum AnalyticsEventName: String, Codable, CaseIterable, Sendable {
    case appOpened = "app_opened"
    case signInPrompted = "sign_in_prompted"
    case signInCompleted = "sign_in_completed"
    case createEventOpened = "create_event_opened"
    /// A chat message that failed to send (the server only sees the ones that arrive).
    case messageSendFailed = "message_send_failed"
    /// People in a city (ticket 14): the list shown, and a profile opened from it.
    case peopleListViewed = "people_list_viewed"
    case peopleProfileOpened = "people_profile_opened"
}

/// One funnel event. The type holds ONLY the allowlisted properties from SC-01:
/// event_name, city_id, sport_id, event_id, app_version, platform, timestamp.
/// There is deliberately no free-form property bag, so biographies, chat, payment
/// instructions, DOB, email or coordinates cannot be attached.
///
/// The pseudonymous account ID is not sent by the app: the server derives it from
/// the session token on signed-in requests, so the client can't spoof or leak it.
struct AnalyticsEvent: Encodable, Equatable, Sendable {
    let name: AnalyticsEventName
    var cityID: String?
    var sportID: String?
    var eventID: String?
    let appVersion: String
    let platform: String
    let timestamp: Date

    enum CodingKeys: String, CodingKey {
        case name = "event_name"
        case cityID = "city_id"
        case sportID = "sport_id"
        case eventID = "event_id"
        case appVersion = "app_version"
        case platform
        case timestamp
    }
}

/// Request body for `POST /v1/analytics/events`.
struct AnalyticsBatch: Encodable, Sendable {
    let events: [AnalyticsEvent]
}

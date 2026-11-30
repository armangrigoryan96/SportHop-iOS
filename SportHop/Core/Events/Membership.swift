import Foundation
import SwiftUI

/// Membership states from the server. Requests still open at the start time come back as
/// `expired`.
enum MembershipStatus: String, Codable, Sendable {
    case pending, waitlisted, accepted, declined, removed, left, expired
}

/// Payment coordination, not bank verification: the host confirms what they saw, the participant
/// can say they paid. Attendance is separate and never follows from either.
enum PaymentStatus: String, Codable, Sendable {
    case unconfirmed
    case participantReported = "participant_reported"
    case hostConfirmed = "host_confirmed"
}

/// Host-entered after the event, seen only by the host and the player. Never inferred from
/// acceptance and never a public score.
enum AttendanceStatus: String, Codable, Sendable {
    case unknown, attended
    case noShow = "no_show"
}

/// The private "Would you play with this group again?" answer.
enum FeedbackAnswer: String, Codable, Sendable {
    case yes, skip
    case notAgain = "no"
}

/// Answer of the join commands: the caller's membership and fresh counts.
struct Membership: Decodable, Equatable, Sendable {
    let eventID: String
    let status: MembershipStatus
    let participantCount: Int
    let capacity: Int

    enum CodingKeys: String, CodingKey {
        case status, capacity
        case eventID = "event_id"
        case participantCount = "participant_count"
    }
}

struct PaymentRecord: Decodable, Equatable, Identifiable, Sendable {
    let userID: String
    let status: PaymentStatus
    let updatedAt: Date
    /// "host" or "participant"; nil until someone changes it.
    let updatedBy: String?
    /// Host list only.
    let displayName: String?
    let photoID: String?
    let membershipStatus: MembershipStatus?

    var id: String { userID }

    enum CodingKeys: String, CodingKey {
        case status
        case userID = "user_id"
        case updatedAt = "updated_at"
        case updatedBy = "updated_by"
        case displayName = "display_name"
        case photoID = "photo_id"
        case membershipStatus = "membership_status"
    }
}

/// `GET /v1/events/:id/requests` (host only): open requests with each member's profile preview,
/// pending first, then the waitlist oldest first.
struct JoinRequestList: Decodable, Equatable, Sendable {
    struct Item: Decodable, Equatable, Identifiable, Sendable {
        let userID: String
        let status: MembershipStatus
        let requestNote: String
        let requestedAt: Date
        let displayName: String
        let photoID: String?
        let aboutPreview: String
        let sports: [String]
        let languages: [String]

        var id: String { userID }

        enum CodingKeys: String, CodingKey {
            case status, sports, languages
            case userID = "user_id"
            case requestNote = "request_note"
            case requestedAt = "requested_at"
            case displayName = "display_name"
            case photoID = "photo_id"
            case aboutPreview = "about_preview"
        }
    }

    let capacity: Int
    let participantCount: Int
    let requests: [Item]

    enum CodingKeys: String, CodingKey {
        case capacity, requests
        case participantCount = "participant_count"
    }
}

enum MemberDecision: String, Encodable, Sendable {
    case accept, decline, remove
}

/// Join requests, leaving and payment status (SC-06). Every rule is checked by the server.
protocol MembershipService: Sendable {
    /// `POST /v1/events/:id/requests`; repeating returns the existing request.
    func request(eventID: String, note: String) async throws -> Membership
    /// `POST /v1/events/:id/leave`: withdraw a request or give up a place.
    func leave(eventID: String) async throws -> Membership
    /// `PATCH /v1/events/:id/payments/:user_id` with `participant_reported`, for the caller.
    func reportPaid(eventID: String, userID: String) async throws -> PaymentRecord
    /// `POST /v1/events/:id/feedback`; the first answer stands.
    func answerFeedback(eventID: String, _ answer: FeedbackAnswer) async throws -> FeedbackAnswer
    // Host
    func requests(eventID: String) async throws -> JoinRequestList
    /// `POST /v1/events/:id/members/:user_id/decision`; remove needs a short reason.
    func decide(eventID: String, userID: String, _ decision: MemberDecision, reason: String?) async throws -> Membership
    /// Every record of the event, including members who left (refunds are settled with them).
    func payments(eventID: String) async throws -> [PaymentRecord]
    /// `unconfirmed` or `host_confirmed`.
    func setPayment(eventID: String, userID: String, _ status: PaymentStatus) async throws -> PaymentRecord
    /// `PATCH /v1/events/:id/attendance`, from the end until seven days later.
    func markAttendance(eventID: String, userID: String, _ status: AttendanceStatus) async throws -> AttendanceStatus
    /// `PUT /v1/events/:id/score` (ticket 30), host only, after the end.
    func setScore(eventID: String, sets: [[Int]], sideA: [String], sideB: [String]) async throws -> EventScore
    /// `DELETE /v1/events/:id/score`.
    func deleteScore(eventID: String) async throws
}

struct LiveMembershipService: MembershipService {
    let client: APIClient

    private struct RequestBody: Encodable {
        let note: String
    }

    private struct PaymentBody: Encodable {
        let status: PaymentStatus
    }

    private struct EmptyBody: Encodable {}

    private struct FeedbackBody: Codable {
        let answer: FeedbackAnswer
    }

    private struct AttendanceBody: Encodable {
        let userID: String
        let attendance: AttendanceStatus

        enum CodingKeys: String, CodingKey {
            case attendance
            case userID = "user_id"
        }
    }

    private struct AttendanceAnswer: Decodable {
        let attendance: AttendanceStatus
    }

    private struct ScoreBody: Encodable {
        let sets: [[Int]]
        let sideA: [String]
        let sideB: [String]

        enum CodingKeys: String, CodingKey {
            case sets
            case sideA = "side_a"
            case sideB = "side_b"
        }
    }

    private struct DecisionBody: Encodable {
        let decision: MemberDecision
        let reason: String?
    }

    func request(eventID: String, note: String) async throws -> Membership {
        let envelope: APIEnvelope<Membership> = try await client.post("v1/events/\(eventID)/requests", body: RequestBody(note: note))
        return envelope.data
    }

    func leave(eventID: String) async throws -> Membership {
        let envelope: APIEnvelope<Membership> = try await client.post("v1/events/\(eventID)/leave", body: EmptyBody())
        return envelope.data
    }

    func reportPaid(eventID: String, userID: String) async throws -> PaymentRecord {
        let envelope: APIEnvelope<PaymentRecord> = try await client.send(
            "v1/events/\(eventID)/payments/\(userID)", method: "PATCH", body: PaymentBody(status: .participantReported))
        return envelope.data
    }

    func answerFeedback(eventID: String, _ answer: FeedbackAnswer) async throws -> FeedbackAnswer {
        let envelope: APIEnvelope<FeedbackBody> = try await client.post("v1/events/\(eventID)/feedback", body: FeedbackBody(answer: answer))
        return envelope.data.answer
    }

    func markAttendance(eventID: String, userID: String, _ status: AttendanceStatus) async throws -> AttendanceStatus {
        let envelope: APIEnvelope<AttendanceAnswer> = try await client.send(
            "v1/events/\(eventID)/attendance", method: "PATCH", body: AttendanceBody(userID: userID, attendance: status))
        return envelope.data.attendance
    }

    func setScore(eventID: String, sets: [[Int]], sideA: [String], sideB: [String]) async throws -> EventScore {
        let envelope: APIEnvelope<EventScore> = try await client.send(
            "v1/events/\(eventID)/score", method: "PUT", body: ScoreBody(sets: sets, sideA: sideA, sideB: sideB))
        return envelope.data
    }

    func deleteScore(eventID: String) async throws {
        let _: APIEnvelope<EventScore?> = try await client.send("v1/events/\(eventID)/score", method: "DELETE")
    }

    func requests(eventID: String) async throws -> JoinRequestList {
        let envelope: APIEnvelope<JoinRequestList> = try await client.get("v1/events/\(eventID)/requests")
        return envelope.data
    }

    func decide(eventID: String, userID: String, _ decision: MemberDecision, reason: String?) async throws -> Membership {
        let envelope: APIEnvelope<Membership> = try await client.post(
            "v1/events/\(eventID)/members/\(userID)/decision", body: DecisionBody(decision: decision, reason: reason))
        return envelope.data
    }

    func payments(eventID: String) async throws -> [PaymentRecord] {
        let envelope: APIEnvelope<[PaymentRecord]> = try await client.get("v1/events/\(eventID)/payments")
        return envelope.data
    }

    func setPayment(eventID: String, userID: String, _ status: PaymentStatus) async throws -> PaymentRecord {
        let envelope: APIEnvelope<PaymentRecord> = try await client.send(
            "v1/events/\(eventID)/payments/\(userID)", method: "PATCH", body: PaymentBody(status: status))
        return envelope.data
    }
}

struct UnconfiguredMembershipService: MembershipService {
    func request(eventID: String, note: String) async throws -> Membership { throw APIError.notConfigured }
    func leave(eventID: String) async throws -> Membership { throw APIError.notConfigured }
    func reportPaid(eventID: String, userID: String) async throws -> PaymentRecord { throw APIError.notConfigured }
    func requests(eventID: String) async throws -> JoinRequestList { throw APIError.notConfigured }
    func decide(eventID: String, userID: String, _ decision: MemberDecision, reason: String?) async throws -> Membership {
        throw APIError.notConfigured
    }
    func payments(eventID: String) async throws -> [PaymentRecord] { throw APIError.notConfigured }
    func setPayment(eventID: String, userID: String, _ status: PaymentStatus) async throws -> PaymentRecord {
        throw APIError.notConfigured
    }
    func answerFeedback(eventID: String, _ answer: FeedbackAnswer) async throws -> FeedbackAnswer { throw APIError.notConfigured }
    func setScore(eventID: String, sets: [[Int]], sideA: [String], sideB: [String]) async throws -> EventScore {
        throw APIError.notConfigured
    }
    func deleteScore(eventID: String) async throws { throw APIError.notConfigured }
    func markAttendance(eventID: String, userID: String, _ status: AttendanceStatus) async throws -> AttendanceStatus {
        throw APIError.notConfigured
    }
}

extension AppEnvironment {
    func makeMembershipService(auth: AuthService) -> MembershipService {
        guard let apiBaseURL = effectiveAPIBaseURL else { return UnconfiguredMembershipService() }
        return LiveMembershipService(client: APIClient(baseURL: apiBaseURL, tokenProvider: { await auth.accessToken() }))
    }
}

private struct MembershipServiceKey: EnvironmentKey {
    static let defaultValue: MembershipService = UnconfiguredMembershipService()
}

extension EnvironmentValues {
    var membershipService: MembershipService {
        get { self[MembershipServiceKey.self] }
        set { self[MembershipServiceKey.self] = newValue }
    }
}

/// User-facing texts for join command errors.
enum MembershipMessages {
    static func command(_ error: Error) -> LocalizedStringKey {
        switch error as? APIError {
        case .conflict("EVENT_FULL"): "This event is full."
        case .conflict("EVENT_STARTED"): "This event has already started."
        case .conflict("EVENT_CANCELLED"): "This event was cancelled."
        case .conflict("EVENT_ENDED"): "This event is over."
        case .conflict("REQUEST_NOT_ALLOWED"): "You can't request this event."
        case .conflict("PAYMENT_CONFIRMED"): "The organizer has already confirmed your payment."
        case .conflict("NOT_A_MEMBER"): "Only accepted players can do this."
        case .conflict("NOT_A_REQUEST"): "This request is no longer open."
        case .conflict("MEMBER_UNAVAILABLE"): "This player can't join right now."
        case .conflict("EVENT_NOT_ENDED"): "Mark attendance after the event ends."
        case .conflict("ATTENDANCE_CLOSED"): "Attendance can be marked for 7 days after the event."
        case .conflict("FEEDBACK_CLOSED"): "This question is closed."
        case .forbidden("PROFILE_INCOMPLETE"): "Complete your profile to join events."
        case .forbidden("ACCOUNT_NOT_ACTIVE"): "Your account can't do this right now."
        case .validation("TEXT_NOT_ALLOWED", _): "Remove offensive words or spam. If you think this is a mistake, contact support."
        case .validation(_, let fields) where fields["reason"] != nil: "Give a short reason (up to 200 characters)."
        case .validation: "Your introduction can be up to 300 characters."
        case .rateLimited: "You can send up to 30 requests a day."
        case .notFound: "This event isn't available any more."
        case .some(let apiError): AuthMessages.message(for: apiError)
        case nil: "Something went wrong. Please try again."
        }
    }
}

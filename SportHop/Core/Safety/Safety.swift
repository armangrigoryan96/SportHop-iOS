import Foundation
import SwiftUI

/// What a report is about. The server checks the reporter can see it.
struct ReportTarget: Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case user, event, message, photo
    }

    let kind: Kind
    let id: String
}

enum ReportReason: String, Codable, CaseIterable, Identifiable, Sendable {
    case spam, harassment
    case inappropriateContent = "inappropriate_content"
    case misleadingEvent = "misleading_event"
    case paymentDispute = "payment_dispute"
    case other

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .spam: "Spam"
        case .harassment: "Harassment"
        case .inappropriateContent: "Inappropriate content"
        case .misleadingEvent: "Misleading event"
        case .paymentDispute: "Payment dispute"
        case .other: "Something else"
        }
    }
}

/// The member's own report (`GET /v1/me/reports`). Evidence and moderator notes never come back.
struct Report: Codable, Equatable, Identifiable, Sendable {
    enum State: String, Codable, Sendable {
        case open
        case inReview = "in_review"
        case closed
    }

    let id: String
    let targetType: ReportTarget.Kind
    let reason: ReportReason
    let state: State
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id, reason, state
        case targetType = "target_type"
        case createdAt = "created_at"
    }
}

/// `GET /v1/me/blocks` row.
struct BlockedMember: Codable, Equatable, Identifiable, Sendable {
    let userID: String
    let displayName: String

    var id: String { userID }

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case displayName = "display_name"
    }
}

protocol SafetyService: Sendable {
    func report(_ target: ReportTarget, reason: ReportReason, explanation: String) async throws -> Report
    func myReports() async throws -> [Report]
    /// Returns how many of the other member's upcoming events the user left.
    func block(userID: String) async throws -> Int
    func unblock(userID: String) async throws
    func blockedMembers() async throws -> [BlockedMember]
}

struct LiveSafetyService: SafetyService {
    let client: APIClient

    private struct ReportBody: Encodable {
        let targetType: ReportTarget.Kind
        let targetID: String
        let reason: ReportReason
        let explanation: String

        enum CodingKeys: String, CodingKey {
            case reason, explanation
            case targetType = "target_type"
            case targetID = "target_id"
        }
    }

    private struct BlockResult: Decodable {
        let leftEvents: Int

        enum CodingKeys: String, CodingKey {
            case leftEvents = "left_events"
        }
    }

    func report(_ target: ReportTarget, reason: ReportReason, explanation: String) async throws -> Report {
        let envelope: APIEnvelope<Report> = try await client.post("v1/reports", body: ReportBody(
            targetType: target.kind, targetID: target.id, reason: reason, explanation: explanation))
        return envelope.data
    }

    func myReports() async throws -> [Report] {
        let envelope: APIEnvelope<[Report]> = try await client.get("v1/me/reports")
        return envelope.data
    }

    func block(userID: String) async throws -> Int {
        let envelope: APIEnvelope<BlockResult> = try await client.send("v1/me/blocks/\(userID)", method: "POST")
        return envelope.data.leftEvents
    }

    func unblock(userID: String) async throws {
        let _: APIEnvelope<IgnoredData> = try await client.send("v1/me/blocks/\(userID)", method: "DELETE")
    }

    func blockedMembers() async throws -> [BlockedMember] {
        let envelope: APIEnvelope<[BlockedMember]> = try await client.get("v1/me/blocks")
        return envelope.data
    }
}

struct UnconfiguredSafetyService: SafetyService {
    func report(_ target: ReportTarget, reason: ReportReason, explanation: String) async throws -> Report {
        throw APIError.notConfigured
    }
    func myReports() async throws -> [Report] { throw APIError.notConfigured }
    func block(userID: String) async throws -> Int { throw APIError.notConfigured }
    func unblock(userID: String) async throws { throw APIError.notConfigured }
    func blockedMembers() async throws -> [BlockedMember] { throw APIError.notConfigured }
}

extension Notification.Name {
    /// Posted after a block or unblock succeeds, so lists showing the other member's events reload.
    static let blocksChanged = Notification.Name("SportHop.blocksChanged")
}

extension AppEnvironment {
    func makeSafetyService(auth: AuthService) -> SafetyService {
        guard let apiBaseURL = effectiveAPIBaseURL else { return UnconfiguredSafetyService() }
        return LiveSafetyService(client: APIClient(baseURL: apiBaseURL, tokenProvider: { await auth.accessToken() }))
    }
}

private struct SafetyServiceKey: EnvironmentKey {
    static let defaultValue: SafetyService = UnconfiguredSafetyService()
}

extension EnvironmentValues {
    var safetyService: SafetyService {
        get { self[SafetyServiceKey.self] }
        set { self[SafetyServiceKey.self] = newValue }
    }

    /// Set by a screen the block makes unavailable (an event whose host was blocked). Returns true
    /// when that screen closed itself, together with the profile on top of it.
    @Entry var closeAfterBlocking: (@MainActor (_ userID: String) -> Bool)?
}

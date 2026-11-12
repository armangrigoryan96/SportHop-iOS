import Foundation
@testable import SportHop
import Testing

struct SafetyTests {
    @Test func ownReportsDecodeWithoutEvidence() throws {
        let json = """
        {"data":[{"id":"r1","target_type":"message","target_id":"m1","reason":"inappropriate_content",\
        "state":"in_review","created_at":"2026-11-12T10:00:00.123456+00:00","updated_at":"2026-11-12T10:00:00Z"}]}
        """
        let reports = try APIClient.decoder.decode(APIEnvelope<[Report]>.self, from: Data(json.utf8)).data
        #expect(reports.first?.targetType == .message)
        #expect(reports.first?.reason == .inappropriateContent && reports.first?.state == .inReview)
    }

    @Test func blockedListDecodes() throws {
        let json = #"{"data":[{"user_id":"u2","display_name":"Bob Person","blocked_at":"2026-11-12T10:00:00Z"}]}"#
        let members = try APIClient.decoder.decode(APIEnvelope<[BlockedMember]>.self, from: Data(json.utf8)).data
        #expect(members == [BlockedMember(userID: "u2", displayName: "Bob Person")])
    }

    @Test func eventSaysWhenABlockedMemberIsThere() throws {
        let json = EventDetailDecodingTests.guestJSON
            .replacingOccurrences(of: #""viewer":{"action":"sign_in","membership_status":null}"#,
                                  with: #""viewer":{"action":"open_chat","membership_status":"accepted","blocked_member_present":true}"#)
        let event = try APIClient.decoder.decode(APIEnvelope<EventDetail>.self, from: Data(json.utf8)).data
        #expect(event.viewer.blockedMemberPresent == true)
        let guest = try APIClient.decoder.decode(APIEnvelope<EventDetail>.self,
                                                 from: Data(EventDetailDecodingTests.guestJSON.utf8)).data
        #expect(guest.viewer.blockedMemberPresent == nil)
    }

    @Test func reportBodyUsesServerNames() throws {
        #expect(ReportReason.allCases.map(\.rawValue)
            == ["spam", "harassment", "inappropriate_content", "misleading_event", "payment_dispute", "other"])
    }
}

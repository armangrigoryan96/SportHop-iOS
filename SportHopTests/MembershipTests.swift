import Foundation
@testable import SportHop
import Testing

@MainActor
struct MembershipTests {
    private static func accepted(payment: String) throws -> EventDetail {
        let json = EventDetailDecodingTests.guestJSON
            .replacingOccurrences(of: #""viewer":{"action":"sign_in","membership_status":null}"#, with: """
            "private":{"payment_instructions":"Cash to Nino","external_group_type":"telegram",\
            "external_group_url":"https://t.me/+AbCdEf123"},\
            "viewer":{"action":"open_chat","membership_status":"accepted","payment_status":\(payment),"request_count":null}
            """)
        return try APIClient.decoder.decode(APIEnvelope<EventDetail>.self, from: Data(json.utf8)).data
    }

    @Test func guestsHaveNoPrivateBlockOrPayment() throws {
        let event = try APIClient.decoder.decode(APIEnvelope<EventDetail>.self, from: Data(EventDetailDecodingTests.guestJSON.utf8)).data
        #expect(event.privateDetails == nil)
        #expect(event.viewer.paymentStatus == nil && event.viewer.membershipStatus == nil)
    }

    @Test func acceptedMembersGetInstructionsLinkAndOwnPayment() throws {
        let event = try Self.accepted(payment: #""host_confirmed""#)
        #expect(event.privateDetails?.paymentInstructions == "Cash to Nino")
        #expect(event.privateDetails?.externalGroupURL?.host() == "t.me")
        #expect(event.viewer.membershipStatus == .accepted && event.viewer.paymentStatus == .hostConfirmed)
    }

    @Test func leavingWarnsOnlyWhenTheHostConfirmedPayment() throws {
        #expect(EventDetailsView.leaveMessage(try Self.accepted(payment: #""host_confirmed""#))
            != EventDetailsView.leaveMessage(try Self.accepted(payment: #""unconfirmed""#)))
        #expect(EventDetailsView.leaveMessage(try Self.accepted(payment: "null"))
            == EventDetailsView.leaveMessage(try Self.accepted(payment: #""unconfirmed""#)))
    }

    @Test func decodesCommandAnswers() throws {
        let membership = try APIClient.decoder.decode(APIEnvelope<Membership>.self, from: Data("""
        {"data":{"event_id":"e1","user_id":"u1","role":"participant","status":"waitlisted","request_note":"",
        "requested_at":"2026-11-10T16:04:36.63454+00:00","decided_at":null,"participant_count":2,"capacity":2}}
        """.utf8)).data
        #expect(membership.status == .waitlisted && membership.participantCount == 2)
        let payment = try APIClient.decoder.decode(APIEnvelope<PaymentRecord>.self, from: Data("""
        {"data":{"user_id":"u1","status":"participant_reported","updated_at":"2026-11-10T16:04:36.63454+00:00","updated_by":"participant"}}
        """.utf8)).data
        #expect(payment.status == .participantReported && payment.displayName == nil)
    }

    @Test func joinErrorsHaveTheirOwnTexts() {
        #expect(MembershipMessages.command(APIError.conflict(code: "EVENT_FULL")) == "This event is full.")
        #expect(MembershipMessages.command(APIError.conflict(code: "PAYMENT_CONFIRMED"))
            == "The organizer has already confirmed your payment.")
    }

    @Test func decodesHostLists() throws {
        let list = try APIClient.decoder.decode(APIEnvelope<JoinRequestList>.self, from: Data("""
        {"data":{"capacity":3,"participant_count":3,"waitlist_enabled":true,"requests":[{"user_id":"u2","status":"waitlisted",
        "request_note":"Hi","requested_at":"2026-11-10T16:04:36.63454+00:00","display_name":"Ann","photo_id":null,
        "about_preview":"Weekend player","sports":["football"],"languages":["en","ru"]}]}}
        """.utf8)).data
        #expect(list.requests.first?.status == .waitlisted && list.requests.first?.languages == ["en", "ru"])
        let payments = try APIClient.decoder.decode(APIEnvelope<[PaymentRecord]>.self, from: Data("""
        {"data":[{"user_id":"u2","status":"host_confirmed","updated_at":"2026-11-10T16:04:36+00:00","updated_by":"host",
        "display_name":"Ann","photo_id":"p1","membership_status":"left"}]}
        """.utf8)).data
        #expect(payments.first?.membershipStatus == .left && payments.first?.status == .hostConfirmed)
    }

    @Test func decodesJoinedEvents() throws {
        let item = EventDetailDecodingTests.guestJSON
            .replacingOccurrences(of: #"{"data":{"#, with: #"{"data":[{"membership_status":"waitlisted","#)
            .replacingOccurrences(of: #""participant_count":3}}"#, with: #""participant_count":3}]}"#)
        let joined = try APIClient.decoder.decode(APIEnvelope<[JoinedEvent]>.self, from: Data(item.utf8)).data
        #expect(joined.first?.membershipStatus == .waitlisted && joined.first?.event.venueName == "Vake Park pitch")
    }

    @Test func formErrorsNameTheLimit() {
        #expect(EventMessages.field("length", in: "description") == "Write at least 20 characters.")
        #expect(EventMessages.field("length", in: "equipment_notes") == "Check the length of this text.")
    }
}

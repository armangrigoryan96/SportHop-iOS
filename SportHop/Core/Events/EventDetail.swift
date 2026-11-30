import Foundation

/// `GET /v1/events/:id`. Guests get the host's first name and counts; signed-in active members
/// also get the host profile and the accepted roster. Payment instructions and the group link
/// (`private`) come only to the host and accepted members.
struct EventDetail: Decodable, Equatable, Sendable {
    enum Status: String, Decodable, Sendable {
        case draft, published, completed, cancelled
    }

    enum PaymentMode: String, CaseIterable, Decodable, Sendable {
        case free
        case payAtVenue = "pay_at_venue"
        case payOrganizer = "pay_organizer"
    }

    enum BookingStatus: String, CaseIterable, Decodable, Sendable {
        case notNeeded = "not_needed"
        case notYetReserved = "not_yet_reserved"
        case hostReserved = "host_reserved"
    }

    /// What the viewer can do, decided by the server from membership and event state.
    enum Action: String, Decodable, Sendable {
        case signIn = "sign_in"
        case completeProfile = "complete_profile"
        case request
        case pending
        case waitlisted
        case joinWaitlist = "join_waitlist"
        case full
        case openChat = "open_chat"
        case manage
        case started
        case ended
        case cancelled
        case unavailable
    }

    struct Host: Decodable, Equatable, Sendable {
        /// Members only.
        let id: String?
        let displayName: String?
        let photoID: String?
        /// Guests only.
        let firstName: String?

        enum CodingKeys: String, CodingKey {
            case id
            case displayName = "display_name"
            case photoID = "photo_id"
            case firstName = "first_name"
        }

        var name: String { displayName ?? firstName ?? "" }
    }

    struct Member: Decodable, Equatable, Identifiable, Sendable {
        let userID: String
        let displayName: String
        let photoID: String?
        let role: String
        /// Host view of an accepted player only.
        let attendance: AttendanceStatus?
        /// Level in the event's sport (beginner, intermediate, advanced), if set.
        var level: String?

        var id: String { userID }
        var isHost: Bool { role == "host" }

        enum CodingKeys: String, CodingKey {
            case role, attendance, level
            case userID = "user_id"
            case displayName = "display_name"
            case photoID = "photo_id"
        }
    }

    struct Viewer: Decodable, Equatable, Sendable {
        let action: Action
        let membershipStatus: MembershipStatus?
        /// Own payment status; kept for 30 days after leaving or removal.
        let paymentStatus: PaymentStatus?
        /// Open requests; host only.
        let requestCount: Int?
        /// Host only: attendance can be marked now (seven days after the end).
        let attendanceOpen: Bool?
        /// The viewer's own mark from the organizer; nil while unknown.
        let attendance: AttendanceStatus?
        let feedback: MyEventCard.Feedback?
        /// Someone blocked (either way) is accepted here; they stay, but are hidden from the viewer.
        var blockedMemberPresent: Bool?

        var isHost: Bool { requestCount != nil }

        enum CodingKeys: String, CodingKey {
            case action, attendance, feedback
            case blockedMemberPresent = "blocked_member_present"
            case attendanceOpen = "attendance_open"
            case membershipStatus = "membership_status"
            case paymentStatus = "payment_status"
            case requestCount = "request_count"
        }
    }

    /// Host and accepted members only.
    struct PrivateDetails: Decodable, Equatable, Sendable {
        let paymentInstructions: String
        let externalGroupURL: URL?

        enum CodingKeys: String, CodingKey {
            case paymentInstructions = "payment_instructions"
            case externalGroupURL = "external_group_url"
        }
    }

    let id: String
    let title: String
    let sportID: String
    let cityID: String
    let venueName: String
    let venueAddress: String?
    let location: EventSummary.Location
    let startAt: Date
    let endAt: Date
    let timezone: String
    let beginnerFriendly: Bool
    let eventLanguages: [String]
    let priceMinor: Int
    let currency: String
    let paymentMode: PaymentMode
    let bookingStatus: BookingStatus
    let capacity: Int
    let waitlistEnabled: Bool
    /// Players take a free place at once (ticket 21); nil or false: the host accepts requests.
    let autoAccept: Bool?
    /// False: the host organises without playing and takes no place (ticket 22).
    let hostPlays: Bool?
    let status: Status
    let participantCount: Int
    let spotsLeft: Int
    let description: String
    let equipmentNotes: String
    let cancellationNote: String
    /// Why the host cancelled; nil unless cancelled.
    let cancelReason: String?
    let host: Host
    /// Nil for guests.
    let roster: [Member]?
    let privateDetails: PrivateDetails?
    let viewer: Viewer

    enum CodingKeys: String, CodingKey {
        case id, title, location, timezone, currency, capacity, status, description, host, roster, viewer
        case sportID = "sport_id"
        case cityID = "city_id"
        case venueName = "venue_name"
        case venueAddress = "venue_address"
        case startAt = "start_at"
        case endAt = "end_at"
        case beginnerFriendly = "beginner_friendly"
        case eventLanguages = "event_languages"
        case priceMinor = "price_minor"
        case paymentMode = "payment_mode"
        case bookingStatus = "booking_status"
        case waitlistEnabled = "waitlist_enabled"
        case autoAccept = "auto_accept"
        case hostPlays = "host_plays"
        case participantCount = "participant_count"
        case spotsLeft = "spots_left"
        case equipmentNotes = "equipment_notes"
        case cancellationNote = "cancellation_note"
        case cancelReason = "cancel_reason"
        case privateDetails = "private"
    }

    var price: Money { Money(minorUnits: priceMinor, currencyCode: currency) }
    var eventTimeZone: TimeZone { TimeZone(identifier: timezone) ?? .gmt }
}

/// `GET /v1/profiles/:id/games` (ticket 28): events the member hosts or was accepted to.
/// Cancelled and hidden events are left out by the server.
struct ProfileGames: Equatable, Sendable {
    enum When: String, Sendable {
        case upcoming, past
    }

    /// The Discover card plus the member's role in it.
    struct Game: Decodable, Equatable, Identifiable, Sendable {
        let event: EventSummary
        let isHost: Bool

        var id: String { event.id }

        private enum CodingKeys: String, CodingKey {
            case role
        }

        init(event: EventSummary, isHost: Bool) {
            self.event = event
            self.isHost = isHost
        }

        init(from decoder: Decoder) throws {
            event = try EventSummary(from: decoder)
            isHost = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .role) == "host"
        }
    }

    let items: [Game]
    let nextCursor: String?
}

/// `GET /v1/profiles/:id`: what a signed-in member may see of another member.
struct MemberProfile: Decodable, Equatable, Sendable {
    struct Photo: Decodable, Equatable, Sendable {
        let id: String
        let slot: Int
    }

    let id: String
    let displayName: String
    let about: String
    let homeCityID: String?
    let neighborhood: String?
    let homeCountry: String?
    let pronouns: String?
    let sports: [String]
    /// Sport ID → level; missing for sports without one.
    var skillLevels: [String: String]?
    let languages: [String]
    /// Self-reported, shown only when the member chose to.
    let countriesPlayed: [String]
    let photos: [Photo]
    let isSelf: Bool

    enum CodingKeys: String, CodingKey {
        case id, about, neighborhood, pronouns, sports, languages, photos
        case displayName = "display_name"
        case homeCityID = "home_city_id"
        case homeCountry = "home_country"
        case countriesPlayed = "countries_played"
        case isSelf = "is_self"
        case skillLevels = "skill_levels"
    }
}
extension EventDetail: Identifiable {}

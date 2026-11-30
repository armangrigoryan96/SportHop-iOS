import SwiftUI

/// User-facing texts for the event form's server errors. The server decides; these only explain.
enum EventMessages {
    /// One field's code from `field_errors`; `field` names the limits where they differ.
    static func field(_ code: String?, in field: String? = nil) -> LocalizedStringKey? {
        switch (code, field) {
        case ("length", "title"): return "Title: 5 to 80 characters."
        case ("length", "description"): return "Write at least 20 characters."
        case ("full", "host_plays"): return "No place is free for you. Add a place first."
        default: return generic(code)
        }
    }

    private static func generic(_ code: String?) -> LocalizedStringKey? {
        switch code {
        case nil: nil
        case "required": "This field is required."
        case "length": "Check the length of this text."
        case "in_past": "The start time has already passed."
        case "too_far": "Events can start at most 90 days from now."
        case "before_start": "The end must be after the start."
        case "too_short": "An event lasts at least 15 minutes."
        case "too_long": "An event lasts at most 12 hours."
        case "range": "Choose between 2 and 50 players."
        case "below_accepted": "There are already more players accepted than that."
        case "locked": "Locked because someone has joined. Cancel and create a new event to change this."
        case "not_allowed": "Only Telegram (t.me) or WhatsApp (chat.whatsapp.com) group links."
        case "outside_city": "Choose a place in the event's city."
        case "name": "Enter the place's name."
        case "address": "Enter the address."
        case "too_many": "Choose up to 5 languages."
        case "not_open": "Events can't be published in this city yet."
        case "inappropriate": "Remove offensive words or spam."
        default: "Check this field."
        }
    }

    /// Whole-command errors (publish, save, cancel, delete).
    static func command(_ error: Error) -> LocalizedStringKey? {
        switch error as? APIError {
        case .validation("TEXT_NOT_ALLOWED", _): "Remove offensive words or spam. If you think this is a mistake, contact support."
        case .validation: "Some fields need attention."
        case .conflict("VERSION_CONFLICT"):
            "This event was changed on another device. Close it and open it again to see the latest version."
        case .conflict("EVENT_LOCKED"):
            "Someone has joined, so time, place and price are locked. Cancel and create a new event to change them."
        case .conflict("EVENT_STARTED"): "The event has started and can't be edited."
        case .conflict("EVENT_CANCELLED"): "This event was cancelled."
        case .conflict("EVENT_ENDED"): "This event has already ended."
        case .forbidden("PROFILE_INCOMPLETE"): "Complete your profile to host events."
        case .rateLimited: "You've reached a limit: up to 5 published events a day and 20 drafts."
        case .notFound: "This event isn't available any more."
        case .some(let apiError): AuthMessages.message(for: apiError)
        case nil: "Something went wrong. Please try again."
        }
    }
}

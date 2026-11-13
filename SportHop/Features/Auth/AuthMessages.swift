import SwiftUI

/// User-facing texts for sign-in and onboarding errors. Never shows technical details.
enum AuthMessages {
    /// Nil for a cancelled provider sheet: the user simply returns to the sign-in screen.
    static func message(for error: Error) -> LocalizedStringKey? {
        // `as LocalizedStringKey` picks the APIError overload; without it this function calls
        // itself forever (its own return type is optional) and the app crashes.
        if let failure = error as? AuthFailure { return message(for: failure) }
        if let apiError = error as? APIError { return message(for: apiError) as LocalizedStringKey }
        return "Something went wrong. Please try again."
    }

    static func message(for failure: AuthFailure) -> LocalizedStringKey? {
        switch failure {
        case .cancelled: nil
        case .consentDenied: "Sign-in needs your permission to continue. Try again or choose another method."
        case .offline: "You're offline. Connect to the internet and try again."
        case .codeExpired: "This code has expired. Request a new one."
        case .codeInvalid: "That code isn't right. Check the email and try again."
        case .tooManyAttempts: "Too many attempts. Wait a minute and try again."
        case .invalidEmail: "Enter a valid email address."
        case .sessionExpired: "Your session has expired. Sign in again to continue."
        case .identityInUse: "This account is already used by another SportHop profile."
        case .lastSignInMethod: "You can't remove your only way to sign in."
        case .reauthenticationRequired: "For your security, sign out and sign in again, then link it within 10 minutes."
        case .providerUnavailable: "This sign-in method isn't available right now."
        case .unknown: "Something went wrong. Please try again."
        }
    }

    static func message(for error: APIError) -> LocalizedStringKey {
        switch error {
        case .temporarilyUnavailable: "Check your connection and try again."
        case .rateLimited: "Too many requests. Please wait a moment and try again."
        case .notConfigured: "The app isn't connected to a server yet."
        case .unauthorized: "Your session has expired. Sign in again to continue."
        case .forbidden("REAUTHENTICATION_REQUIRED"):
            "For your security, sign out and sign in again, then link it within 10 minutes."
        case .forbidden("ACCOUNT_SUSPENDED"): "Your account is suspended. Contact support for help."
        default: "Something went wrong. Please try again."
        }
    }

    /// Message for one field from the server's `field_errors`.
    static func fieldMessage(_ code: String?) -> LocalizedStringKey? {
        switch code {
        case nil: nil
        case "required": "This field is required."
        case "too_short": "This is too short."
        case "too_long": "This is too long."
        case "too_many": "You've selected too many."
        case "outdated_version": "The document has been updated. Please review it again."
        case "inappropriate": "Remove offensive words or spam."
        default: "Check this field."
        }
    }
}

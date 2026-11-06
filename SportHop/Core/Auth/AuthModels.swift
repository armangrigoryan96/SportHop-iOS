import Foundation

/// Sign-in methods SportHop supports. Raw values match Supabase identity providers.
enum SignInMethod: String, CaseIterable, Sendable {
    case google
    case apple
    case email
}

/// The authenticated account as far as the app needs it. Email and identities stay with
/// Supabase Auth; the app shows them only to the account owner.
struct AuthUser: Equatable, Sendable {
    let id: String
    var email: String?
    var methods: [SignInMethod]
}

/// A provider credential obtained by the native SDK, exchanged with Supabase Auth.
/// `rawNonce` is sent to Supabase; the provider received its SHA-256 hash.
struct ProviderCredential: Sendable {
    let method: SignInMethod
    let idToken: String
    var accessToken: String?
    let rawNonce: String
    /// Apple sends the name only on the first authorization; nil afterwards.
    var fullName: String?
}

/// Sign-in failures the UI distinguishes. Technical details are never shown.
enum AuthFailure: Error, Equatable {
    /// User closed the provider sheet: return quietly to the sign-in screen.
    case cancelled
    /// User declined consent at the provider.
    case consentDenied
    case offline
    case codeExpired
    case codeInvalid
    case tooManyAttempts
    case invalidEmail
    /// Session revoked or expired while signed in.
    case sessionExpired
    /// The identity is already used by another SportHop account (linking).
    case identityInUse
    /// The account's only sign-in method cannot be removed.
    case lastSignInMethod
    /// Linking needs a recent sign-in.
    case reauthenticationRequired
    case providerUnavailable
    case unknown
}

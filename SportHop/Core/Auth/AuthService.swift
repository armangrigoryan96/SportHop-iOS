import Foundation

/// Sign-in backend. Live: Supabase Auth (`SupabaseAuthService`); Debug without a configured
/// project: `MockAuthService`. Sessions are stored by the implementation in the Keychain.
protocol AuthService: Sendable {
    /// Session saved from a previous launch, if still present.
    func restore() async -> AuthUser?
    /// Current access token, refreshed when needed; nil when there is no valid session
    /// (signed out, expired or revoked).
    func accessToken() async -> String?
    /// Emits when the session ends outside the app's control (revoked, refresh failed).
    func sessionEnded() -> AsyncStream<Void>

    func signIn(with credential: ProviderCredential) async throws -> AuthUser
    func sendEmailCode(to email: String) async throws
    func verifyEmailCode(_ code: String, email: String) async throws -> AuthUser

    func currentMethods() async throws -> [SignInMethod]
    /// Links another provider to the signed-in account (proof of ownership = provider ID token).
    func link(_ credential: ProviderCredential) async throws -> [SignInMethod]
    func unlink(_ method: SignInMethod) async throws -> [SignInMethod]

    /// Ends the session on this device only.
    func signOut() async
}

#if DEBUG
/// In-memory stand-in for local development and tests. Email code `123456` signs in,
/// `000000` behaves as an expired code; any other code is invalid.
actor MockAuthService: AuthService {
    private var user: AuthUser?
    private var pendingEmail: String?
    private let endedStream: AsyncStream<Void>
    private let endedContinuation: AsyncStream<Void>.Continuation

    init(user: AuthUser? = nil) {
        self.user = user
        (endedStream, endedContinuation) = AsyncStream<Void>.makeStream()
    }

    func restore() async -> AuthUser? { user }
    func accessToken() async -> String? { user.map { "mock-token-\($0.id)" } }
    nonisolated func sessionEnded() -> AsyncStream<Void> { endedStream }

    func signIn(with credential: ProviderCredential) async throws -> AuthUser {
        try await Task.sleep(for: .milliseconds(300))
        let signedIn = AuthUser(id: "mock-\(credential.method.rawValue)-user", email: nil, methods: [credential.method])
        user = signedIn
        return signedIn
    }

    func sendEmailCode(to email: String) async throws {
        guard email.contains("@") else { throw AuthFailure.invalidEmail }
        try await Task.sleep(for: .milliseconds(300))
        pendingEmail = email
    }

    func verifyEmailCode(_ code: String, email: String) async throws -> AuthUser {
        try await Task.sleep(for: .milliseconds(300))
        guard pendingEmail == email else { throw AuthFailure.codeExpired }
        switch code {
        case "123456":
            let signedIn = AuthUser(id: "mock-email-\(email)", email: email, methods: [.email])
            user = signedIn
            pendingEmail = nil
            return signedIn
        case "000000": throw AuthFailure.codeExpired
        default: throw AuthFailure.codeInvalid
        }
    }

    func currentMethods() async throws -> [SignInMethod] {
        guard let user else { throw AuthFailure.sessionExpired }
        return user.methods
    }

    func link(_ credential: ProviderCredential) async throws -> [SignInMethod] {
        guard var user else { throw AuthFailure.sessionExpired }
        if !user.methods.contains(credential.method) { user.methods.append(credential.method) }
        self.user = user
        return user.methods
    }

    func unlink(_ method: SignInMethod) async throws -> [SignInMethod] {
        guard var user else { throw AuthFailure.sessionExpired }
        guard user.methods.count > 1 else { throw AuthFailure.lastSignInMethod }
        user.methods.removeAll { $0 == method }
        self.user = user
        return user.methods
    }

    func signOut() async { user = nil }

    /// Simulates the server revoking the session.
    func revoke() {
        user = nil
        endedContinuation.yield()
    }
}
#endif

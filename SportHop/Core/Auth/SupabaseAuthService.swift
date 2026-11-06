import Auth
import Foundation

/// Supabase Auth: Google and Apple via native ID tokens (with nonce), email via 6-digit code.
/// Supabase verifies every credential server-side; the session lives in the Keychain.
///
/// Account linking: a new provider is linked only with that provider's ID token from inside
/// a signed-in session (`linkIdentityWithIdToken`). Supabase's own automatic linking applies
/// only to identities whose email the provider has verified; the app never sends an email
/// to merge accounts. See backend/README.md.
final class SupabaseAuthService: AuthService {
    private let client: AuthClient

    init(url: URL, anonKey: String) {
        client = AuthClient(
            url: url.appending(path: "auth/v1"),
            headers: ["apikey": anonKey],
            flowType: .pkce,
            localStorage: KeychainLocalStorage(service: "com.sporthop.auth"),
            emitLocalSessionAsInitialSession: true
        )
    }

    func restore() async -> AuthUser? {
        guard let session = try? await client.session else { return nil }
        return Self.user(session.user)
    }

    func accessToken() async -> String? {
        try? await client.session.accessToken
    }

    func sessionEnded() -> AsyncStream<Void> {
        let changes = client.authStateChanges
        return AsyncStream { continuation in
            let task = Task {
                for await change in changes where change.event == .signedOut {
                    continuation.yield()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func signIn(with credential: ProviderCredential) async throws -> AuthUser {
        do {
            let session = try await client.signInWithIdToken(credentials: Self.oidc(credential))
            // Apple supplies the name only once. Store it when present; never clear it.
            if let name = credential.fullName, !name.isEmpty {
                _ = try? await client.update(user: UserAttributes(data: ["full_name": .string(name)]))
            }
            return Self.user(session.user)
        } catch {
            throw Self.failure(error)
        }
    }

    func sendEmailCode(to email: String) async throws {
        do {
            try await client.signInWithOTP(email: email, shouldCreateUser: true)
        } catch {
            throw Self.failure(error)
        }
    }

    func verifyEmailCode(_ code: String, email: String) async throws -> AuthUser {
        do {
            let response = try await client.verifyOTP(email: email, token: code, type: .email)
            guard let session = response.session else { throw AuthFailure.codeInvalid }
            return Self.user(session.user)
        } catch let failure as AuthFailure {
            throw failure
        } catch {
            throw Self.failure(error)
        }
    }

    func currentMethods() async throws -> [SignInMethod] {
        do {
            return Self.methods(try await client.userIdentities())
        } catch {
            throw Self.failure(error)
        }
    }

    func link(_ credential: ProviderCredential) async throws -> [SignInMethod] {
        do {
            try await client.linkIdentityWithIdToken(credentials: Self.oidc(credential))
            return try await currentMethods()
        } catch let failure as AuthFailure {
            throw failure
        } catch {
            throw Self.failure(error)
        }
    }

    func unlink(_ method: SignInMethod) async throws -> [SignInMethod] {
        do {
            let identities = try await client.userIdentities()
            // Supabase refuses too, but never offer to remove the last way to sign in.
            guard identities.count > 1 else { throw AuthFailure.lastSignInMethod }
            guard let identity = identities.first(where: { $0.provider == method.rawValue }) else {
                return Self.methods(identities)
            }
            try await client.unlinkIdentity(identity)
            return try await currentMethods()
        } catch let failure as AuthFailure {
            throw failure
        } catch {
            throw Self.failure(error)
        }
    }

    func signOut() async {
        // Local scope: other devices of the same account stay signed in.
        try? await client.signOut(scope: .local)
    }

    // MARK: - Mapping

    private static func oidc(_ credential: ProviderCredential) -> OpenIDConnectCredentials {
        OpenIDConnectCredentials(
            provider: credential.method == .apple ? .apple : .google,
            idToken: credential.idToken,
            accessToken: credential.accessToken,
            nonce: credential.rawNonce
        )
    }

    private static func user(_ user: User) -> AuthUser {
        AuthUser(id: user.id.uuidString.lowercased(), email: user.email, methods: methods(user.identities ?? []))
    }

    private static func methods(_ identities: [UserIdentity]) -> [SignInMethod] {
        identities.compactMap { SignInMethod(rawValue: $0.provider) }
    }

    static func failure(_ error: Error) -> AuthFailure {
        if let failure = error as? AuthFailure { return failure }
        if let urlError = error as? URLError {
            return [.notConnectedToInternet, .networkConnectionLost, .timedOut].contains(urlError.code)
                ? .offline : .unknown
        }
        guard let authError = error as? AuthError else { return .unknown }
        switch authError.errorCode {
        case .otpExpired: return .codeExpired
        case .overEmailSendRateLimit, .overRequestRateLimit: return .tooManyAttempts
        case .identityAlreadyExists: return .identityInUse
        case .singleIdentityNotDeletable: return .lastSignInMethod
        case .sessionNotFound, .refreshTokenNotFound: return .sessionExpired
        case .validationFailed: return .invalidEmail
        default:
            // Supabase reports a wrong code as an expired-or-invalid OTP with HTTP 403.
            if case .api(_, _, _, let response) = authError, response.statusCode == 403 { return .codeInvalid }
            return .unknown
        }
    }
}

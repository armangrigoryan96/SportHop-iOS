import Foundation

extension AppEnvironment {
    /// `API_BASE_URL`, or the `api` function of the configured Supabase project.
    var effectiveAPIBaseURL: URL? {
        apiBaseURL ?? supabaseURL?.appending(path: "functions/v1/api")
    }

    /// Supabase Auth when a project is configured; the in-memory mock in Debug otherwise.
    func makeAuthService() -> AuthService {
        if let supabaseURL, let supabaseAnonKey {
            return SupabaseAuthService(url: supabaseURL, anonKey: supabaseAnonKey)
        }
        #if DEBUG
        return MockAuthService()
        #else
        return UnconfiguredAuthService()
        #endif
    }

    func makeMeService(auth: AuthService) -> MeService {
        #if DEBUG
        if let mock = auth as? MockAuthService {
            return MockMeService(currentUserID: { await mock.restore()?.id })
        }
        #endif
        guard let apiBaseURL = effectiveAPIBaseURL else { return UnconfiguredMeService() }
        return LiveMeService(client: APIClient(baseURL: apiBaseURL, tokenProvider: { await auth.accessToken() }))
    }

    @MainActor
    func makeSession() -> AuthSession {
        let auth = makeAuthService()
        return AuthSession(auth: auth, meService: makeMeService(auth: auth), privateData: PrivateDataRegistry())
    }
}

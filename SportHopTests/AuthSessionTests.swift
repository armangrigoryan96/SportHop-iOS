import Foundation
@testable import SportHop
import Testing

/// Records what sign-out did, without a server.
private actor RecordingMeService: MeService {
    var unregistered: [String] = []
    var fetchError: APIError?
    var deleteError: APIError?
    var deleted = false
    let me: Me

    init(me: Me) { self.me = me }

    func setFetchError(_ error: APIError?) { fetchError = error }
    func fetchMe() async throws -> Me {
        if let fetchError { throw fetchError }
        return me
    }
    func updateOnboarding(_ patch: OnboardingPatch) async throws -> Me { me }
    func unregisterDevice(installationID: String) async throws { unregistered.append(installationID) }
    func checkCanLinkProvider() async throws {}
    func setDeleteError(_ error: APIError?) { deleteError = error }
    func deleteAccount() async throws {
        if let deleteError { throw deleteError }
        deleted = true
    }
}

@MainActor
struct AuthSessionTests {
    private func credential(_ method: SignInMethod = .google) -> ProviderCredential {
        ProviderCredential(method: method, idToken: "token", rawNonce: Nonce().raw)
    }

    @Test func signOutUnregistersDeviceDisconnectsAndPurgesPrivateData() async throws {
        let auth = MockAuthService()
        let meService = RecordingMeService(me: MockMeService.readyAccount(id: "a"))
        let registry = PrivateDataRegistry(includeSystemCaches: false)
        var events: [String] = []
        registry.register("chat", disconnect: { events.append("realtime closed") }, purge: { events.append("messages purged") })
        let session = AuthSession(auth: auth, meService: meService, privateData: registry)

        try await session.signIn(with: credential())
        #expect(session.me != nil)

        await session.signOut()

        #expect(events == ["realtime closed", "messages purged"])
        #expect(await meService.unregistered == [InstallationID.current()])
        #expect(session.state == .guest)
        #expect(session.me == nil)
        #expect(await auth.restore() == nil)
    }

    @Test func switchingAccountsExposesNothingFromThePreviousOne() async throws {
        let auth = MockAuthService()
        let meService = MockMeService(currentUserID: { await auth.restore()?.id })
        let registry = PrivateDataRegistry(includeSystemCaches: false)
        var cachedInbox: [String] = []
        registry.register("inbox", purge: { cachedInbox.removeAll() })
        let session = AuthSession(auth: auth, meService: meService, privateData: registry)

        try await session.signIn(with: credential(.google))
        await meService.seed(MockMeService.readyAccount(id: "mock-google-user"))
        await session.refreshMe()
        cachedInbox = ["message from A's event"]
        #expect(session.me?.profile.displayName == "Test user")

        await session.signOut()
        try await session.signIn(with: credential(.apple))

        #expect(cachedInbox.isEmpty)
        #expect(session.userID == "mock-apple-user")
        #expect(session.me?.profile.displayName == nil)
    }

    @Test func expiredSessionSignsOutCleanlyAndAsksToSignInAgain() async throws {
        let auth = MockAuthService()
        let meService = RecordingMeService(me: MockMeService.readyAccount(id: "a"))
        var purged = false
        let registry = PrivateDataRegistry(includeSystemCaches: false)
        registry.register("photos", purge: { purged = true })
        let session = AuthSession(auth: auth, meService: meService, privateData: registry)
        let gate = ProtectedActionGate(session: session)
        try await session.signIn(with: credential())

        await meService.setFetchError(.unauthorized)
        await session.refreshMe()

        #expect(session.state == .guest)
        #expect(session.notice == .sessionExpired)
        #expect(purged)

        // The intended destination is kept while the user signs in again.
        gate.perform(.requestToJoin(eventID: "e1")) {}
        await meService.setFetchError(nil)
        try await session.signIn(with: credential())
        #expect(gate.pendingAction == .requestToJoin(eventID: "e1"))
        #expect(session.notice == nil)
    }

    @Test func revokedSessionIsDetected() async throws {
        let auth = MockAuthService()
        let session = AuthSession(auth: auth, meService: MockMeService(currentUserID: { await auth.restore()?.id }))
        await session.restore()
        try await session.signIn(with: credential())

        await auth.revoke()
        for _ in 0..<50 where session.isSignedIn {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!session.isSignedIn)
        #expect(session.notice == .sessionExpired)
    }

    @Test func cancelledOrFailedSignInCreatesNoSession() async {
        let session = AuthSession(auth: MockAuthService(), meService: RecordingMeService(me: MockMeService.readyAccount(id: "a")))

        await #expect(throws: AuthFailure.codeExpired) {
            try await session.verifyEmailCode("123456", email: "never-sent@example.com")
        }
        #expect(!session.isSignedIn)
    }

    @Test func emailCodeFlow() async throws {
        let auth = MockAuthService()
        let session = AuthSession(auth: auth, meService: MockMeService(currentUserID: { await auth.restore()?.id }))
        try await session.sendEmailCode(to: "ana@example.com")

        await #expect(throws: AuthFailure.codeInvalid) { try await session.verifyEmailCode("111111", email: "ana@example.com") }
        await #expect(throws: AuthFailure.codeExpired) { try await session.verifyEmailCode("000000", email: "ana@example.com") }
        try await session.verifyEmailCode("123456", email: "ana@example.com")

        #expect(session.isSignedIn)
        #expect(session.me?.onboarding.nextStep == .ageGate)
    }

    @Test func underEighteenCannotActivate() async throws {
        let auth = MockAuthService()
        let session = AuthSession(auth: auth, meService: MockMeService(currentUserID: { await auth.restore()?.id }))
        try await session.signIn(with: credential())
        let versions = LegalVersions(terms: "v", privacy: "v", guidelines: "v")
        let fifteen = try #require(Calendar.current.date(byAdding: .year, value: -15, to: .now))

        await #expect(throws: APIError.forbidden(code: "AGE_REQUIREMENT_NOT_MET")) {
            try await session.updateOnboarding(.ageGate(dateOfBirth: fifteen, versions: versions))
        }
        #expect(session.me?.onboarding.nextStep == .blocked)
        #expect(session.me?.accountState == .ageRejected)
    }

    @Test func lastSignInMethodCannotBeRemoved() async throws {
        let auth = MockAuthService()
        _ = try await auth.signIn(with: credential(.apple))

        await #expect(throws: AuthFailure.lastSignInMethod) { try await auth.unlink(.apple) }
        #expect(try await auth.link(credential(.google)) == [.apple, .google])
        #expect(try await auth.unlink(.apple) == [.google])
    }

    @Test func deletingTheAccountClearsThisDeviceAndSaysSo() async throws {
        let auth = MockAuthService()
        let meService = RecordingMeService(me: MockMeService.readyAccount(id: "a"))
        let registry = PrivateDataRegistry(includeSystemCaches: false)
        var purged = false
        registry.register("inbox", purge: { purged = true })
        let session = AuthSession(auth: auth, meService: meService, privateData: registry)
        try await session.signIn(with: credential())

        await meService.setDeleteError(.forbidden(code: "REAUTHENTICATION_REQUIRED"))
        await #expect(throws: APIError.forbidden(code: "REAUTHENTICATION_REQUIRED")) { try await session.deleteAccount() }
        #expect(session.isSignedIn && !purged, "an old sign-in keeps the account and the session")

        await meService.setDeleteError(nil)
        try await session.deleteAccount()
        #expect(await meService.deleted)
        #expect(session.state == .guest && session.me == nil && purged)
        #expect(session.notice == .accountDeleted)
    }
}

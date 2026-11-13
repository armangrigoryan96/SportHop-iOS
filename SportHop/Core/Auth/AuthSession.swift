import Foundation
import Observation

/// Signed-in state, the user's own account (`/v1/me`) and the session lifecycle:
/// sign-in, restore on launch, revoked/expired sessions and sign-out cleanup.
@MainActor
@Observable
final class AuthSession {
    enum State: Equatable {
        case guest
        case signedIn(userID: String)
    }

    enum Notice: Equatable {
        /// The session expired or was revoked; the user is asked to sign in again.
        case sessionExpired
        /// The account was deleted on request; the app is back to guest mode.
        case accountDeleted
    }

    private(set) var state: State
    /// Nil while loading or when signed out.
    private(set) var me: Me?
    /// Last failure loading `/v1/me`, for the retry screen.
    private(set) var meError: APIError?
    var notice: Notice?

    @ObservationIgnored let auth: AuthService
    @ObservationIgnored let meService: MeService
    @ObservationIgnored let privateData: PrivateDataRegistry
    /// Downloaded profile photos; purged with the account's other private data.
    @ObservationIgnored let photos: ProfilePhotoStore
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var isSigningOut = false

    init(
        state: State = .guest,
        me: Me? = nil,
        auth: AuthService = UnconfiguredAuthService(),
        meService: MeService = UnconfiguredMeService(),
        privateData: PrivateDataRegistry = PrivateDataRegistry(includeSystemCaches: false)
    ) {
        self.state = state
        self.me = me
        self.auth = auth
        self.meService = meService
        self.privateData = privateData
        let photos = ProfilePhotoStore(meService: meService)
        self.photos = photos
        privateData.register("profile-photos", purge: { photos.purge() })
    }

    var isSignedIn: Bool {
        if case .signedIn = state { return true }
        return false
    }

    var userID: String? {
        if case .signedIn(let id) = state { return id }
        return nil
    }

    /// Test and preview hook: marks the session signed in without contacting a server.
    func signIn(userID: String, me: Me? = nil) {
        state = .signedIn(userID: userID)
        self.me = me
    }

    // MARK: - Lifecycle

    /// Restores the saved session at launch and starts watching for revocation.
    func restore() async {
        startWatching()
        guard let user = await auth.restore() else { return }
        state = .signedIn(userID: user.id)
        await refreshMe()
    }

    func signIn(with credential: ProviderCredential) async throws {
        await didAuthenticate(try await auth.signIn(with: credential))
    }

    func sendEmailCode(to email: String) async throws {
        try await auth.sendEmailCode(to: email)
    }

    func verifyEmailCode(_ code: String, email: String) async throws {
        await didAuthenticate(try await auth.verifyEmailCode(code, email: email))
    }

    private func didAuthenticate(_ user: AuthUser) async {
        if let previous = userID, previous != user.id {
            await privateData.purgeAll()
        }
        notice = nil
        me = nil
        meError = nil
        state = .signedIn(userID: user.id)
        await refreshMe()
    }

    func refreshMe() async {
        guard isSignedIn else { return }
        do {
            me = try await meService.fetchMe()
            meError = nil
        } catch APIError.unauthorized {
            await sessionExpired()
        } catch let error as APIError {
            meError = error
        } catch {
            meError = .temporarilyUnavailable
        }
    }

    func updateOnboarding(_ patch: OnboardingPatch) async throws {
        do {
            me = try await meService.updateOnboarding(patch)
        } catch APIError.unauthorized {
            await sessionExpired()
            throw APIError.unauthorized
        } catch APIError.forbidden(let code) {
            // e.g. AGE_REQUIREMENT_NOT_MET: reload so the flow shows the blocked state.
            await refreshMe()
            throw APIError.forbidden(code: code)
        }
    }

    func updateProfile(_ patch: OnboardingPatch) async throws {
        try await applyMe { try await self.meService.updateProfile(patch) }
    }

    func updatePeople(_ setting: PeopleSetting) async throws {
        try await applyMe { try await self.meService.updatePeople(setting) }
    }

    /// `jpeg` must come from `PhotoEncoder`.
    func uploadPhoto(_ jpeg: Data, slot: Int) async throws {
        try await applyMe { try await self.meService.uploadPhoto(jpeg, slot: slot) }
    }

    /// Moves the photo to slot 1, which makes it the avatar.
    func makeMainPhoto(id: String) async throws {
        guard let photos = me?.photos.sorted(by: { $0.slot < $1.slot }).map(\.id) else { return }
        let ids = [id] + photos.filter { $0 != id }
        try await applyMe { try await self.meService.reorderPhotos(ids) }
    }

    func deletePhoto(id: String) async throws {
        try await applyMe { try await self.meService.deletePhoto(id: id) }
        photos.forget(id)
    }

    private func applyMe(_ operation: () async throws -> Me) async throws {
        do {
            me = try await operation()
        } catch APIError.unauthorized {
            await sessionExpired()
            throw APIError.unauthorized
        }
    }

    /// Signs out of this device: stops pushes to this installation, closes realtime
    /// subscriptions, ends the session and removes the account's cached private data.
    func signOut() async {
        guard isSignedIn, !isSigningOut else { return }
        isSigningOut = true
        defer { isSigningOut = false }
        try? await meService.unregisterDevice(installationID: InstallationID.current())
        await privateData.disconnectAll()
        await auth.signOut()
        await endSession()
    }

    /// Deletes the account on the server (which revokes every session), then clears this device
    /// like a sign-out. Push tokens are already removed on the server.
    func deleteAccount() async throws {
        guard isSignedIn, !isSigningOut else { return }
        try await meService.deleteAccount()
        isSigningOut = true
        defer { isSigningOut = false }
        await privateData.disconnectAll()
        await auth.signOut()
        await endSession()
        notice = .accountDeleted
    }

    /// Session revoked or expired: same cleanup as sign-out, then ask to sign in again.
    /// The protected action the user was on stays pending in `ProtectedActionGate`.
    func sessionExpired() async {
        guard isSignedIn, !isSigningOut else { return }
        isSigningOut = true
        defer { isSigningOut = false }
        await privateData.disconnectAll()
        await auth.signOut()
        await endSession()
        notice = .sessionExpired
    }

    private func endSession() async {
        me = nil
        meError = nil
        state = .guest
        await privateData.purgeAll()
    }

    private func startWatching() {
        guard watchTask == nil else { return }
        let ended = auth.sessionEnded()
        watchTask = Task { [weak self] in
            for await _ in ended {
                await self?.sessionExpired()
            }
        }
    }
}

/// Used by Release builds that have no auth server configured.
struct UnconfiguredAuthService: AuthService {
    func restore() async -> AuthUser? { nil }
    func accessToken() async -> String? { nil }
    func sessionEnded() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func signIn(with credential: ProviderCredential) async throws -> AuthUser { throw AuthFailure.providerUnavailable }
    func sendEmailCode(to email: String) async throws { throw AuthFailure.providerUnavailable }
    func verifyEmailCode(_ code: String, email: String) async throws -> AuthUser { throw AuthFailure.providerUnavailable }
    func currentMethods() async throws -> [SignInMethod] { throw AuthFailure.providerUnavailable }
    func link(_ credential: ProviderCredential) async throws -> [SignInMethod] { throw AuthFailure.providerUnavailable }
    func unlink(_ method: SignInMethod) async throws -> [SignInMethod] { throw AuthFailure.providerUnavailable }
    func signOut() async {}
}

struct UnconfiguredMeService: MeService {
    func fetchMe() async throws -> Me { throw APIError.notConfigured }
    func updateOnboarding(_ patch: OnboardingPatch) async throws -> Me { throw APIError.notConfigured }
    func unregisterDevice(installationID: String) async throws {}
    func checkCanLinkProvider() async throws { throw APIError.notConfigured }
}

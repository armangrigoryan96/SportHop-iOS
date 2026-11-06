import Foundation
@testable import SportHop
import Testing

@MainActor
struct ProtectedActionGateTests {
    private func readyMe() -> Me { MockMeService.readyAccount(id: "u1") }

    private func meWithoutPhoto() -> Me {
        Me(id: "u1", accountState: .active,
           onboarding: .init(nextStep: .done, ageVerified: true, skippedSteps: ["photos"], profileMissing: []),
           profile: readyMe().profile, photos: [],
           participation: .init(ready: false, missing: ["approved_photo"], photoReviewPending: false),
           suggestedDisplayName: nil)
    }

    @Test func readyUserRunsActionImmediately() {
        let session = AuthSession(state: .signedIn(userID: "u1"), me: readyMe())
        let gate = ProtectedActionGate(session: session)
        var ran = false

        gate.perform(.createEvent) { ran = true }

        #expect(ran)
        #expect(gate.pendingAction == nil)
    }

    @Test func guestIsAskedToSignInAndActionResumesAfterwards() {
        let session = AuthSession()
        let gate = ProtectedActionGate(session: session)
        var ran = false

        gate.perform(.requestToJoin(eventID: "e1")) { ran = true }

        #expect(!ran)
        #expect(gate.pendingAction == .requestToJoin(eventID: "e1"))
        #expect(gate.isAuthFlowPresented)

        session.signIn(userID: "u1", me: readyMe())
        gate.resume()

        #expect(ran)
        #expect(!gate.isAuthFlowPresented)
    }

    @Test func signedInUserWithUnfinishedOnboardingGoesThroughOnboarding() throws {
        let unfinished = try decodeMe(nextStep: "profile", ready: false)
        let session = AuthSession(state: .signedIn(userID: "u1"), me: unfinished)
        let gate = ProtectedActionGate(session: session)
        var ran = false

        gate.perform(.openChat(eventID: "e1")) { ran = true }
        #expect(!ran)
        #expect(gate.isAuthFlowPresented)

        session.signIn(userID: "u1", me: readyMe())
        gate.resume()
        #expect(ran)
    }

    @Test func joiningNeedsAnApprovedPhotoButChatDoesNot() {
        let session = AuthSession(state: .signedIn(userID: "u1"), me: meWithoutPhoto())
        let gate = ProtectedActionGate(session: session)
        var joined = false
        var chatted = false

        gate.perform(.openChat(eventID: "e1")) { chatted = true }
        gate.perform(.requestToJoin(eventID: "e1")) { joined = true }

        #expect(chatted)
        #expect(!joined)
        #expect(gate.pendingAction == .requestToJoin(eventID: "e1"))
    }

    @Test func cancellingSignInDropsPendingAction() {
        let session = AuthSession()
        let gate = ProtectedActionGate(session: session)
        var ran = false

        gate.perform(.createEvent) { ran = true }
        gate.isAuthFlowPresented = false
        session.signIn(userID: "u1", me: readyMe())
        gate.resume()

        #expect(!ran)
        #expect(gate.pendingAction == nil)
    }

    @Test func resumeWithoutSignInDoesNotRunAction() {
        let session = AuthSession()
        let gate = ProtectedActionGate(session: session)
        var ran = false

        gate.perform(.openChat(eventID: "e1")) { ran = true }
        gate.resume()

        #expect(!ran)
    }

    @Test func intendedActionSurvivesAppBeingKilledDuringLogin() throws {
        let defaults = try #require(UserDefaults(suiteName: "gate-test-\(UUID())"))
        let before = ProtectedActionGate(session: AuthSession(), defaults: defaults)
        before.perform(.requestToJoin(eventID: "e42")) {}

        // Relaunch: a new gate restores the action and reopens the auth flow.
        let session = AuthSession()
        let after = ProtectedActionGate(session: session, defaults: defaults)
        var restored: ProtectedAction?
        after.restoredActionHandler = { restored = $0 }
        after.restorePending()
        #expect(after.pendingAction == .requestToJoin(eventID: "e42"))

        session.signIn(userID: "u1", me: readyMe())
        after.resume()
        #expect(restored == .requestToJoin(eventID: "e42"))
        #expect(defaults.data(forKey: ProtectedActionGate.storageKey) == nil)
    }

    private func decodeMe(nextStep: String, ready: Bool) throws -> Me {
        let json = """
        {"id": "u1", "account_state": "pending",
         "onboarding": {"state": "profile", "next_step": "\(nextStep)", "age_verified": true,
                        "skipped_steps": [], "profile_missing": ["display_name"], "accepted": {}},
         "profile": {"display_name": null, "about": "", "home_city_id": null, "neighborhood": null,
                     "show_countries_played": false, "sports": [], "languages": [], "countries_played": []},
         "photos": [], "participation": {"ready": \(ready), "missing": [], "photo_review_pending": false},
         "suggested_display_name": null}
        """
        return try APIClient.decoder.decode(Me.self, from: Data(json.utf8))
    }
}

@testable import SportHop
import Testing

@MainActor
struct ProtectedActionGateTests {
    @Test func signedInUserRunsActionImmediately() {
        let session = AuthSession(state: .signedIn(userID: "u1"))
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
        #expect(gate.isSignInPresented)

        session.signIn(userID: "u1")
        gate.resume()

        #expect(ran)
        #expect(!gate.isSignInPresented)
    }

    @Test func cancellingSignInDropsPendingAction() {
        let session = AuthSession()
        let gate = ProtectedActionGate(session: session)
        var ran = false

        gate.perform(.createEvent) { ran = true }
        gate.isSignInPresented = false
        session.signIn(userID: "u1")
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
}

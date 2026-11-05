import Observation

/// Current authentication state of the app.
/// Real sign-in (Google / Apple / email OTP) is implemented in SC-02;
/// until then this only distinguishes guest from signed-in.
@MainActor
@Observable
final class AuthSession {
    enum State: Equatable {
        case guest
        case signedIn(userID: String)
    }

    private(set) var state: State

    init(state: State = .guest) {
        self.state = state
    }

    var isSignedIn: Bool {
        if case .signedIn = state { return true }
        return false
    }

    func signIn(userID: String) {
        state = .signedIn(userID: userID)
    }

    func signOut() {
        state = .guest
    }
}

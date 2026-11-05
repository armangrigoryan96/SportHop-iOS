import Observation

/// Actions that require a signed-in account. Guests can browse,
/// but triggering one of these opens sign-in first.
enum ProtectedAction: Equatable {
    case signIn
    case createEvent
    case requestToJoin(eventID: String)
    case openChat(eventID: String)
}

/// Runs protected actions immediately for signed-in users; for guests it
/// remembers the intended action, asks for sign-in and resumes it afterwards.
@MainActor
@Observable
final class ProtectedActionGate {
    private let session: AuthSession
    private var pendingHandler: (() -> Void)?

    /// The action waiting for sign-in. Non-nil means the sign-in sheet is shown.
    private(set) var pendingAction: ProtectedAction?

    init(session: AuthSession) {
        self.session = session
    }

    var isSignInPresented: Bool {
        get { pendingAction != nil }
        set { if !newValue { cancel() } }
    }

    func perform(_ action: ProtectedAction, handler: @escaping () -> Void) {
        if session.isSignedIn {
            handler()
        } else {
            pendingAction = action
            pendingHandler = handler
        }
    }

    /// Call after a successful sign-in to continue where the user left off.
    func resume() {
        let handler = pendingHandler
        pendingAction = nil
        pendingHandler = nil
        if session.isSignedIn { handler?() }
    }

    func cancel() {
        pendingAction = nil
        pendingHandler = nil
    }
}

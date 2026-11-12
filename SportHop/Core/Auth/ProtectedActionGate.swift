import Foundation
import Observation

/// Actions that need an account. Guests can browse; these open sign-in and onboarding first.
enum ProtectedAction: Codable, Equatable {
    case signIn
    case createEvent
    case requestToJoin(eventID: String)
    case openChat(eventID: String)

    /// Hosting and joining also need a photo (approved or in review). The server re-checks on every command;
    /// this only decides what the app explains before trying.
    var needsParticipation: Bool {
        switch self {
        case .createEvent, .requestToJoin: true
        case .signIn, .openChat: false
        }
    }
}

/// Runs protected actions right away when the account is ready. Otherwise it remembers the
/// intended action, shows sign-in and onboarding, and resumes the action afterwards.
/// The intended action survives the app being killed during sign-in.
@MainActor
@Observable
final class ProtectedActionGate {
    static let storageKey = "pendingProtectedAction"

    private let session: AuthSession
    private let defaults: UserDefaults?
    private var pendingHandler: (() -> Void)?

    /// The action waiting for sign-in/onboarding. Non-nil means the auth flow is shown.
    private(set) var pendingAction: ProtectedAction?

    /// Continues an action restored after relaunch, whose original closure is gone
    /// (e.g. navigates back to the event).
    @ObservationIgnored var restoredActionHandler: ((ProtectedAction) -> Void)?

    init(session: AuthSession, defaults: UserDefaults? = nil) {
        self.session = session
        self.defaults = defaults
    }

    var isAuthFlowPresented: Bool {
        get { pendingAction != nil }
        set { if !newValue { cancel() } }
    }

    func perform(_ action: ProtectedAction, handler: @escaping () -> Void) {
        if isSatisfied(action) {
            handler()
            return
        }
        pendingAction = action
        pendingHandler = handler
        persist(action)
    }

    func isSatisfied(_ action: ProtectedAction) -> Bool {
        guard session.isSignedIn, let me = session.me, me.isOnboardingFinished else { return false }
        return !action.needsParticipation || me.participation.ready
    }

    /// Call whenever sign-in or onboarding progresses; runs the action once it is allowed.
    func resume() {
        guard let action = pendingAction, isSatisfied(action) else { return }
        let handler = pendingHandler
        clear()
        if let handler {
            handler()
        } else {
            restoredActionHandler?(action)
        }
    }

    func cancel() {
        clear()
    }

    /// At launch: reopen the auth flow for an action interrupted by the app being killed.
    func restorePending() {
        guard pendingAction == nil,
              let data = defaults?.data(forKey: Self.storageKey),
              let action = try? JSONDecoder().decode(ProtectedAction.self, from: data) else { return }
        pendingAction = action
    }

    private func clear() {
        pendingAction = nil
        pendingHandler = nil
        defaults?.removeObject(forKey: Self.storageKey)
    }

    private func persist(_ action: ProtectedAction) {
        guard let defaults, let data = try? JSONEncoder().encode(action) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

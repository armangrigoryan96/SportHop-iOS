import Foundation
import Observation
import UserNotifications

/// Where a link or a notification tap leads. Only event IDs are taken from outside: no other
/// hosts, paths or redirect URLs. The event screen itself decides what the viewer may see.
enum DeepLink: Equatable, Sendable {
    case event(id: String)
    case chat(eventID: String)

    /// `sporthop://events/<uuid>` or `sporthop://events/<uuid>/chat`.
    init?(url: URL) {
        guard url.scheme?.lowercased() == "sporthop", url.host()?.lowercased() == "events" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let id = Self.eventID(parts.first) else { return nil }
        switch parts.count {
        case 1: self = .event(id: id)
        case 2 where parts[1] == "chat": self = .chat(eventID: id)
        default: return nil
        }
    }

    /// A push payload: `event_id` plus `type`. Chat activity opens the chat.
    init?(eventID: String?, type: String?) {
        guard let id = Self.eventID(eventID) else { return nil }
        self = type == "chat_activity" ? .chat(eventID: id) : .event(id: id)
    }

    private static func eventID(_ text: String?) -> String? {
        guard let text, let uuid = UUID(uuidString: text) else { return nil }
        return uuid.uuidString.lowercased()
    }
}

/// Hands links and notification taps to the tabs, and knows which chat is on screen so its pushes
/// don't show as banners.
@MainActor
@Observable
final class NotificationRouter {
    /// Notification delegate callbacks have no environment, so they reach the one instance here.
    static let shared = NotificationRouter()

    /// Waiting to be opened by RootTabView.
    var pending: DeepLink?
    /// False until the saved session is restored at launch, so a link doesn't ask a signed-in
    /// user to sign in.
    var isReady = false
    @ObservationIgnored var openChatEventID: String?
    /// A notification arrived while the app was open (refreshes the inbox).
    @ObservationIgnored var onForegroundNotification: (@MainActor () -> Void)?

    func takePending() -> DeepLink? {
        guard isReady, let link = pending else { return nil }
        pending = nil
        return link
    }

    fileprivate func presentation(for link: DeepLink?) -> UNNotificationPresentationOptions {
        onForegroundNotification?()
        if case .chat(let id) = link, id == openChatEventID { return [] }
        return [.banner, .list, .sound]
    }
}

final class NotificationCenterDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = NotificationCenterDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let link = Self.link(notification.request.content.userInfo)
        return await NotificationRouter.shared.presentation(for: link)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let link = Self.link(response.notification.request.content.userInfo) else { return }
        await MainActor.run { NotificationRouter.shared.pending = link }
    }

    private static func link(_ info: [AnyHashable: Any]) -> DeepLink? {
        DeepLink(eventID: info["event_id"] as? String, type: info["type"] as? String)
    }
}

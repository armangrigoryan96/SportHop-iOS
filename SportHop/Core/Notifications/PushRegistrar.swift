import Observation
import UIKit
import UserNotifications

/// Notification permission and this installation's push token.
///
/// The app asks for permission only after the first join request or publication, never at launch.
/// A token is registered for the signed-in account; signing out unregisters it (AuthSession).
/// Without the push entitlement (no paid Apple team yet) iOS never hands out a token, and the
/// inbox keeps working on its own.
@MainActor
@Observable
final class PushRegistrar {
    /// AppDelegate callbacks have no environment, so they reach the one instance here.
    static let shared = PushRegistrar()

    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    @ObservationIgnored private var service: NotificationService = UnconfiguredNotificationService()
    @ObservationIgnored private var isSignedIn: @MainActor () -> Bool = { false }
    @ObservationIgnored private var token: String?

    func configure(service: NotificationService, isSignedIn: @escaping @MainActor () -> Bool) {
        self.service = service
        self.isSignedIn = isSignedIn
    }

    /// Reads the current permission (it can change in iOS Settings) and asks iOS for a token when allowed.
    func refreshStatus() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        if authorization == .authorized || authorization == .provisional {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    /// iOS shows its dialog only while the choice is undecided; afterwards this does nothing.
    func askAfterFirstAction() async {
        guard await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
        await refreshStatus()
    }

    func didRegister(deviceToken: Data) {
        token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { await upload() }
    }

    /// Called again after each sign-in, so the token follows the account on this phone.
    func upload() async {
        guard let token, isSignedIn() else { return }
        try? await service.registerDevice(installationID: InstallationID.current(), token: token)
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Set before launch finishes, so a tap that started the app is delivered too.
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = NotificationCenterDelegate.shared
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushRegistrar.shared.didRegister(deviceToken: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // No push entitlement or no network: the inbox still works.
    }
}

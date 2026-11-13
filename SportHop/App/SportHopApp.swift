import GoogleSignIn
import SwiftUI

@main
struct SportHopApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var session: AuthSession
    @State private var gate: ProtectedActionGate
    @State private var network = NetworkMonitor()
    @State private var configStore = ConfigStore(service: AppEnvironment.current.makeConfigService(),
                                                  cacheURL: ConfigStore.defaultCacheURL)
    @State private var analytics: Analytics
    @State private var inbox: InboxStore
    private let pushRegistrar = PushRegistrar.shared
    private let router = NotificationRouter.shared
    private let eventService: EventService
    private let hostEventService: HostEventService
    private let membershipService: MembershipService
    private let myEventsService: MyEventsService
    private let chatService: ChatService
    private let chatRealtime: ChatRealtime
    private let notificationService: NotificationService
    private let safetyService: SafetyService
    private let peopleService: PeopleService
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AppLanguage.storageKey) private var language: AppLanguage = .system

    init() {
        let environment = AppEnvironment.current
        let session = environment.makeSession()
        let auth = session.auth
        _session = State(initialValue: session)
        _gate = State(initialValue: ProtectedActionGate(session: session, defaults: .standard))
        eventService = environment.makeEventService(auth: auth)
        hostEventService = environment.makeHostEventService(auth: auth)
        membershipService = environment.makeMembershipService(auth: auth)
        myEventsService = environment.makeMyEventsService(auth: auth)
        chatService = environment.makeChatService(auth: auth)
        safetyService = environment.makeSafetyService(auth: auth)
        peopleService = environment.makePeopleService(auth: auth)
        let chatRealtime = environment.makeChatRealtime(auth: auth)
        self.chatRealtime = chatRealtime
        // Closes chat subscriptions while the session is still valid.
        session.privateData.register("chat-realtime", disconnect: { await chatRealtime.disconnect() })
        let notificationService = environment.makeNotificationService(auth: auth)
        self.notificationService = notificationService
        let inbox = InboxStore(service: notificationService)
        _inbox = State(initialValue: inbox)
        session.privateData.register("inbox", purge: { inbox.clear() })
        PushRegistrar.shared.configure(service: notificationService, isSignedIn: { session.isSignedIn })
        NotificationRouter.shared.onForegroundNotification = {
            if session.isSignedIn { Task { await inbox.refresh() } }
        }
        _analytics = State(initialValue: Analytics(sink: environment.makeAnalyticsSink(tokenProvider: { await auth.accessToken() })))
        GoogleSignInFlow.configure(clientID: environment.googleClientID)
        session.privateData.register("google-sdk", purge: { GoogleSignInFlow.signOut() })
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                // Navigation titles and tab labels are cached by UIKit and don't follow a
                // locale change; rebuilding the tabs applies the new language everywhere.
                .id(language)
                .environment(session)
                .environment(gate)
                .environment(network)
                .environment(configStore)
                .environment(analytics)
                .environment(inbox)
                .environment(pushRegistrar)
                .environment(router)
                .environment(\.notificationService, notificationService)
                .environment(\.eventService, eventService)
                .environment(\.hostEventService, hostEventService)
                .environment(\.membershipService, membershipService)
                .environment(\.myEventsService, myEventsService)
                .environment(\.chatService, chatService)
                .environment(\.chatRealtime, chatRealtime)
                .environment(\.safetyService, safetyService)
                .environment(\.peopleService, peopleService)
                .environment(\.locale, language.locale())
                .onOpenURL { url in
                    if let link = DeepLink(url: url) {
                        router.pending = link
                    } else {
                        _ = GIDSignIn.sharedInstance.handle(url)
                    }
                }
                .task {
                    analytics.track(.appOpened)
                    // Reopens sign-in/onboarding interrupted by the app being killed.
                    gate.restorePending()
                    await session.restore()
                    gate.resume()
                    router.isReady = true
                }
                .task {
                    await configStore.load()
                }
                // A new account on this phone: its own inbox and the push token moved to it.
                .task(id: session.userID) {
                    guard session.isSignedIn else { return }
                    await inbox.refresh()
                    await pushRegistrar.refreshStatus()
                    await pushRegistrar.upload()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                Task { await analytics.flush() }
            }
            if phase == .active {
                Task { await chatRealtime.refreshAuth() }
                Task {
                    await pushRegistrar.refreshStatus()
                    if session.isSignedIn { await inbox.refresh() }
                }
                // Moderators may have reviewed a photo or changed the account meanwhile.
                Task { await session.refreshMe() }
            }
        }
        .onChange(of: network.isOnline) { _, online in
            if online { Task { await configStore.refreshIfStale() } }
        }
    }
}

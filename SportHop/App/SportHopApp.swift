import GoogleSignIn
import SwiftUI

@main
struct SportHopApp: App {
    @State private var session: AuthSession
    @State private var gate: ProtectedActionGate
    @State private var network = NetworkMonitor()
    @State private var configStore = ConfigStore(service: AppEnvironment.current.makeConfigService(),
                                                  cacheURL: ConfigStore.defaultCacheURL)
    @State private var analytics: Analytics
    private let eventService: EventService
    private let hostEventService: HostEventService
    private let membershipService: MembershipService
    private let myEventsService: MyEventsService
    private let chatService: ChatService
    private let chatRealtime: ChatRealtime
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
        let chatRealtime = environment.makeChatRealtime(auth: auth)
        self.chatRealtime = chatRealtime
        // Closes chat subscriptions while the session is still valid.
        session.privateData.register("chat-realtime", disconnect: { await chatRealtime.disconnect() })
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
                .environment(\.eventService, eventService)
                .environment(\.hostEventService, hostEventService)
                .environment(\.membershipService, membershipService)
                .environment(\.myEventsService, myEventsService)
                .environment(\.chatService, chatService)
                .environment(\.chatRealtime, chatRealtime)
                .environment(\.locale, language.locale())
                .onOpenURL { url in
                    _ = GIDSignIn.sharedInstance.handle(url)
                }
                .task {
                    analytics.track(.appOpened)
                    // Reopens sign-in/onboarding interrupted by the app being killed.
                    gate.restorePending()
                    await session.restore()
                    gate.resume()
                }
                .task {
                    await configStore.load()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                Task { await analytics.flush() }
            }
            if phase == .active {
                Task { await chatRealtime.refreshAuth() }
            }
        }
        .onChange(of: network.isOnline) { _, online in
            if online { Task { await configStore.refreshIfStale() } }
        }
    }
}

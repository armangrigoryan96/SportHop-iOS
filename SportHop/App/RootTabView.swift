import SwiftUI

enum AppTab: String, Hashable, CaseIterable {
    case discover, myEvents, chat
}

/// Each tab owns its own NavigationStack so its local navigation
/// state is preserved when the user switches tabs.
struct RootTabView: View {
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(AuthSession.self) private var session
    @Environment(NetworkMonitor.self) private var network
    @Environment(Analytics.self) private var analytics
    @Environment(NotificationRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.chatService) private var chatService
    @Environment(\.chatRealtime) private var realtime
    /// Kept across the rebuild that follows a language change.
    @SceneStorage("selectedTab") private var selection: AppTab = .discover
    @State private var discoverPath = NavigationPath()
    @State private var chatPath: [ChatRoute] = []
    /// Kept here, not in the Chat tab, so the tab badge counts unread messages from launch (ticket 29).
    @State private var chats = ChatListModel()

    var body: some View {
        @Bindable var gate = gate
        TabView(selection: $selection) {
            NavigationStack(path: $discoverPath) {
                DiscoverView()
                    .navigationDestination(for: LinkedEvent.self) { EventDetailsView(eventID: $0.id) }
            }
                .tabItem { Label("Discover", systemImage: "magnifyingglass") }
                .tag(AppTab.discover)

            NavigationStack { MyEventsView(onDiscover: { selection = .discover }) }
                .tabItem { Label("My events", systemImage: "calendar") }
                .tag(AppTab.myEvents)

            NavigationStack(path: $chatPath) { ChatListView(model: chats) }
                .tabItem { Label("Chat", systemImage: "bubble.left") }
                .badge(chats.unreadTotal)
                .tag(AppTab.chat)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !network.isOnline {
                OfflineBanner()
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.default, value: network.isOnline)
        .sheet(isPresented: $gate.isAuthFlowPresented) {
            AuthFlowView()
        }
        .onChange(of: gate.isAuthFlowPresented) { _, isPresented in
            if isPresented && !session.isSignedIn { analytics.track(.signInPrompted) }
        }
        .onChange(of: session.notice) { _, notice in
            // Session expired: ask to sign in again. Tabs keep their navigation state,
            // so the user returns to where they were.
            if notice == .sessionExpired && gate.pendingAction == nil {
                gate.perform(.signIn) {}
            }
        }
        .alert(Text("Your account was deleted"), isPresented: Binding(
            get: { session.notice == .accountDeleted }, set: { if !$0 { session.notice = nil } })) {
            Button("OK", role: .cancel) { selection = .discover }
        } message: {
            Text("You're signed out. Your personal data is removed from SportHop within seven days.")
        }
        .onAppear {
            gate.restoredActionHandler = { action in
                switch action {
                case .signIn: break
                case .createEvent: selection = .discover
                // Back to where sign-in started after the app was killed.
                case .requestToJoin(let id): open(.event(id: id))
                case .openChat(let id): open(.chat(eventID: id))
                }
            }
            openPending()
        }
        // Links and notification taps; held until the saved session is restored at launch.
        .onChange(of: router.pending) { _, _ in openPending() }
        .onChange(of: router.isReady) { _, _ in openPending() }
        // New messages and membership changes update the chat list and the badge.
        .task(id: session.userID) {
            chats = ChatListModel()
            guard let userID = session.userID else { return }
            await chats.load(chatService)
            for await _ in realtime.signals(eventID: nil, userID: userID) {
                // A burst of messages costs one reload.
                try? await Task.sleep(for: .milliseconds(500))
                await chats.load(chatService)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reloadChats() }
        }
        .onChange(of: network.isOnline) { _, online in
            if online { reloadChats() }
        }
    }

    private func reloadChats() {
        guard session.isSignedIn else { return }
        Task { await chats.load(chatService) }
    }

    private func openPending() {
        if let link = router.takePending() { open(link) }
    }

    /// Events open for everyone (the event screen shows what the viewer may see); chats need an
    /// account, so guests sign in first and land in the chat afterwards.
    private func open(_ link: DeepLink) {
        switch link {
        case .event(let id):
            selection = .discover
            discoverPath = NavigationPath([LinkedEvent(id: id)])
        case .chat(let id):
            gate.perform(.openChat(eventID: id)) {
                selection = .chat
                chatPath = [ChatRoute(eventID: id, title: nil)]
            }
        }
    }
}

/// An event opened from a link or notification.
struct LinkedEvent: Hashable {
    let id: String
}

#if DEBUG
#Preview {
    let session = AuthSession()
    RootTabView()
        .environment(session)
        .environment(ProtectedActionGate(session: session))
        .environment(NetworkMonitor(isOnline: false))
        .environment(ConfigStore(service: MockConfigService()))
        .environment(Analytics(sink: LoggingAnalyticsSink()))
        .environment(InboxStore(service: UnconfiguredNotificationService()))
        .environment(PushRegistrar.shared)
        .environment(NotificationRouter.shared)
}
#endif

import SwiftUI

enum AppTab: String, Hashable, CaseIterable {
    case discover, myEvents, chat, profile
}

/// Each tab owns its own NavigationStack so its local navigation
/// state is preserved when the user switches tabs.
struct RootTabView: View {
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(AuthSession.self) private var session
    @Environment(NetworkMonitor.self) private var network
    @Environment(Analytics.self) private var analytics
    /// Kept across the rebuild that follows a language change.
    @SceneStorage("selectedTab") private var selection: AppTab = .discover

    var body: some View {
        @Bindable var gate = gate
        TabView(selection: $selection) {
            NavigationStack { DiscoverView() }
                .tabItem { Label("Discover", systemImage: "magnifyingglass") }
                .tag(AppTab.discover)

            NavigationStack { MyEventsView(onDiscover: { selection = .discover }) }
                .tabItem { Label("My events", systemImage: "calendar") }
                .tag(AppTab.myEvents)

            NavigationStack { ChatListView() }
                .tabItem { Label("Chat", systemImage: "bubble.left") }
                .tag(AppTab.chat)

            NavigationStack { ProfileView() }
                .tabItem { Label("Profile", systemImage: "person") }
                .tag(AppTab.profile)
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
        .onAppear {
            gate.restoredActionHandler = { action in
                switch action {
                case .signIn: break
                case .createEvent: selection = .discover
                // Event details (SC-04) and chat (SC-08) will open the event itself.
                case .requestToJoin: selection = .discover
                case .openChat: selection = .chat
                }
            }
        }
    }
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
}
#endif

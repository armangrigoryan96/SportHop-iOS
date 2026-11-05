import SwiftUI

enum AppTab: Hashable, CaseIterable {
    case discover, myEvents, chat, profile
}

/// Each tab owns its own NavigationStack so its local navigation
/// state is preserved when the user switches tabs.
struct RootTabView: View {
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(NetworkMonitor.self) private var network
    @Environment(Analytics.self) private var analytics
    @State private var selection: AppTab = .discover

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
        .sheet(isPresented: $gate.isSignInPresented) {
            SignInView()
        }
        .onChange(of: gate.isSignInPresented) { _, isPresented in
            if isPresented { analytics.track(.signInPrompted) }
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

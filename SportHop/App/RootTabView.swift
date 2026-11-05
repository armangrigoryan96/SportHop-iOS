import SwiftUI

enum AppTab: Hashable, CaseIterable {
    case discover, myEvents, chat, profile
}

/// Each tab owns its own NavigationStack so its local navigation
/// state is preserved when the user switches tabs.
struct RootTabView: View {
    @State private var selection: AppTab = .discover

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack { DiscoverView() }
                .tabItem { Label("Discover", systemImage: "magnifyingglass") }
                .tag(AppTab.discover)

            NavigationStack { MyEventsView() }
                .tabItem { Label("My events", systemImage: "calendar") }
                .tag(AppTab.myEvents)

            NavigationStack { ChatListView() }
                .tabItem { Label("Chat", systemImage: "bubble.left") }
                .tag(AppTab.chat)

            NavigationStack { ProfileView() }
                .tabItem { Label("Profile", systemImage: "person") }
                .tag(AppTab.profile)
        }
    }
}

#Preview {
    RootTabView()
}

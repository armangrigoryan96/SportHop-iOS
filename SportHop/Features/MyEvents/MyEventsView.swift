import SwiftUI

struct MyEventsView: View {
    var onDiscover: () -> Void = {}

    var body: some View {
        // Real Upcoming / Hosting / Past lists arrive in SC-07.
        CenteredScrollView {
            EmptyStateView(
                systemImage: "calendar",
                title: "No events yet",
                message: "Find a game nearby or host your own.",
                actionTitle: "Discover events",
                action: onDiscover
            )
        }
        .background(Theme.Colors.background)
        .navigationTitle("My events")
    }
}

#Preview {
    NavigationStack { MyEventsView() }
}

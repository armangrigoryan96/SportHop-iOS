import SwiftUI

struct ChatListView: View {
    var body: some View {
        // Event conversations arrive in SC-08.
        CenteredScrollView {
            EmptyStateView(
                systemImage: "bubble.left.and.bubble.right",
                title: "No chats yet",
                message: "Event chat opens after the host accepts your request."
            )
        }
        .background(Theme.Colors.background)
        .navigationTitle("Chat")
    }
}

#Preview {
    NavigationStack { ChatListView() }
}

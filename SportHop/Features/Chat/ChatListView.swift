import SwiftUI

struct ChatListView: View {
    var body: some View {
        Text("Event chat opens after approval")
            .navigationTitle("Chat")
    }
}

#Preview {
    NavigationStack { ChatListView() }
}

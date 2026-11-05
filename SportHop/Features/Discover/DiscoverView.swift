import SwiftUI

struct DiscoverView: View {
    var body: some View {
        Text("Find your next game")
            .navigationTitle("Discover")
    }
}

#Preview {
    NavigationStack { DiscoverView() }
}

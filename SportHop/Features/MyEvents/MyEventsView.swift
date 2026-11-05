import SwiftUI

struct MyEventsView: View {
    var body: some View {
        Text("Upcoming, Hosting and Past events")
            .navigationTitle("My events")
    }
}

#Preview {
    NavigationStack { MyEventsView() }
}

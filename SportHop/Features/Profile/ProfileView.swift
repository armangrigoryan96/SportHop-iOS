import SwiftUI

struct ProfileView: View {
    var body: some View {
        Text("Your profile")
            .navigationTitle("Profile")
    }
}

#Preview {
    NavigationStack { ProfileView() }
}

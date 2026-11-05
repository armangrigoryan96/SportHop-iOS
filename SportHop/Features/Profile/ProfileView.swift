import SwiftUI

struct ProfileView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ProtectedActionGate.self) private var gate

    var body: some View {
        CenteredScrollView {
            VStack(spacing: Theme.Spacing.medium) {
                if session.isSignedIn {
                    Text("Your profile")
                    Button("Sign out") { session.signOut() }
                        .buttonStyle(.secondary)
                } else {
                    Text("Sign in to create your profile")
                    Button("Sign in") { gate.perform(.signIn) {} }
                        .buttonStyle(.primary)
                }

                LanguagePicker()

                #if DEBUG
                NavigationLink("Design system") { DesignSystemCatalogView() }
                #endif
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(Theme.Spacing.medium)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle("Profile")
    }
}

#Preview {
    let session = AuthSession()
    NavigationStack { ProfileView() }
        .environment(session)
        .environment(ProtectedActionGate(session: session))
}

import SwiftUI

struct ProfileView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ProtectedActionGate.self) private var gate
    @State private var isSigningOut = false

    var body: some View {
        CenteredScrollView {
            VStack(spacing: Theme.Spacing.medium) {
                if session.isSignedIn {
                    signedIn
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

    @ViewBuilder
    private var signedIn: some View {
        if let me = session.me {
            Text(verbatim: me.profile.displayName ?? "")
                .font(Theme.Fonts.title)
            if !me.isOnboardingFinished {
                Button("Finish setting up your profile") { gate.perform(.signIn) {} }
                    .buttonStyle(.primary)
            } else if me.participation.photoReviewPending {
                Label("Your photo is being reviewed", systemImage: "hourglass")
                    .font(Theme.Fonts.caption)
            } else if !me.participation.ready {
                Label("Add an approved photo to join or host events", systemImage: "person.crop.square.badge.camera")
                    .font(Theme.Fonts.caption)
            }
        } else {
            Text("Your profile")
        }

        NavigationLink("Sign-in methods") { SignInMethodsView() }

        Button("Sign out") {
            isSigningOut = true
            Task {
                await session.signOut()
                isSigningOut = false
            }
        }
        .buttonStyle(.secondary)
        .disabled(isSigningOut)
    }
}

#Preview {
    let session = AuthSession()
    NavigationStack { ProfileView() }
        .environment(session)
        .environment(ProtectedActionGate(session: session))
}

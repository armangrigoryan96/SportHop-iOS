import SwiftUI

/// Placeholder sign-in screen. Google / Apple / email OTP arrive in SC-02.
struct SignInView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(Analytics.self) private var analytics

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("Sign in to continue")
                    .font(.title2.bold())
                Text("Browse freely as a guest. Hosting, joining and chat need an account.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)

                #if DEBUG
                Button("Continue as test user") {
                    session.signIn(userID: "debug-user")
                    analytics.track(.signInCompleted)
                    gate.resume()
                }
                .buttonStyle(.borderedProminent)
                #endif
            }
            .padding(24)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { gate.cancel() }
                }
            }
        }
    }
}

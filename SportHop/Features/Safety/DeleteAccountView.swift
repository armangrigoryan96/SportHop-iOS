import SwiftUI

/// Settings → Delete account. Says exactly what happens, asks once more, then deletes. The server
/// needs a sign-in from the last 10 minutes, so an older session is asked to sign in again first.
struct DeleteAccountView: View {
    @Environment(AuthSession.self) private var session
    @State private var isConfirming = false
    @State private var isBusy = false
    @State private var message: LocalizedStringKey?
    @State private var needsSignIn = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                Text("Deleting your account can't be undone.")
                    .font(Theme.Fonts.headline)
                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    effect("Your profile is hidden and you're signed out on all devices right away.", systemImage: "eye.slash")
                    effect("Upcoming events you host are cancelled, and everyone who joined is told.", systemImage: "calendar.badge.minus")
                    effect("You leave the upcoming events you joined.", systemImage: "person.badge.minus")
                    // swiftlint:disable:next line_length
                    effect("Within seven days we remove your photos, profile, messages and other personal data. Past events stay, with “Deleted member” as the organizer.", systemImage: "trash")
                    // swiftlint:disable:next line_length
                    effect("Payments you arranged outside SportHop aren't affected. Settle them with the other person.", systemImage: "banknote")
                }
                if let message {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.error)
                }
                if needsSignIn {
                    Button("Sign out to sign in again") { Task { await session.signOut() } }
                        .buttonStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                Button(role: .destructive) {
                    isConfirming = true
                } label: {
                    if isBusy { ProgressView().tint(Theme.Colors.onPrimary) } else { Text("Delete account") }
                }
                .buttonStyle(.primary)
                .frame(maxWidth: .infinity)
                .disabled(isBusy)
            }
            .padding(Theme.Spacing.large)
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle("Delete account")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete your account for good?", isPresented: $isConfirming, titleVisibility: .visible) {
            Button("Delete account", role: .destructive) { Task { await delete() } }
            Button("Keep account", role: .cancel) {}
        }
    }

    private func effect(_ text: LocalizedStringKey, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(Theme.Fonts.body)
    }

    private func delete() async {
        isBusy = true
        message = nil
        needsSignIn = false
        defer { isBusy = false }
        do {
            try await session.deleteAccount()
        } catch APIError.forbidden("REAUTHENTICATION_REQUIRED") {
            message = "For your security, sign in again and delete your account within 10 minutes."
            needsSignIn = true
        } catch {
            message = "Check your connection and try again."
        }
    }
}

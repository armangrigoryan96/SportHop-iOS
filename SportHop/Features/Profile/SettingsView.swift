import SwiftUI

/// Settings: UI language, notifications, sign-in methods, legal documents and sign out.
/// Blocked members, own reports and Delete account (SC-10).
struct SettingsView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ConfigStore.self) private var configStore
    @State private var isSigningOut = false

    var body: some View {
        List {
            Section {
                LanguagePicker()
                NavigationLink { NotificationSettingsView() } label: {
                    Label("Notifications", systemImage: "bell")
                }
            }

            if session.isSignedIn {
                Section {
                    NavigationLink { PeopleSettingsView() } label: {
                        Label("Show me in People", systemImage: "person.2")
                    }
                    NavigationLink { SignInMethodsView() } label: {
                        Label("Sign-in methods", systemImage: "person.badge.key")
                    }
                }
                Section {
                    NavigationLink { BlockedMembersView() } label: {
                        Label("Blocked members", systemImage: "hand.raised.slash")
                    }
                    NavigationLink { MyReportsView() } label: {
                        Label("My reports", systemImage: "flag")
                    }
                }
            }

            if let documents = configStore.config?.legalDocuments {
                Section {
                    if let terms = documents["terms"] {
                        Link(destination: terms.url) { Label("Terms of service", systemImage: "doc.text") }
                    }
                    if let privacy = documents["privacy"] {
                        Link(destination: privacy.url) { Label("Privacy policy", systemImage: "hand.raised") }
                    }
                }
            }

            if session.isSignedIn {
                Section {
                    NavigationLink { DeleteAccountView() } label: {
                        Label("Delete account", systemImage: "person.crop.circle.badge.xmark")
                    }
                    Button("Sign out", role: .destructive) {
                        isSigningOut = true
                        Task {
                            await session.signOut()
                            isSigningOut = false
                        }
                    }
                    .disabled(isSigningOut)
                }
            }

            #if DEBUG
            Section {
                NavigationLink("Design system") { DesignSystemCatalogView() }
            }
            #endif
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .scrollContentBackground(.hidden)
        .background(Theme.Colors.background)
        .navigationTitle("Settings")
        .task { if configStore.config == nil { await configStore.load() } }
    }
}

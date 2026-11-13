import SwiftUI

/// Settings: UI language, notifications, sign-in methods, blocked members, own reports,
/// support, legal documents, Delete account and sign out.
struct SettingsView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ConfigStore.self) private var configStore
    @State private var isSigningOut = false
    @State private var isChoosingSupportApp = false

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

            if let mail = supportMail {
                Section {
                    Button { contactSupport(mail) } label: {
                        Label("Contact support", systemImage: "envelope")
                    }
                    .confirmationDialog("Contact support", isPresented: $isChoosingSupportApp) {
                        ForEach(mail.installedApps, id: \.url) { app in
                            Button(LocalizedStringKey(app.name)) { UIApplication.shared.open(app.url) }
                        }
                    } message: {
                        Text(verbatim: mail.email)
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

    private var supportMail: SupportMail? {
        guard let email = configStore.config?.supportEmail, !email.isEmpty else { return nil }
        return SupportMail(email: email, userID: session.userID)
    }

    /// Opens the only installed mail app, or asks when there are two. With none, `mailto:`
    /// lets iOS offer to restore Mail.
    private func contactSupport(_ mail: SupportMail) {
        let apps = mail.installedApps
        if apps.count > 1 {
            isChoosingSupportApp = true
        } else if let url = apps.first?.url ?? mail.mailURL {
            UIApplication.shared.open(url)
        }
    }
}

/// A message to support with the app version and user ID, so support can find the account.
struct SupportMail {
    let email: String
    let userID: String?
    var appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    var build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"

    static let subject = "SportHop support"

    var details: String {
        "App version: \(appVersion) (\(build))\nUser ID: \(userID ?? "not signed in")\nPlatform: iOS"
    }

    var body: String { "\n\n—\n\(details)" }

    /// Mail and Gmail, only those that can open (`mailto:` asks to restore Mail if it was deleted).
    var installedApps: [(name: String, url: URL)] {
        [("Mail", mailURL), ("Gmail", gmailURL)].compactMap { name, url in
            guard let url, UIApplication.shared.canOpenURL(url) else { return nil }
            return (name, url)
        }
    }

    var mailURL: URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = email
        components.queryItems = [URLQueryItem(name: "subject", value: Self.subject), URLQueryItem(name: "body", value: body)]
        return components.url
    }

    var gmailURL: URL? {
        var components = URLComponents(string: "googlegmail:///co")
        components?.queryItems = [
            URLQueryItem(name: "to", value: email),
            URLQueryItem(name: "subject", value: Self.subject),
            URLQueryItem(name: "body", value: body)
        ]
        return components?.url
    }
}

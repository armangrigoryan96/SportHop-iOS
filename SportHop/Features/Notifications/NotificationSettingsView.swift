import SwiftUI

/// Settings → Notifications: iOS permission plus which pushes the server sends. The inbox and
/// account messages stay in the app whatever is chosen here; single chats are muted in the chat.
struct NotificationSettingsView: View {
    @Environment(AuthSession.self) private var session
    @Environment(PushRegistrar.self) private var registrar
    @Environment(\.notificationService) private var service
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var settings: NotificationSettings?
    @State private var failed = false
    @State private var saveFailed = false

    var body: some View {
        List {
            Section {
                permissionRow
            } footer: {
                Text("Your inbox in the app works even with notifications off.")
            }

            if session.isSignedIn {
                Section {
                    if let settings {
                        toggle("Event updates", systemImage: "calendar", value: settings.eventUpdates) { $0.eventUpdates = $1 }
                        toggle("Reminders", systemImage: "alarm", value: settings.reminders) { $0.reminders = $1 }
                        toggle("Chat messages", systemImage: "bubble.left", value: settings.chatMessages) { $0.chatMessages = $1 }
                    } else if failed {
                        Button("Try again") { Task { await load() } }
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                } header: {
                    Text("Send me")
                } footer: {
                    if saveFailed {
                        Text("Not saved. Check your connection.").foregroundStyle(Theme.Colors.error)
                    } else {
                        Text("Reminders come 24 and 2 hours before the start. To silence one chat, mute it in the chat.")
                    }
                }
            }
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .scrollContentBackground(.hidden)
        .background(Theme.Colors.background)
        .navigationTitle("Notifications")
        .task { await registrar.refreshStatus() }
        .task(id: session.userID) { await load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await registrar.refreshStatus() } }
        }
    }

    @ViewBuilder private var permissionRow: some View {
        switch registrar.authorization {
        case .notDetermined:
            Button {
                Task { await registrar.askAfterFirstAction() }
            } label: {
                Label("Turn on notifications", systemImage: "bell.badge")
            }
        case .denied:
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: {
                LabeledContent {
                    Text("Off")
                } label: {
                    Label("Allow in iOS Settings", systemImage: "bell.slash")
                }
            }
        default:
            LabeledContent {
                Text("On")
            } label: {
                Label("Notifications", systemImage: "bell")
            }
        }
    }

    private func toggle(_ title: LocalizedStringKey, systemImage: String, value: Bool,
                        set: @escaping (inout NotificationSettings, Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { value }, set: { newValue in
            guard var changed = settings else { return }
            set(&changed, newValue)
            save(changed)
        })) {
            Label(title, systemImage: systemImage)
        }
    }

    private func load() async {
        guard session.isSignedIn else { return }
        do {
            settings = try await service.settings()
            failed = false
        } catch {
            failed = settings == nil
        }
    }

    /// Shown at once; put back if the server doesn't take it.
    private func save(_ changed: NotificationSettings) {
        let before = settings
        settings = changed
        saveFailed = false
        Task {
            do {
                settings = try await service.updateSettings(changed)
            } catch {
                settings = before
                saveFailed = true
            }
        }
    }
}

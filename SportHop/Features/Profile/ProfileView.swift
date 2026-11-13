import SwiftUI

/// Own profile: photos, name, city, About me, sports, languages and opt-in countries,
/// with Edit profile and Settings.
struct ProfileView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ProtectedActionGate.self) private var gate

    var body: some View {
        Group {
            if let me = session.me, session.isSignedIn, me.isOnboardingFinished {
                ScrollView {
                    OwnProfileContent(me: me)
                        .padding(Theme.Spacing.medium)
                }
            } else {
                CenteredScrollView {
                    VStack(spacing: Theme.Spacing.medium) {
                        if session.isSignedIn {
                            Text("Finish setting up your profile")
                            Button("Continue") { gate.perform(.signIn) {} }
                                .buttonStyle(.primary)
                        } else {
                            Text("Sign in to create your profile")
                            Button("Sign in") { gate.perform(.signIn) {} }
                                .buttonStyle(.primary)
                        }
                    }
                    .multilineTextAlignment(.center)
                    .padding(Theme.Spacing.medium)
                }
            }
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle("Profile")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                NavigationLink { SettingsView() } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
        .refreshable { await session.refreshMe() }
        // Photo review happens on the server, so reload on every visit to see the current status.
        .task { await session.refreshMe() }
    }
}

private struct OwnProfileContent: View {
    @Environment(ConfigStore.self) private var configStore
    @Environment(\.locale) private var locale
    let me: Me

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.large) {
            HStack(spacing: Theme.Spacing.small) {
                ForEach(me.photos.sorted { $0.slot < $1.slot }) { photo in
                    PhotoSlotView(photo: photo, isMain: photo.slot == 1)
                        .frame(maxWidth: 160)
                }
            }

            VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                Text(verbatim: me.profile.displayName ?? "")
                    .font(Theme.Fonts.title)
                if let place = place {
                    Label { Text(verbatim: place) } icon: { Image(systemName: "mappin.and.ellipse") }
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
            }

            readiness

            NavigationLink { EditProfileView(me: me) } label: {
                Text("Edit profile").frame(maxWidth: .infinity)
            }
            .buttonStyle(.secondary)

            if !me.profile.about.isEmpty {
                section("About me") { Text(verbatim: me.profile.about) }
            }
            section("Sports") {
                FlowLayout {
                    ForEach(me.profile.sports, id: \.self) { id in TagLabel(verbatim: sportName(id)) }
                }
            }
            section("Languages") {
                FlowLayout {
                    ForEach(me.profile.languages, id: \.self) { code in
                        TagLabel(verbatim: SpokenLanguages.name(code, locale: locale))
                    }
                }
            }
            if !me.profile.countriesPlayed.isEmpty {
                section("Countries I've played in") {
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        FlowLayout {
                            ForEach(me.profile.countriesPlayed, id: \.self) { code in
                                TagLabel(verbatim: locale.localizedString(forRegionCode: code) ?? code)
                            }
                        }
                        Text(me.profile.showCountriesPlayed
                             ? "Added by you. Shown on your profile."
                             : "Added by you. Hidden from other members.")
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { if configStore.config == nil { await configStore.load() } }
    }

    @ViewBuilder
    private var readiness: some View {
        if me.participation.photoReviewPending {
            Label("Your photo is being reviewed. Others will see it once it's approved", systemImage: "hourglass")
                .font(Theme.Fonts.caption)
        } else if !me.participation.ready, me.photos.contains(where: { $0.reviewStatus == .rejected }) {
            Label("Your photo wasn't approved. Add another one to join or host events", systemImage: "exclamationmark.triangle")
                .font(Theme.Fonts.caption)
        } else if !me.participation.ready {
            Label("Add a photo to join or host events", systemImage: "person.crop.square.badge.camera")
                .font(Theme.Fonts.caption)
        }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text(title).font(Theme.Fonts.headline)
            content()
        }
    }

    private var place: String? {
        let city = configStore.config?.cities.first { $0.id == me.profile.homeCityID }?.names.name(for: locale)
        let parts = [me.profile.neighborhood, city].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func sportName(_ id: String) -> String {
        configStore.config?.sports.first { $0.id == id }?.names.name(for: locale) ?? id
    }
}

#if DEBUG
#Preview {
    let session = AuthSession(state: .signedIn(userID: "a"), me: MockMeService.readyAccount(id: "a"))
    NavigationStack { ProfileView() }
        .environment(session)
        .environment(ProtectedActionGate(session: session))
        .environment(ConfigStore(service: MockConfigService()))
        .environment(InboxStore(service: UnconfiguredNotificationService()))
        .environment(PushRegistrar.shared)
}
#endif

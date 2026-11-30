import SwiftUI

/// Another member's public profile (`GET /v1/profiles/:id`), opened from an event's host or
/// roster, with Report and Block.
struct MemberProfileView: View {
    let userID: String
    /// Opened inside an event where the two can write privately (ticket 24).
    var privateChat: PrivateChatLink?
    @Environment(\.eventService) private var service
    @Environment(\.safetyService) private var safety
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeAfterBlocking) private var closeAfterBlocking
    @State private var state: LoadState<MemberProfile> = .loading
    @State private var reporting: ReportTarget?
    @State private var confirmsBlock = false
    @State private var blockFailed = false
    @State private var showsChat = false

    var body: some View {
        LoadStateView(
            state: state,
            retry: { Task { await load() } },
            skeleton: { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) },
            empty: { EmptyView() },
            content: { MemberProfileContent(profile: $0, onReportPhoto: { reporting = ReportTarget(kind: .photo, id: $0) }) }
        )
        .background(Theme.Colors.background)
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if case .loaded(let profile) = state, !profile.isSelf {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Report", systemImage: "flag") { reporting = ReportTarget(kind: .user, id: profile.id) }
                        Button("Block", systemImage: "hand.raised", role: .destructive) { confirmsBlock = true }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let privateChat, case .loaded = state {
                Button { showsChat = true } label: {
                    Label("Message privately", systemImage: "bubble.left")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.primary)
                .padding(.horizontal, Theme.Spacing.medium)
                .padding(.vertical, Theme.Spacing.small)
                .background(.regularMaterial)
            }
        }
        .navigationDestination(isPresented: $showsChat) {
            if let privateChat {
                ConversationView(eventID: privateChat.eventID, title: privateChat.eventTitle,
                                 memberID: privateChat.memberID, peerName: profileName)
            }
        }
        .sheet(item: $reporting) { target in
            NavigationStack { ReportView(target: target) }
        }
        .confirmationDialog(Text("Block this member?"), isPresented: $confirmsBlock, titleVisibility: .visible) {
            Button("Block", role: .destructive) { Task { await block() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            // swiftlint:disable:next line_length
            Text("You won't see each other's profiles or messages, and you can't join each other's events. You leave their upcoming events, and they leave yours. In other events you share, nobody is removed. They aren't told.")
        }
        .alert(Text("Couldn't block"), isPresented: $blockFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and try again.")
        }
        .task { await load() }
    }

    private var profileName: String? {
        if case .loaded(let profile) = state { return profile.displayName }
        return nil
    }

    private func block() async {
        do {
            _ = try await safety.block(userID: userID)
            NotificationCenter.default.post(name: .blocksChanged, object: nil)
            // One pop for both screens: two dismissals in a row lose the second one.
            if closeAfterBlocking?(userID) == true { return }
            dismiss()
        } catch {
            blockFailed = true
        }
    }

    private func load() async {
        do {
            state = .loaded(try await service.memberProfile(id: userID))
        } catch APIError.notFound {
            state = .failed(message: "This profile isn't available.")
        } catch APIError.forbidden {
            state = .failed(message: "Finish your profile to view members.")
        } catch {
            state = .failed(message: "Check your connection and try again.")
        }
    }
}

private struct MemberProfileContent: View {
    let profile: MemberProfile
    let onReportPhoto: (String) -> Void
    @Environment(ConfigStore.self) private var configStore
    @Environment(\.locale) private var locale

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                if !profile.photos.isEmpty {
                    HStack(spacing: Theme.Spacing.small) {
                        ForEach(profile.photos.sorted { $0.slot < $1.slot }, id: \.id) { photo in
                            PhotoSlotView(photo: Me.Photo(id: photo.id, slot: photo.slot, reviewStatus: .approved))
                                .frame(maxWidth: 160)
                                .contextMenu {
                                    if !profile.isSelf {
                                        Button("Report photo", systemImage: "flag") { onReportPhoto(photo.id) }
                                    }
                                }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                    Text(verbatim: profile.displayName)
                        .font(Theme.Fonts.title)
                    if let pronouns = profile.pronouns, !pronouns.isEmpty {
                        Text(verbatim: pronouns)
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                    }
                    if let place {
                        Label { Text(verbatim: place) } icon: { Image(systemName: "mappin.and.ellipse") }
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                    }
                }

                if !profile.about.isEmpty {
                    section("About") { TranslatableText(text: profile.about) }
                }
                if !profile.sports.isEmpty {
                    section("Sports") {
                        FlowLayout {
                            ForEach(profile.sports, id: \.self) { id in
                                TagLabel(verbatim: sportLabel(id))
                            }
                        }
                    }
                }
                if !profile.languages.isEmpty {
                    section("Languages") {
                        FlowLayout {
                            ForEach(profile.languages, id: \.self) { TagLabel(verbatim: SpokenLanguages.name($0, locale: locale)) }
                        }
                    }
                }
                if !profile.countriesPlayed.isEmpty {
                    section("Countries played in") {
                        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                            FlowLayout {
                                ForEach(profile.countriesPlayed, id: \.self) { code in
                                    TagLabel(verbatim: locale.localizedString(forRegionCode: code) ?? code)
                                }
                            }
                            Text("Self-reported by the member.")
                                .font(Theme.Fonts.caption)
                                .foregroundStyle(Theme.Colors.textMuted)
                        }
                    }
                }
                ProfileGamesSection(profileID: profile.id)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.medium)
        }
    }

    private func sportLabel(_ id: String) -> String {
        let name = configStore.config?.sports.first { $0.id == id }?.names.name(for: locale) ?? id
        guard let level = profile.skillLevels?[id].flatMap(SkillLevel.init(rawValue:)) else { return name }
        return "\(name) · \(level.localized(locale))"
    }

    private var place: String? {
        let city = configStore.config?.cities.first { $0.id == profile.homeCityID }?.names.name(for: locale)
        let parts = [profile.neighborhood, city].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text(title).font(Theme.Fonts.headline)
            content()
        }
    }
}

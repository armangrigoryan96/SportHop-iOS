import SwiftUI

/// Another member's public profile (`GET /v1/profiles/:id`), opened from an event's host or
/// roster. Report and Block arrive with SC-10.
struct MemberProfileView: View {
    let userID: String
    @Environment(\.eventService) private var service
    @State private var state: LoadState<MemberProfile> = .loading

    var body: some View {
        LoadStateView(
            state: state,
            retry: { Task { await load() } },
            skeleton: { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) },
            empty: { EmptyView() },
            content: { MemberProfileContent(profile: $0) }
        )
        .background(Theme.Colors.background)
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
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
                                TagLabel(verbatim: configStore.config?.sports.first { $0.id == id }?.names.name(for: locale) ?? id)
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
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.medium)
        }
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

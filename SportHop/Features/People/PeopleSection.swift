import SwiftUI

/// The People part of Discover: who is in the selected city and opted in. Guests are asked to
/// sign in; members who aren't listed themselves get a way to turn it on.
struct PeopleSection: View {
    @Bindable var model: PeopleModel
    let config: AppConfig?
    let openPerson: (PersonSummary) -> Void
    let invite: (PersonSummary) -> Void
    @Environment(AuthSession.self) private var session
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(\.locale) private var locale

    var body: some View {
        if session.isSignedIn {
            ownSetting
            filterBar
            list
        } else {
            EmptyStateView(
                systemImage: "person.2",
                title: "Meet people in this city",
                message: "Sign in to see who plays here and invite them to your games.",
                actionTitle: "Sign in",
                action: { gate.perform(.signIn) {} }
            )
        }
    }

    // MARK: - Own setting

    @ViewBuilder
    private var ownSetting: some View {
        if session.me?.people?.visible != true {
            NavigationLink { PeopleSettingsView() } label: {
                HStack(spacing: Theme.Spacing.medium) {
                    Image(systemName: "eye.slash")
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                        Text("You're not shown here")
                            .font(Theme.Fonts.headline)
                        Text("Turn on People so others in the city can find you.")
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .accessibilityHidden(true)
                }
                .foregroundStyle(Theme.Colors.textPrimary)
                .card()
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Filters

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.small) {
                filterMenu(title: model.query.when.map { Text(Self.whenTitle($0)) } ?? Text("Here now or soon"),
                           isActive: model.query.when != nil) {
                    Button("Here now or soon") { model.setWhen(nil) }
                    ForEach(PeopleQuery.When.allCases, id: \.self) { when in
                        Button(Self.whenTitle(when)) { model.setWhen(when) }
                    }
                }
                filterMenu(title: model.query.level.map { Text($0.title) } ?? Text("Any level"),
                           isActive: model.query.level != nil) {
                    Button("Any level") { model.setLevel(nil) }
                    ForEach(SkillLevel.allCases, id: \.self) { level in
                        Button { model.setLevel(level) } label: { Text(level.title) }
                    }
                }
                SportChip(title: "All", isSelected: model.query.sportID == nil) {
                    model.selectSport(nil)
                }
                ForEach(config?.sports ?? []) { sport in
                    SportChip(verbatim: sport.names.name(for: locale), isSelected: model.query.sportID == sport.id) {
                        model.selectSport(sport.id)
                    }
                }
            }
        }
        .scrollClipDisabled()
    }

    private static func whenTitle(_ when: PeopleQuery.When) -> LocalizedStringKey {
        switch when {
        case .now: "Here now"
        case .soon: "Arriving soon"
        }
    }

    private func filterMenu<Items: View>(title: Text, isActive: Bool,
                                         @ViewBuilder items: () -> Items) -> some View {
        Menu {
            items()
        } label: {
            HStack(spacing: Theme.Spacing.tiny) {
                title
                Image(systemName: "chevron.down")
                    .font(Theme.Fonts.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(Theme.Fonts.headline)
            .foregroundStyle(isActive ? Theme.Colors.onPrimary : Theme.Colors.textPrimary)
            .padding(.horizontal, Theme.Spacing.medium)
            .frame(minHeight: Theme.minTapTarget)
            .background(isActive ? Theme.Colors.primary : Theme.Colors.secondary, in: Capsule())
        }
    }

    // MARK: - List

    @ViewBuilder
    private var list: some View {
        switch model.phase {
        case .idle, .loading:
            ForEach(0..<3, id: \.self) { _ in
                PersonCard(person: .placeholder, config: config, onOpen: {}, onInvite: {})
                    .redacted(reason: .placeholder)
            }
            .accessibilityLabel(Text("Loading"))
        case .failed(let message):
            ErrorStateView(message: message) { Task { await model.reload() } }
        case .loaded where model.items.isEmpty:
            VStack(spacing: Theme.Spacing.small) {
                EmptyStateView(
                    systemImage: "person.2",
                    title: "No one here yet",
                    message: "Only members who turn on People are listed. Check back later or host a game."
                )
                if model.query.activeCount > 0 || model.query.sportID != nil {
                    Button("Clear filters", action: model.clearFilters)
                        .buttonStyle(.secondary)
                }
            }
        case .loaded:
            ForEach(model.items) { person in
                PersonCard(person: person, config: config, onOpen: { openPerson(person) }, onInvite: { invite(person) })
                    .task { await model.loadMoreIfNeeded(after: person) }
            }
            if model.isLoadingMore {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
    }
}

/// One person: photo, first name, stay, sports with levels and a short bio.
struct PersonCard: View {
    let person: PersonSummary
    let config: AppConfig?
    let onOpen: () -> Void
    let onInvite: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.medium) {
            Button(action: onOpen) {
                HStack(alignment: .top, spacing: Theme.Spacing.medium) {
                    MemberAvatar(photoID: person.photoID, name: person.firstName, size: 56)
                    VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                        Text(verbatim: person.firstName)
                            .font(Theme.Fonts.headline)
                        Label { stayText } icon: { Image(systemName: "calendar") }
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                        if !person.about.isEmpty {
                            Text(verbatim: person.about)
                                .font(Theme.Fonts.body)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Opens the profile"))

            if !person.sports.isEmpty {
                FlowLayout {
                    ForEach(person.sports, id: \.id) { sport in
                        TagLabel(verbatim: sportLabel(sport))
                    }
                }
            }

            Button("Invite to my event", systemImage: "envelope", action: onInvite)
                .buttonStyle(.secondary)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .card()
    }

    private var stayText: Text {
        switch person.stay(today: PersonSummary.today()) {
        case .hereNow: Text("Here now")
        case .hereUntil(let date): Text("Here until \(date.formatted(Self.dayStyle))")
        case .arriving(let date): Text("Arriving \(date.formatted(Self.dayStyle))")
        }
    }

    private static let dayStyle = Date.FormatStyle(timeZone: .gmt).day().month(.abbreviated)

    private func sportLabel(_ sport: PersonSummary.Sport) -> String {
        let name = config?.sports.first { $0.id == sport.id }?.names.name(for: locale) ?? sport.id
        guard let level = sport.skillLevel else { return name }
        return "\(name) · \(level.localized(locale))"
    }
}

extension PersonSummary {
    enum Stay: Equatable {
        case hereNow
        case hereUntil(Date)
        case arriving(Date)
    }

    /// `today` is `yyyy-MM-dd` in the device calendar; dates come back as UTC midnight.
    func stay(today: String) -> Stay {
        if let hereFrom, hereFrom > today, let date = Self.day(hereFrom) { return .arriving(date) }
        if let hereUntil, let date = Self.day(hereUntil) { return .hereUntil(date) }
        return .hereNow
    }

    static func today(_ now: Date = .now, calendar: Calendar = .current) -> String {
        OnboardingPatch.formatDate(now, calendar: calendar)
    }

    static func day(_ value: String) -> Date? {
        try? Date(value, strategy: .iso8601.year().month().day())
    }

    static let placeholder = PersonSummary(
        id: "placeholder", firstName: "Placeholder", photoID: nil,
        sports: [.init(id: "football", level: nil)], hereFrom: nil, hereUntil: nil,
        about: "Plays every weekend and is looking for a team.")
}

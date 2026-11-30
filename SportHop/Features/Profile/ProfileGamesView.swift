import SwiftUI

/// Ticket 28: the member's upcoming games and the last ten past ones on their profile; "Show all"
/// pages through the rest. Each game opens the event.
struct ProfileGamesSection: View {
    let profileID: String
    @Environment(\.eventService) private var service
    @State private var upcoming: ProfileGames?
    @State private var past: ProfileGames?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.large) {
            if failed {
                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    Text("Couldn't load games.")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                    Button("Try again") { Task { await load() } }
                        .buttonStyle(.secondary)
                }
            } else if let upcoming, let past {
                if upcoming.items.isEmpty && past.items.isEmpty {
                    section("Games") {
                        Text("No games yet.")
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                    }
                }
                if !upcoming.items.isEmpty {
                    section("Upcoming games") { rows(upcoming.items) }
                }
                if !past.items.isEmpty {
                    section("Past games") {
                        rows(past.items)
                        if past.nextCursor != nil {
                            NavigationLink {
                                ProfileGamesList(profileID: profileID, when: .past, first: past)
                            } label: {
                                Text("Show all").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.secondary)
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .task { await load() }
    }

    private func load() async {
        failed = false
        do {
            async let soon = service.memberGames(id: profileID, when: .upcoming, cursor: nil)
            async let done = service.memberGames(id: profileID, when: .past, cursor: nil)
            (upcoming, past) = try await (soon, done)
        } catch {
            failed = true
        }
    }

    private func rows(_ games: [ProfileGames.Game]) -> some View {
        VStack(spacing: Theme.Spacing.small) {
            ForEach(games) { ProfileGameRow(game: $0) }
        }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text(title).font(Theme.Fonts.headline)
            content()
        }
    }
}

/// Every past game of the member, ten at a time.
private struct ProfileGamesList: View {
    let profileID: String
    let when: ProfileGames.When
    @Environment(\.eventService) private var service
    @State private var items: [ProfileGames.Game]
    @State private var nextCursor: String?
    @State private var loading = false
    @State private var failed = false

    init(profileID: String, when: ProfileGames.When, first: ProfileGames) {
        self.profileID = profileID
        self.when = when
        _items = State(initialValue: first.items)
        _nextCursor = State(initialValue: first.nextCursor)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: Theme.Spacing.small) {
                ForEach(items) { ProfileGameRow(game: $0) }
                if nextCursor != nil {
                    if failed {
                        Button("Try again") { Task { await loadMore() } }
                            .buttonStyle(.secondary)
                    } else {
                        ProgressView().task { await loadMore() }
                    }
                }
            }
            .padding(Theme.Spacing.medium)
        }
        .background(Theme.Colors.background)
        .navigationTitle(when == .past ? "Past games" : "Upcoming games")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func loadMore() async {
        guard let cursor = nextCursor, !loading else { return }
        loading = true
        failed = false
        defer { loading = false }
        do {
            let page = try await service.memberGames(id: profileID, when: when, cursor: cursor)
            items += page.items
            nextCursor = page.nextCursor
        } catch {
            failed = true
        }
    }
}

/// Sport, title, time and place; the score and the member's result (ticket 30); Host when the
/// member organised it.
private struct ProfileGameRow: View {
    let game: ProfileGames.Game
    @Environment(ConfigStore.self) private var configStore
    @Environment(\.locale) private var locale

    var body: some View {
        NavigationLink {
            EventDetailsView(eventID: game.event.id)
        } label: {
            HStack(alignment: .top, spacing: Theme.Spacing.medium) {
                Image(systemName: SportSymbol.name(for: game.event.sportID))
                    .font(Theme.Fonts.headline)
                    .foregroundStyle(Theme.Colors.primary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                    Text(verbatim: game.event.title).font(Theme.Fonts.headline)
                    EventTimeLabel(start: game.event.startAt, end: game.event.endAt, eventTimeZone: game.event.eventTimeZone)
                    Text(verbatim: [sportName, game.event.venueName].compactMap { $0 }.joined(separator: " · "))
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                    if let score = game.score {
                        HStack(spacing: Theme.Spacing.small) {
                            Text(verbatim: score.text).font(Theme.Fonts.headline.monospacedDigit())
                            switch game.result {
                            case .won: Label("Won", systemImage: "trophy.fill").foregroundStyle(Theme.Colors.success)
                            case .lost: Text("Lost").foregroundStyle(Theme.Colors.textMuted)
                            case .draw: Text("Draw").foregroundStyle(Theme.Colors.textMuted)
                            case nil: EmptyView()
                            }
                        }
                        .font(Theme.Fonts.caption.weight(.semibold))
                    }
                    if game.isHost {
                        TagLabel(title: "Host")
                    }
                }
                .foregroundStyle(Theme.Colors.textPrimary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(Theme.Colors.textMuted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .card()
        }
        .buttonStyle(.plain)
    }

    private var sportName: String? {
        configStore.config?.sports.first { $0.id == game.event.sportID }?.names.name(for: locale)
    }
}

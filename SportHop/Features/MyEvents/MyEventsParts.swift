import SwiftUI

/// Pages of each tab, kept while switching tabs.
@MainActor
@Observable
final class MyEventsModel {
    struct Tab {
        var items: [MyEventCard] = []
        var nextCursor: String?
        var loaded = false
        var failed = false
        var isLoadingMore = false
        /// Set while showing the saved copy because the server can't be reached.
        var cachedAt: Date?
    }

    private(set) var tabs: [MyEventsSection: Tab] = [:]
    private let cache: MyEventsCache

    init(cache: MyEventsCache = MyEventsCache()) {
        self.cache = cache
    }

    func tab(_ section: MyEventsSection) -> Tab { tabs[section] ?? Tab() }

    func refreshAll(_ service: MyEventsService) {
        for section in MyEventsSection.allCases where section != .hostedPast || tabs[section] != nil {
            Task { await load(section, service) }
        }
    }

    func load(_ section: MyEventsSection, _ service: MyEventsService) async {
        do {
            let page = try await service.page(section, cursor: nil)
            tabs[section] = Tab(items: page.items, nextCursor: page.nextCursor, loaded: true)
            cache.save(page.items, for: section)
        } catch {
            var tab = tab(section)
            // Keep what is on screen; otherwise fall back to the saved copy, clearly labeled.
            if !tab.loaded || tab.cachedAt != nil, let saved = cache.load(section) {
                tab = Tab(items: saved.items, loaded: true, cachedAt: saved.savedAt)
            } else if !tab.loaded {
                tab.failed = true
            }
            tabs[section] = tab
        }
    }

    func loadMore(_ section: MyEventsSection, _ service: MyEventsService) async {
        var tab = tab(section)
        guard let cursor = tab.nextCursor, !tab.isLoadingMore, tab.cachedAt == nil else { return }
        tab.isLoadingMore = true
        tabs[section] = tab
        do {
            let page = try await service.page(section, cursor: cursor)
            tab.items += page.items.filter { new in !tab.items.contains { $0.id == new.id } }
            tab.nextCursor = page.nextCursor
        } catch {
            // The next scroll to the end tries again.
        }
        tab.isLoadingMore = false
        tabs[section] = tab
    }
}

/// Where the caller stands, in words: the event's own state first when it ended or was cancelled.
struct MyEventStatusBadge: View {
    let card: MyEventCard

    var body: some View {
        Label(Self.text(card), systemImage: Self.symbol(card))
            .font(Theme.Fonts.caption.weight(.semibold))
            .foregroundStyle(card.phase == .cancelled ? Theme.Colors.error : Theme.Colors.primary)
    }

    static func text(_ card: MyEventCard) -> LocalizedStringKey {
        if card.phase == .draft { return "Draft" }
        if card.phase == .cancelled { return "Cancelled" }
        switch card.membershipStatus {
        case .declined: return "Request declined"
        case .removed: return "Removed by the host"
        case .left: return "You left"
        case .expired: return "Request expired"
        case .pending: return "Request pending"
        case .waitlisted: return "On the waitlist"
        default: break
        }
        if card.phase == .ended { return card.isHost ? "Hosted · ended" : "Ended" }
        if card.phase == .inProgress { return "In progress" }
        return card.isHost ? "Hosting" : "You're going"
    }

    /// Follows the same order as the text, so the icon always matches the words.
    private static func symbol(_ card: MyEventCard) -> String {
        switch card.phase {
        case .draft: return "square.and.pencil"
        case .cancelled: return "xmark.circle"
        default: break
        }
        switch card.membershipStatus {
        case .pending, .waitlisted: return "hourglass"
        case .declined, .removed, .left, .expired: return "minus.circle"
        default: break
        }
        if card.phase == .ended { return "flag.checkered" }
        return card.isHost ? "star" : "checkmark.circle"
    }
}

struct MyEventsEmpty: View {
    let section: MyEventsSection
    let onDiscover: () -> Void
    let onCreate: () -> Void

    var body: some View {
        CenteredScrollView {
            VStack(spacing: Theme.Spacing.small) {
                switch section {
                case .upcoming:
                    EmptyStateView(systemImage: "calendar", title: "No upcoming games",
                                   message: "Find a game nearby or host your own.",
                                   actionTitle: "Discover events", action: onDiscover)
                    Button("Create event", action: onCreate).buttonStyle(.secondary)
                case .hosting:
                    EmptyStateView(systemImage: "sportscourt", title: "You're not hosting anything",
                                   message: "Create an event and players can ask to join.",
                                   actionTitle: "Create event", action: onCreate)
                case .past, .hostedPast:
                    EmptyStateView(systemImage: "clock", title: "No past events yet",
                                   message: "Games you joined or hosted show up here after they end.",
                                   actionTitle: "Discover events", action: onDiscover)
                }
            }
        }
    }
}

/// Manage from a card: loads the event, then shows requests, roster and payments (SC-06).
struct ManageEventLoader: View {
    let eventID: String
    let onChanged: () -> Void
    @Environment(\.eventService) private var service
    @State private var event: EventDetail?
    @State private var failed = false

    var body: some View {
        Group {
            if let event {
                ManageMembersView(event: event, onChanged: onChanged)
            } else if failed {
                ErrorStateView(message: "Check your connection and try again.", retry: { Task { await load() } })
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await load() }
    }

    private func load() async {
        failed = false
        do {
            event = try await service.event(id: eventID)
        } catch {
            failed = true
        }
    }
}

#if DEBUG
#Preview {
    let session = AuthSession()
    NavigationStack { MyEventsView() }
        .environment(session)
        .environment(ProtectedActionGate(session: session))
        .environment(NetworkMonitor(isOnline: true))
        .environment(ConfigStore(service: MockConfigService()))
        .environment(Analytics(sink: LoggingAnalyticsSink()))
}
#endif

import SwiftUI

/// Notifications, newest first. Opened from the bell on Discover. Tapping an item marks it read and
/// opens its event (or the event chat for chat activity).
struct InboxView: View {
    @Environment(InboxStore.self) private var inbox
    @Environment(NetworkMonitor.self) private var network
    @State private var route: InboxRoute?

    var body: some View {
        Group {
            if inbox.failed && inbox.items.isEmpty {
                ErrorStateView(message: "Check your connection and try again.", retry: refresh)
            } else if !inbox.loaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if inbox.items.isEmpty {
                CenteredScrollView {
                    EmptyStateView(
                        systemImage: "bell",
                        title: "No notifications yet",
                        message: "Requests, changes to your events and reminders show up here.")
                }
                .refreshable { await inbox.refresh() }
            } else {
                list
            }
        }
        .background(Theme.Colors.background)
        .navigationTitle("Notifications")
        .toolbar {
            if inbox.unreadCount > 0 {
                ToolbarItem(placement: .primaryAction) {
                    Button("Read all") { Task { await inbox.markAllRead() } }
                }
            }
        }
        .navigationDestination(item: $route) { route in
            switch route {
            case .event(let id): EventDetailsView(eventID: id)
            case .chat(let id, let title): ConversationView(eventID: id, title: title)
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: network.isOnline) { _, online in
            if online { refresh() }
        }
    }

    private var list: some View {
        List {
            ForEach(inbox.items) { item in
                Button { open(item) } label: { InboxRow(item: item) }
                    .disabled(item.event == nil)
                    .onAppear {
                        if item.id == inbox.items.last?.id { Task { await inbox.loadMore() } }
                    }
            }
            if inbox.isLoadingMore {
                ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable { await inbox.refresh() }
    }

    private func refresh() {
        Task { await inbox.refresh() }
    }

    private func open(_ item: InboxItem) {
        guard let event = item.event else { return }
        Task { await inbox.markRead(item) }
        route = item.opensChat ? .chat(eventID: event.id, title: event.title) : .event(id: event.id)
    }
}

enum InboxRoute: Hashable {
    case event(id: String)
    case chat(eventID: String, title: String)
}

private struct InboxRow: View {
    let item: InboxItem
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.small + Theme.Spacing.tiny) {
            Image(systemName: item.systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(item.isUnread ? Theme.Colors.primary : Theme.Colors.textMuted)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                Text(item.text)
                    .font(item.isUnread ? Theme.Fonts.headline : Theme.Fonts.body)
                    .foregroundStyle(Theme.Colors.textPrimary)
                if let event = item.event {
                    Text(verbatim: event.title)
                        .font(Theme.Fonts.body)
                        .foregroundStyle(Theme.Colors.textPrimary)
                        .lineLimit(2)
                    Text(verbatim: EventTimeFormatter.format(
                        start: event.startAt, end: event.endAt, eventTimeZone: event.eventTimeZone, locale: locale).venueLocal)
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                } else {
                    Text("This event is no longer available.")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                Text(item.createdAt, format: .relative(presentation: .named))
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: 0)
            if item.isUnread {
                Circle()
                    .fill(Theme.Colors.primary)
                    .frame(width: 10, height: 10)
                    .padding(.top, Theme.Spacing.tiny)
                    .accessibilityLabel(Text("Unread"))
            }
        }
        .padding(.vertical, Theme.Spacing.tiny)
        .contentShape(Rectangle())
    }
}

/// Bell with the unread count, for the Discover toolbar.
struct InboxBellButton: View {
    @Environment(InboxStore.self) private var inbox
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: inbox.unreadCount > 0 ? "bell.badge" : "bell")
                .symbolRenderingMode(inbox.unreadCount > 0 ? .multicolor : .monochrome)
        }
        .accessibilityLabel(Text("Notifications"))
        .accessibilityValue(inbox.unreadCount > 0 ? Text("\(inbox.unreadCount) unread") : Text(verbatim: ""))
    }
}

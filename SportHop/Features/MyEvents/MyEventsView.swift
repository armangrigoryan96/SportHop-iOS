import SwiftUI

/// For now: the events you host, drafts first. Upcoming / Hosting / Past tabs arrive in SC-07.
struct MyEventsView: View {
    var onDiscover: () -> Void = {}

    @Environment(AuthSession.self) private var session
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(Analytics.self) private var analytics
    @Environment(\.hostEventService) private var service
    @State private var state: LoadState<[HostEvent]> = .empty
    /// The sheet's content: a new event (nil inside) or a draft to continue.
    @State private var form: FormTarget?
    @State private var openedEventID: String?

    private struct FormTarget: Identifiable {
        let id = UUID()
        let event: HostEvent?
    }

    var body: some View {
        Group {
            if session.isSignedIn {
                LoadStateView(state: state, retry: { Task { await load() } },
                              skeleton: { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) },
                              empty: { empty },
                              content: { list($0) })
            } else {
                empty
            }
        }
        .background(Theme.Colors.background)
        .navigationTitle("My events")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: create) {
                    Label("Create event", systemImage: "plus")
                }
            }
        }
        .sheet(item: $form, onDismiss: reload) { target in
            NavigationStack {
                EventFormView(event: target.event) { result in
                    if case .published(let id) = result { openedEventID = id }
                }
            }
        }
        .navigationDestination(item: $openedEventID) { id in
            EventDetailsView(eventID: id)
        }
        .task(id: session.isSignedIn) { await load() }
    }

    private var empty: some View {
        CenteredScrollView {
            VStack(spacing: Theme.Spacing.small) {
                EmptyStateView(
                    systemImage: "calendar",
                    title: "No events yet",
                    message: "Find a game nearby or host your own.",
                    actionTitle: "Discover events",
                    action: onDiscover
                )
                Button("Create event", action: create)
                    .buttonStyle(.secondary)
            }
        }
    }

    private func list(_ events: [HostEvent]) -> some View {
        let drafts = events.filter(\.isDraft)
        let hosting = events.filter { !$0.isDraft }
        return ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.medium) {
                if !drafts.isEmpty {
                    Text("Drafts").font(Theme.Fonts.title)
                    ForEach(drafts) { event in
                        Button { form = FormTarget(event: event) } label: { HostEventRow(event: event) }
                            .buttonStyle(.plain)
                    }
                }
                if !hosting.isEmpty {
                    Text("Hosting").font(Theme.Fonts.title)
                    ForEach(hosting) { event in
                        Button { openedEventID = event.id } label: { HostEventRow(event: event) }
                            .buttonStyle(.plain)
                    }
                }
            }
            .padding(Theme.Spacing.medium)
        }
        .refreshable { await load() }
    }

    private func create() {
        gate.perform(.createEvent) {
            analytics.track(.createEventOpened)
            form = FormTarget(event: nil)
        }
    }

    private func reload() {
        Task { await load() }
    }

    private func load() async {
        guard session.isSignedIn else { return state = .empty }
        if case .empty = state { state = .loading }
        do {
            let events = try await service.hosting()
            state = events.isEmpty ? .empty : .loaded(events)
        } catch {
            state = .failed(message: "Check your connection and try again.")
        }
    }
}

private struct HostEventRow: View {
    let event: HostEvent

    var body: some View {
        HStack(spacing: Theme.Spacing.medium) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                if let title = event.title {
                    Text(verbatim: title).font(Theme.Fonts.headline)
                } else {
                    Text("Untitled draft").font(Theme.Fonts.headline)
                }
                if let start = event.startAt, let end = event.endAt {
                    EventTimeLabel(start: start, end: end, eventTimeZone: event.eventTimeZone)
                }
                if let venue = event.venue {
                    Text(verbatim: venue.name).font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textMuted)
                }
                if !event.isDraft {
                    Text("Players: \(event.participantCount) of \(event.capacity)")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").foregroundStyle(Theme.Colors.textMuted)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

#Preview {
    let session = AuthSession()
    NavigationStack { MyEventsView() }
        .environment(session)
        .environment(ProtectedActionGate(session: session))
        .environment(Analytics(sink: LoggingAnalyticsSink()))
}

import SwiftUI

/// Upcoming (requests and places), Hosting (drafts and own events) and Past (history). The server
/// sorts every event into its tab; the app refreshes on appear, on foreground and after each change.
/// Offline it shows the last saved first page, labeled, with every action disabled.
struct MyEventsView: View {
    var onDiscover: () -> Void = {}

    @Environment(AuthSession.self) private var session
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(Analytics.self) private var analytics
    @Environment(\.scenePhase) private var scenePhase
    @Environment(NetworkMonitor.self) private var network
    @Environment(\.myEventsService) private var service
    @State private var model = MyEventsModel()
    @SceneStorage("myEventsTab") private var tab: MyEventsSection = .upcoming
    /// The sheet's content: a new event (nil inside) or a draft to continue.
    @State private var form: EventFormTarget?
    @State private var openedEventID: String?

    var body: some View {
        Group {
            if session.isSignedIn {
                VStack(spacing: 0) {
                    Picker("Section", selection: $tab) {
                        Text("Upcoming").tag(MyEventsSection.upcoming)
                        Text("Hosting").tag(MyEventsSection.hosting)
                        Text("Past").tag(MyEventsSection.past)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, Theme.Spacing.medium)
                    .padding(.vertical, Theme.Spacing.small)
                    MyEventsList(section: tab, model: model, onDiscover: onDiscover, onCreate: create,
                                 form: $form, openedEventID: $openedEventID)
                }
            } else {
                MyEventsEmpty(section: .upcoming, onDiscover: onDiscover, onCreate: create)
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
        .sheet(item: $form, onDismiss: refresh) { target in
            NavigationStack {
                EventFormView(event: target.event) { result in
                    if case .published(let id) = result { openedEventID = id }
                }
            }
        }
        .navigationDestination(item: $openedEventID) { id in
            EventDetailsView(eventID: id)
        }
        .navigationDestination(for: MyEventsRoute.self) { route in
            switch route {
            case .hostedHistory:
                MyEventsList(section: .hostedPast, model: model, onDiscover: onDiscover, onCreate: create,
                             form: $form, openedEventID: $openedEventID)
                    .background(Theme.Colors.background)
                    .navigationTitle("Hosting history")
                    .navigationBarTitleDisplayMode(.inline)
            case .manage(let eventID):
                ManageEventLoader(eventID: eventID, onChanged: { model.refreshAll(service) })
            case .chat(let eventID, let title):
                ConversationView(eventID: eventID, title: title)
            }
        }
        // Also runs when coming back from an event screen, where membership may have changed.
        .onAppear { if session.isSignedIn { model.refreshAll(service) } }
        .onChange(of: session.isSignedIn) { _, signedIn in
            if signedIn { model.refreshAll(service) } else { model = MyEventsModel() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && session.isSignedIn { model.refreshAll(service) }
        }
        // Replaces the saved copy as soon as the network is back.
        .onChange(of: network.isOnline) { _, online in
            if online && session.isSignedIn { model.refreshAll(service) }
        }
    }

    private func refresh() {
        model.refreshAll(service)
    }

    private func create() {
        gate.perform(.createEvent) {
            analytics.track(.createEventOpened)
            form = EventFormTarget(event: nil)
        }
    }
}

enum MyEventsRoute: Hashable {
    case hostedHistory
    case manage(eventID: String)
    case chat(eventID: String, title: String?)
}

struct EventFormTarget: Identifiable {
    let id = UUID()
    let event: HostEvent?
}

/// One tab's cards with their actions.
private struct MyEventsList: View {
    let section: MyEventsSection
    let model: MyEventsModel
    let onDiscover: () -> Void
    let onCreate: () -> Void
    @Binding var form: EventFormTarget?
    @Binding var openedEventID: String?

    @Environment(NetworkMonitor.self) private var network
    @Environment(\.myEventsService) private var service
    @Environment(\.membershipService) private var membershipService
    @Environment(\.hostEventService) private var hostService
    @State private var leaving: MyEventCard?
    @State private var deleting: MyEventCard?
    @State private var cancellingID: String?
    @State private var busyID: String?
    @State private var message: LocalizedStringKey?

    private var tab: MyEventsModel.Tab { model.tab(section) }
    /// Commands need the server: nothing pretends to succeed offline.
    private var actionsEnabled: Bool { network.isOnline && tab.cachedAt == nil }

    var body: some View {
        Group {
            if !tab.loaded && !tab.failed {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tab.failed {
                ErrorStateView(message: "Check your connection and try again.", retry: reload)
            } else if tab.items.isEmpty && section != .hosting {
                MyEventsEmpty(section: section, onDiscover: onDiscover, onCreate: onCreate)
            } else {
                list
            }
        }
        // The main tabs load with refreshAll; the history loads when first opened.
        .task(id: section) {
            if section == .hostedPast && !tab.loaded { await model.load(section, service) }
        }
        .confirmationDialog(leaving?.membershipStatus == .accepted ? "Leave this event?" : "Withdraw your request?",
                            isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
                            titleVisibility: .visible, presenting: leaving) { card in
            Button(card.membershipStatus == .accepted ? "Leave event" : "Withdraw", role: .destructive) {
                run(card) { _ = try await membershipService.leave(eventID: card.id) }
            }
            Button("Stay", role: .cancel) {}
        } message: { card in
            if card.membershipStatus == .accepted {
                Text("Your place goes to someone else. If you've paid, any refund is between you and the host.")
            } else {
                Text("You can send a new request later if places remain.")
            }
        }
        .confirmationDialog("Delete this draft?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { card in
            Button("Delete draft", role: .destructive) {
                run(card) { try await hostService.delete(id: card.id) }
            }
            Button("Keep", role: .cancel) {}
        }
        .sheet(item: Binding(get: { cancellingID.map(IdentifiedID.init) }, set: { cancellingID = $0?.id })) { item in
            NavigationStack {
                CancelEventView(eventID: item.id, onCancelled: { model.refreshAll(service) })
            }
        }
        .alert(Text("Something went wrong"), isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.medium) {
                if let cachedAt = tab.cachedAt {
                    let saved = cachedAt.formatted(date: .abbreviated, time: .shortened)
                    Label("Offline. Saved copy from \(saved). Actions need a connection.", systemImage: "wifi.slash")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                if section == .hosting && tab.items.isEmpty {
                    MyEventsEmpty(section: section, onDiscover: onDiscover, onCreate: onCreate)
                }
                ForEach(tab.items) { card in
                    MyEventRow(card: card, enabled: actionsEnabled && busyID != card.id,
                               onView: { open(card) }, action: { perform($0, on: card) })
                        .onAppear {
                            if card.id == tab.items.last?.id { Task { await model.loadMore(section, service) } }
                        }
                }
                if tab.isLoadingMore {
                    ProgressView().frame(maxWidth: .infinity)
                }
                if section == .hosting {
                    NavigationLink(value: MyEventsRoute.hostedHistory) {
                        HStack {
                            Label("Hosting history", systemImage: "clock.arrow.circlepath")
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").foregroundStyle(Theme.Colors.textMuted)
                        }
                        .frame(minHeight: Theme.minTapTarget)
                    }
                    .buttonStyle(.secondary)
                }
            }
            .padding(Theme.Spacing.medium)
        }
        .refreshable { await model.load(section, service) }
    }

    private func reload() {
        Task { await model.load(section, service) }
    }

    private func open(_ card: MyEventCard) {
        if card.phase == .draft {
            perform(.continueDraft, on: card)
        } else {
            openedEventID = card.id
        }
    }

    private func perform(_ action: MyEventRow.Action, on card: MyEventCard) {
        switch action {
        case .view: openedEventID = card.id
        case .leave: leaving = card
        case .delete: deleting = card
        case .cancel: cancellingID = card.id
        case .continueDraft, .edit:
            run(card, refresh: false) { form = EventFormTarget(event: try await hostService.editable(id: card.id)) }
        case .duplicate:
            // A new private draft without times, booking, links, players or payments; the host
            // picks a new time in the form and publishes again.
            run(card) { form = EventFormTarget(event: try await hostService.duplicate(id: card.id, idempotencyKey: UUID())) }
        }
    }

    /// Runs a command; the cards change only after the server answers, then every tab refreshes.
    private func run(_ card: MyEventCard, refresh: Bool = true, _ command: @escaping () async throws -> Void) {
        busyID = card.id
        Task {
            do {
                try await command()
            } catch {
                message = card.isHost ? EventMessages.command(error) : MembershipMessages.command(error)
            }
            busyID = nil
            if refresh { model.refreshAll(service) }
        }
    }
}

private struct IdentifiedID: Identifiable {
    let id: String
}

/// Date, city, sport, venue, status, cost and the actions that fit the card's state.
private struct MyEventRow: View {
    enum Action {
        case view, leave, edit, cancel, continueDraft, delete, duplicate
    }

    let card: MyEventCard
    let enabled: Bool
    let onView: () -> Void
    let action: (Action) -> Void
    @Environment(ConfigStore.self) private var configStore
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Button(action: onView) { summary }
                .buttonStyle(.plain)
            actions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var summary: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.medium) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                if let title = card.title {
                    Text(verbatim: title).font(Theme.Fonts.headline)
                } else {
                    Text("Untitled draft").font(Theme.Fonts.headline)
                }
                if let start = card.startAt, let end = card.endAt {
                    EventTimeLabel(start: start, end: end, eventTimeZone: card.eventTimeZone)
                }
                let place = [sportName, cityName, card.venueName].compactMap { $0 }.joined(separator: " · ")
                if !place.isEmpty {
                    Text(verbatim: place).font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textMuted)
                }
                FlowLayout(spacing: Theme.Spacing.small) {
                    MyEventStatusBadge(card: card)
                    if let price = card.price {
                        TagLabel(verbatim: PriceFormatter.string(for: price, locale: locale) ?? String(localized: "Free"))
                    }
                    if card.isHost && card.phase != .draft {
                        TagLabel(title: "Players: \(card.participantCount) of \(card.capacity)")
                    }
                }
                if let attendance = card.attendance, attendance != .unknown {
                    Text("Reported by organizer: \(Text(ManageMembersView.attendanceTitle(attendance)))")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                if card.feedback == .open {
                    Label("One quick question about this game", systemImage: "questionmark.bubble")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.primary)
                }
            }
            .foregroundStyle(Theme.Colors.textPrimary)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").foregroundStyle(Theme.Colors.textMuted)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var actions: some View {
        let live = card.phase == .upcoming || card.phase == .inProgress
        FlowLayout(spacing: Theme.Spacing.small) {
            if card.phase == .draft {
                button("Continue", "pencil", .continueDraft)
                button("Delete", "trash", .delete, role: .destructive)
            } else if card.isHost && live {
                NavigationLink(value: MyEventsRoute.manage(eventID: card.id)) { manageLabel }
                    .buttonStyle(.secondary)
                    .disabled(!enabled)
                if card.phase == .upcoming {
                    button("Edit", "pencil", .edit)
                }
                button("Cancel event", "xmark.circle", .cancel, role: .destructive)
            } else if !card.isHost && live && card.membershipStatus == .accepted {
                // Also offline: the chat shows its saved copy.
                NavigationLink(value: MyEventsRoute.chat(eventID: card.id, title: card.title)) {
                    Label("Open chat", systemImage: "bubble.left")
                }
                .buttonStyle(.secondary)
                button("Leave", "rectangle.portrait.and.arrow.right", .leave, role: .destructive)
            } else if !card.isHost && card.phase == .upcoming
                        && (card.membershipStatus == .pending || card.membershipStatus == .waitlisted) {
                button("Withdraw", "arrow.uturn.backward", .leave, role: .destructive)
            } else if card.isHost {
                if card.attendanceOpen == true {
                    NavigationLink(value: MyEventsRoute.manage(eventID: card.id)) {
                        Label("Mark attendance", systemImage: "checklist")
                    }
                    .buttonStyle(.secondary)
                    .disabled(!enabled)
                }
                button("Duplicate", "plus.square.on.square", .duplicate)
            }
        }
    }

    private var manageLabel: some View {
        HStack(spacing: Theme.Spacing.small) {
            Label("Manage", systemImage: "person.2")
            if let count = card.requestCount, count > 0 {
                Text(verbatim: "\(count)")
                    .font(Theme.Fonts.caption.weight(.semibold))
                    .foregroundStyle(Theme.Colors.onPrimary)
                    .padding(.horizontal, Theme.Spacing.small)
                    .background(Theme.Colors.primary, in: Capsule())
                    .accessibilityLabel(Text("\(count) open requests"))
            }
        }
    }

    private func button(_ title: LocalizedStringKey, _ systemImage: String, _ action: Action,
                        role: ButtonRole? = nil) -> some View {
        Button(title, systemImage: systemImage, role: role) { self.action(action) }
            .buttonStyle(.secondary)
            .disabled(!enabled)
    }

    private var sportName: String? {
        card.sportID.map { id in configStore.config?.sports.first { $0.id == id }?.names.name(for: locale) ?? id }
    }

    private var cityName: String? {
        card.cityID.map { id in configStore.config?.cities.first { $0.id == id }?.names.name(for: locale) ?? id }
    }
}

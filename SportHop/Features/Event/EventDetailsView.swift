import MapKit
import SwiftUI

/// Event details: everything a visitor needs to decide before asking to join, including costs
/// and cancellation terms. The call to action follows the server's `viewer.action`.
struct EventDetailsView: View {
    let eventID: String
    @Environment(\.eventService) private var service
    @Environment(AuthSession.self) private var session
    @Environment(\.hostEventService) private var hostService
    @State private var state: LoadState<EventDetail> = .loading
    /// The host's editor view, loaded when they tap Edit.
    @State private var editing: HostEvent?
    @State private var isCancelling = false
    @State private var manageError: LocalizedStringKey?
    @Environment(\.membershipService) private var membershipService
    @State private var requesting: EventDetail?
    @State private var leaving: EventDetail?
    @State private var leaveError: LocalizedStringKey?
    @State private var showsChat = false

    var body: some View {
        LoadStateView(
            state: state,
            retry: { Task { await load() } },
            skeleton: { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) },
            empty: { EmptyView() },
            content: { event in
                EventDetailsContent(
                    event: event, onEdit: { Task { await edit() } }, onCancel: { isCancelling = true },
                    onRequest: { requesting = event }, onLeave: { leaving = event },
                    onOpenChat: { showsChat = true }, onChanged: reload)
            }
        )
        .background(Theme.Colors.background)
        .navigationTitle("Event")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Host and accepted members, also while the chat is read-only after the event.
            if case .loaded(let event) = state, event.privateDetails != nil, event.status != .draft {
                ToolbarItem(placement: .primaryAction) {
                    Button { showsChat = true } label: {
                        Label("Chat", systemImage: "bubble.left.and.bubble.right")
                    }
                }
            }
        }
        .navigationDestination(isPresented: $showsChat) {
            ConversationView(eventID: eventID)
        }
        .sheet(item: $editing, onDismiss: reload) { event in
            NavigationStack {
                EventFormView(event: event) { _ in }
            }
        }
        .sheet(isPresented: $isCancelling) {
            NavigationStack {
                CancelEventView(eventID: eventID, onCancelled: reload)
            }
        }
        .sheet(item: $requesting) { event in
            NavigationStack {
                JoinRequestView(event: event, onDone: reload)
            }
        }
        .confirmationDialog(leaveTitle, isPresented: Binding(
            get: { leaving != nil }, set: { if !$0 { leaving = nil } }), titleVisibility: .visible, presenting: leaving) { event in
            Button(event.viewer.action == .openChat ? "Leave event" : "Withdraw", role: .destructive) {
                Task { await leave(event) }
            }
            Button("Stay", role: .cancel) {}
        } message: { event in
            Text(Self.leaveMessage(event))
        }
        .alert(Text("Couldn't leave"), isPresented: Binding(
            get: { leaveError != nil }, set: { if !$0 { leaveError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(leaveError ?? "")
        }
        .alert(Text("Couldn't open the editor"), isPresented: Binding(
            get: { manageError != nil }, set: { if !$0 { manageError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(manageError ?? "")
        }
        .task { await load() }
        .refreshable { await load() }
        .onChange(of: session.isSignedIn) { _, _ in Task { await load() } }
    }

    private var leaveTitle: LocalizedStringKey {
        switch leaving?.viewer.action {
        case .openChat: "Leave this event?"
        case .waitlisted: "Leave the waitlist?"
        default: "Withdraw your request?"
        }
    }

    /// Leaving never resets a payment: settling up stays between the player and the host.
    static func leaveMessage(_ event: EventDetail) -> LocalizedStringKey {
        guard event.viewer.action == .openChat else { return "You can send a new request later if places remain." }
        if event.viewer.paymentStatus == .hostConfirmed {
            // swiftlint:disable:next line_length
            return "The host confirmed your payment. Any refund is between you and the host. You'll lose access to the chat and payment details."
        }
        return "Your place goes to someone else. You'll lose access to the chat and payment details."
    }

    /// Takes the event from the dialog: closing the dialog has already cleared `leaving`.
    private func leave(_ event: EventDetail) async {
        do {
            _ = try await membershipService.leave(eventID: event.id)
        } catch {
            leaveError = MembershipMessages.command(error)
        }
        await load()
    }

    private func reload() {
        Task { await load() }
    }

    private func edit() async {
        do {
            editing = try await hostService.editable(id: eventID)
        } catch {
            manageError = EventMessages.command(error)
        }
    }

    private func load() async {
        do {
            state = .loaded(try await service.event(id: eventID))
        } catch APIError.notFound {
            state = .failed(message: "This event isn't available. It may have been removed or hidden.")
        } catch {
            state = .failed(message: "Check your connection and try again.")
        }
    }
}

private struct EventDetailsContent: View {
    let event: EventDetail
    let onEdit: () -> Void
    let onCancel: () -> Void
    let onRequest: () -> Void
    let onLeave: () -> Void
    let onOpenChat: () -> Void
    let onChanged: () -> Void
    @Environment(ConfigStore.self) private var configStore
    @Environment(AuthSession.self) private var session
    @Environment(\.locale) private var locale

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                if event.status == .cancelled {
                    cancelledNotice
                }
                SportArtwork(sportID: event.sportID)

                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    TranslatableText(text: event.title, font: Theme.Fonts.title)
                    FlowLayout(spacing: Theme.Spacing.small) {
                        TagLabel(verbatim: sportName)
                        if event.beginnerFriendly { TagLabel(title: "Beginner-friendly") }
                    }
                    EventTimeLabel(start: event.startAt, end: event.endAt, eventTimeZone: event.eventTimeZone)
                }

                hostRow
                PostEventSection(event: event, onChanged: onChanged)
                MemberPrivateSection(event: event, onChanged: onChanged)
                venue
                costs
                section("About") { TranslatableText(text: event.description) }
                if !event.equipmentNotes.isEmpty {
                    section("What to bring") { TranslatableText(text: event.equipmentNotes) }
                }
                section("Event languages") {
                    FlowLayout(spacing: Theme.Spacing.small) {
                        ForEach(event.eventLanguages, id: \.self) { TagLabel(verbatim: SpokenLanguages.name($0, locale: locale)) }
                    }
                }
                participants
            }
            .padding(Theme.Spacing.medium)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            EventActionBar(event: event, onEdit: onEdit, onCancel: onCancel, onRequest: onRequest, onLeave: onLeave,
                           onOpenChat: onOpenChat)
        }
    }

    private var sportName: String {
        configStore.config?.sports.first { $0.id == event.sportID }?.names.name(for: locale) ?? event.sportID
    }

    private var cancelledNotice: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Label("This event was cancelled", systemImage: "xmark.circle")
                .font(Theme.Fonts.headline)
            if let reason = event.cancelReason {
                TranslatableText(text: reason)
            }
            Text("Refunds are arranged with the organizer.")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    // MARK: Host

    @ViewBuilder
    private var hostRow: some View {
        let label = HStack(spacing: Theme.Spacing.small + Theme.Spacing.tiny) {
            MemberAvatar(photoID: event.host.photoID, name: event.host.name, size: 48)
            VStack(alignment: .leading, spacing: 0) {
                Text("Host")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
                Text(verbatim: event.host.name)
                    .font(Theme.Fonts.headline)
                    .foregroundStyle(Theme.Colors.textPrimary)
            }
        }
        if let hostID = event.host.id {
            NavigationLink { MemberProfileView(userID: hostID) } label: { label }
                .buttonStyle(.plain)
        } else {
            label
        }
    }

    // MARK: Venue

    private var venue: some View {
        section("Venue") {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Text(verbatim: event.venueName)
                    .font(Theme.Fonts.headline)
                if let address = event.venueAddress, !address.isEmpty {
                    Text(verbatim: address)
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                switch event.bookingStatus {
                case .hostReserved:
                    Label("Host says venue is reserved.", systemImage: "checkmark.seal")
                        .font(Theme.Fonts.caption)
                case .notYetReserved:
                    Label("The venue isn't reserved yet.", systemImage: "clock")
                        .font(Theme.Fonts.caption)
                case .notNeeded:
                    EmptyView()
                }
                Map(initialPosition: .region(MKCoordinateRegion(
                    center: event.location.coordinate,
                    span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)))) {
                    Marker(event.venueName, systemImage: SportSymbol.name(for: event.sportID), coordinate: event.location.coordinate)
                        .tint(Theme.Colors.primary)
                }
                .frame(height: 180)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                Button("Open in Maps", systemImage: "map", action: openInMaps)
                    .buttonStyle(.secondary)
            }
        }
    }

    private func openInMaps() {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: event.location.coordinate))
        item.name = event.venueName
        item.openInMaps()
    }

    // MARK: Costs

    private var costs: some View {
        section("Cost") {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                PriceLabel(money: event.price)
                    .font(Theme.Fonts.headline)
                switch event.paymentMode {
                case .free: EmptyView()
                case .payAtVenue: Text("Pay at the venue.")
                case .payOrganizer: Text("Pay the host directly. Payment details are shared with accepted players.")
                }
                Text("SportHop doesn't take payments. Players and hosts settle costs between themselves.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
                if !event.cancellationNote.isEmpty {
                    Text("Cancellation terms")
                        .font(Theme.Fonts.caption.weight(.semibold))
                        .padding(.top, Theme.Spacing.tiny)
                    TranslatableText(text: event.cancellationNote)
                }
            }
        }
    }

    // MARK: Participants

    private var participants: some View {
        section(event.viewer.action == .ended ? "Who was there" : "Who's going") {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Text(event.spotsLeft > 0 ? "\(event.participantCount) of \(event.capacity) places taken" : "Full")
                    .font(Theme.Fonts.body)
                // After the end the host still comes here to mark attendance.
                if event.viewer.action == .manage || event.viewer.attendanceOpen == true {
                    manageLink
                }
                if let roster = event.roster {
                    ForEach(roster) { member in
                        NavigationLink { MemberProfileView(userID: member.userID) } label: {
                            HStack(spacing: Theme.Spacing.small + Theme.Spacing.tiny) {
                                MemberAvatar(photoID: member.photoID, name: member.displayName, size: 40)
                                Text(verbatim: member.displayName)
                                    .foregroundStyle(Theme.Colors.textPrimary)
                                if member.isHost {
                                    TagLabel(title: "Host")
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(Theme.Colors.textMuted)
                            }
                            .frame(minHeight: Theme.minTapTarget)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    Text("Sign in to see who's going.")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
            }
        }
    }

    /// The host's way to requests, the roster and payments.
    private var manageLink: some View {
        NavigationLink { ManageMembersView(event: event, onChanged: onChanged) } label: {
            HStack {
                if event.viewer.action == .manage {
                    Label("Requests and players", systemImage: "person.2")
                } else {
                    Label("Mark attendance", systemImage: "checklist")
                }
                Spacer(minLength: 0)
                if let count = event.viewer.requestCount, count > 0 {
                    Text(verbatim: "\(count)")
                        .font(Theme.Fonts.caption.weight(.semibold))
                        .foregroundStyle(Theme.Colors.onPrimary)
                        .padding(.horizontal, Theme.Spacing.small)
                        .padding(.vertical, Theme.Spacing.tiny)
                        .background(Theme.Colors.primary, in: Capsule())
                        .accessibilityLabel(Text("\(count) open requests"))
                }
                Image(systemName: "chevron.right")
                    .foregroundStyle(Theme.Colors.textMuted)
            }
            .frame(minHeight: Theme.minTapTarget)
        }
        .buttonStyle(.secondary)
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text(title)
                .font(Theme.Fonts.headline)
                .foregroundStyle(Theme.Colors.textPrimary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Sport artwork until real event photos exist (v1 has no event image uploads).
struct SportArtwork: View {
    let sportID: String

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.card)
            .fill(Theme.Colors.primary.gradient)
            .frame(height: 140)
            .overlay {
                Image(systemName: SportSymbol.name(for: sportID))
                    .font(.system(size: 64, weight: .semibold))
                    .foregroundStyle(Theme.Colors.onPrimary.opacity(0.9))
            }
            .accessibilityHidden(true)
    }
}

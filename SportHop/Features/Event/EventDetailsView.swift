import MapKit
import SwiftUI

/// Event details: everything a visitor needs to decide before asking to join, including costs
/// and cancellation terms. The call to action follows the server's `viewer.action`; joining,
/// leaving and managing arrive with SC-06/SC-07.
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

    var body: some View {
        LoadStateView(
            state: state,
            retry: { Task { await load() } },
            skeleton: { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) },
            empty: { EmptyView() },
            content: { event in
                EventDetailsContent(event: event, onEdit: { Task { await edit() } }, onCancel: { isCancelling = true })
            }
        )
        .background(Theme.Colors.background)
        .navigationTitle("Event")
        .navigationBarTitleDisplayMode(.inline)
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
            EventActionBar(event: event, onEdit: onEdit, onCancel: onCancel)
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
        section("Who's going") {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Text(event.spotsLeft > 0 ? "\(event.participantCount) of \(event.capacity) places taken" : "Full")
                    .font(Theme.Fonts.body)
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

/// Round member photo, or initials while there is none.
struct MemberAvatar: View {
    let photoID: String?
    let name: String
    var size: CGFloat = 40
    @Environment(AuthSession.self) private var session

    var body: some View {
        AvatarStack(avatars: [AvatarItem(
            id: photoID ?? name,
            initials: String(name.prefix(1)),
            image: photoID.flatMap { session.photos.images[$0] }.map(Image.init))], size: size)
            .task(id: photoID) {
                if let photoID { await session.photos.load(photoID) }
            }
    }
}

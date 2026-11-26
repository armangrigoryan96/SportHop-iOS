import MapKit
import SwiftUI

struct DiscoverView: View {
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(ConfigStore.self) private var configStore
    @Environment(AuthSession.self) private var session
    @Environment(Analytics.self) private var analytics
    @Environment(\.eventService) private var eventService
    @Environment(\.peopleService) private var peopleService
    @State private var model: DiscoverModel?
    @State private var peopleModel: PeopleModel?
    @State private var isShowingPeople = false
    @State private var openedPersonID: String?
    @State private var invitedPerson: PersonSummary?
    @State private var isCreatingEvent = false
    @State private var isShowingFilters = false
    @State private var openedEventID: String?
    @State private var isShowingInbox = false
    @State private var isShowingProfile = false

    private var mainPhotoID: String? {
        session.isSignedIn ? session.me?.photos.first { $0.slot == 1 }?.id : nil
    }

    var body: some View {
        Group {
            if let model, let peopleModel {
                DiscoverContent(model: model, peopleModel: peopleModel, config: configStore.config,
                                openEvent: openEvent, createEvent: createEvent, showFilters: { isShowingFilters = true },
                                showPeople: { isShowingPeople = true })
            } else {
                Theme.Colors.background
            }
        }
        .background(Theme.Colors.background)
        .navigationTitle("Discover")
        .navigationBarTitleDisplayMode(.inline)
        // Header as in the nomadtable reference: own photo (opens Profile), logo, bell.
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { isShowingProfile = true } label: {
                    MemberAvatar(photoID: mainPhotoID, name: session.me?.profile.displayName ?? "", size: 34)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Profile"))
            }
            ToolbarItem(placement: .principal) {
                HStack(spacing: Theme.Spacing.small) {
                    Image("Logo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 26, height: 26)
                        .foregroundStyle(Theme.Colors.primary)
                    Text(verbatim: "SportHop")
                        .font(.system(.title3, design: .rounded, weight: .bold))
                        .foregroundStyle(Theme.Colors.textPrimary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLabel(Text("Discover"))
            }
            if session.isSignedIn {
                ToolbarItem(placement: .topBarTrailing) {
                    InboxBellButton { isShowingInbox = true }
                }
            }
        }
        .navigationDestination(isPresented: $isShowingProfile) {
            ProfileView()
        }
        .sheet(isPresented: $isShowingFilters) {
            if let model {
                DiscoverFiltersView(filters: model.filters) { filters in
                    Task { await model.applyFilters(filters) }
                }
            }
        }
        .sheet(isPresented: $isCreatingEvent) {
            NavigationStack {
                EventFormView { result in
                    if case .published(let id) = result { openedEventID = id }
                }
            }
        }
        .navigationDestination(item: $openedEventID) { id in
            EventDetailsView(eventID: id)
        }
        .navigationDestination(isPresented: $isShowingInbox) {
            InboxView()
        }
        .navigationDestination(isPresented: $isShowingPeople) {
            if let peopleModel {
                CityPeopleView(model: peopleModel, config: configStore.config,
                               openPerson: openPerson, invite: { invitedPerson = $0 })
            }
        }
        .navigationDestination(item: $openedPersonID) { id in
            MemberProfileView(userID: id)
        }
        .sheet(item: $invitedPerson) { person in
            NavigationStack { InviteToEventView(person: person) }
        }
        .task {
            if model == nil {
                let discover = DiscoverModel(service: eventService, location: DeviceLocationProvider())
                model = discover
                peopleModel = PeopleModel(service: peopleService, cityID: discover.cityID)
                discover.useHomeCity(session.me?.profile.homeCityID)
            }
            await model?.loadIfNeeded()
            // Faces for the "Who's in town" button.
            if session.isSignedIn { await peopleModel?.loadIfNeeded() }
        }
        .onChange(of: session.me?.profile.homeCityID) { _, id in
            model?.useHomeCity(id)
        }
        .onChange(of: model?.cityID) { _, id in
            guard let id else { return }
            peopleModel?.setCity(id)
            if isShowingPeople, session.isSignedIn { trackPeopleViewed() }
        }
        .onChange(of: isShowingPeople) { _, showing in
            guard showing, session.isSignedIn else { return }
            trackPeopleViewed()
        }
        .onReceive(NotificationCenter.default.publisher(for: .peopleSettingChanged)) { _ in
            Task { await peopleModel?.reload() }
        }
        .onChange(of: configStore.config?.browsableCities) { _, cities in
            model?.validateCity(in: cities ?? [])
        }
        // Avatars and rosters depend on being signed in.
        .onChange(of: session.isSignedIn) { _, signedIn in
            Task {
                await model?.reload()
                if signedIn { await peopleModel?.reload() }
            }
        }
        // A blocked host's events leave the list; an unblocked host's come back.
        .onReceive(NotificationCenter.default.publisher(for: .blocksChanged)) { _ in
            Task {
                await model?.reload()
                await peopleModel?.reload()
            }
        }
    }

    private func createEvent() {
        gate.perform(.createEvent) {
            analytics.track(.createEventOpened)
            isCreatingEvent = true
        }
    }

    private func openEvent(_ id: String) {
        openedEventID = id
    }

    private func openPerson(_ person: PersonSummary) {
        analytics.track(.peopleProfileOpened, cityID: model?.cityID)
        openedPersonID = person.id
    }

    private func trackPeopleViewed() {
        analytics.track(.peopleListViewed, cityID: model?.cityID)
    }
}

/// People in the Discover city, opened from "Who's in town".
private struct CityPeopleView: View {
    let model: PeopleModel
    let config: AppConfig?
    let openPerson: (PersonSummary) -> Void
    let invite: (PersonSummary) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.medium) {
                PeopleSection(model: model, config: config, openPerson: openPerson, invite: invite)
            }
            .padding(Theme.Spacing.medium)
        }
        .refreshable { await model.reload() }
        .background(Theme.Colors.background)
        .navigationTitle("Who's in town")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.loadIfNeeded() }
    }
}

/// The map fills the screen with the controls on top of it, as in the nomadtable reference;
/// the list is the same results full screen.
private struct DiscoverContent: View {
    @Bindable var model: DiscoverModel
    let peopleModel: PeopleModel
    let config: AppConfig?
    let openEvent: (String) -> Void
    let createEvent: () -> Void
    let showFilters: () -> Void
    let showPeople: () -> Void
    @Environment(AuthSession.self) private var session
    @Environment(\.locale) private var locale
    @State private var mapFailed = false

    private var city: City? { config?.cities.first { $0.id == model.cityID } }

    var body: some View {
        switch model.mode {
        case .map: mapScreen
        case .list: listScreen
        }
    }

    // MARK: - Top and bottom controls

    private var topControls: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Spacing.small) {
                    cityMenu
                    Spacer(minLength: 0)
                    PeoplePill(people: peopleModel.items, action: showPeople)
                }
                HStack(spacing: Theme.Spacing.small) {
                    cityMenu
                    Spacer(minLength: 0)
                    PeoplePill(people: peopleModel.items, showsFaces: false, action: showPeople)
                }
                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    cityMenu
                    PeoplePill(people: peopleModel.items, showsFaces: false, action: showPeople)
                }
            }
            filterBar
            AreaNotices(model: model)
        }
    }

    @ViewBuilder
    private var cityMenu: some View {
        if let cities = config?.browsableCities, !cities.isEmpty {
            CityMenu(cities: cities, selectedID: model.cityID, onSelect: model.selectCity)
        }
    }

    /// "List" / "Map" in the middle, "+" on the right.
    private var bottomBar: some View {
        ZStack {
            Button {
                model.mode = model.mode == .map ? .list : .map
            } label: {
                Group {
                    if model.mode == .map {
                        Label("List", systemImage: "list.bullet")
                    } else {
                        Label("Map", systemImage: "map")
                    }
                }
                .font(Theme.Fonts.headline)
                .foregroundStyle(Theme.Colors.textPrimary)
                .padding(.horizontal, Theme.Spacing.large)
                .frame(minHeight: Theme.minTapTarget + Theme.Spacing.tiny)
                .floatingCapsule()
            }
            .buttonStyle(.plain)

            HStack {
                Spacer()
                FloatingCircleButton(title: "Create event", systemImage: "plus", isProminent: true, action: createEvent)
            }
        }
    }

    // MARK: - Filters

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.small) {
                Button(action: showFilters) {
                    Label {
                        model.filters.activeCount > 0 ? Text("Filters · \(model.filters.activeCount)") : Text("Filters")
                    } icon: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .font(Theme.Fonts.headline)
                    .foregroundStyle(model.filters.activeCount > 0 ? Theme.Colors.onPrimary : Theme.Colors.textPrimary)
                    .padding(.horizontal, Theme.Spacing.medium)
                    .frame(minHeight: Theme.minTapTarget)
                    .background(model.filters.activeCount > 0 ? Theme.Colors.primary : Theme.Colors.background, in: Capsule())
                    .shadow(color: Theme.floatingShadow, radius: 6, y: 2)
                }
                .buttonStyle(.plain)

                SportChip(title: "All", isSelected: model.filters.sportIDs.isEmpty) {
                    model.selectSport(nil)
                }
                .floating()
                ForEach(config?.sports ?? []) { sport in
                    SportChip(verbatim: sport.names.name(for: locale), isSelected: model.filters.sportIDs == [sport.id]) {
                        model.selectSport(sport.id)
                    }
                    .floating()
                }
            }
            .padding(.vertical, Theme.Spacing.small)
        }
        // Let chips scroll under the screen edge instead of clipping at the content padding.
        .scrollClipDisabled()
    }

    // MARK: - Map

    private var mapScreen: some View {
        ZStack {
            if mapFailed {
                Theme.Colors.background
            } else {
                map
            }

            VStack(spacing: Theme.Spacing.small) {
                topControls
                mapNotices
                Spacer(minLength: 0)
                if mapFailed {
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        Text("The map isn't available right now. The list shows the same games.")
                            .font(Theme.Fonts.body)
                            .foregroundStyle(Theme.Colors.textMuted)
                        Button("Show list") { model.mode = .list }
                            .buttonStyle(.secondary)
                    }
                    .card()
                    Spacer(minLength: 0)
                } else {
                    HStack {
                        Spacer()
                        FloatingCircleButton(title: "My location", systemImage: "location") {
                            Task { await model.locateMe() }
                        }
                    }
                }
                mapCard
                bottomBar
            }
            .padding(.horizontal, Theme.Spacing.medium)
            .padding(.vertical, Theme.Spacing.small)
        }
    }

    @ViewBuilder
    private var mapNotices: some View {
        if model.pendingBounds != nil {
            Button("Search this area", systemImage: "arrow.clockwise", action: model.searchPendingArea)
                .font(Theme.Fonts.headline)
                .foregroundStyle(Theme.Colors.textPrimary)
                .padding(.horizontal, Theme.Spacing.medium)
                .frame(minHeight: Theme.minTapTarget)
                .floatingCapsule()
        }
        if model.mapPhase == .loading {
            ProgressView()
                .padding(Theme.Spacing.medium)
                .floatingCapsule(Circle())
        }
        if model.mapPhase == .failed {
            RetryBanner { Task { await model.reload() } }
                .shadow(color: Theme.floatingShadow, radius: 6, y: 2)
        }
        if model.mapCapped {
            Label("Showing the first 200 games. Zoom in to see everything in this area.", systemImage: "info.circle")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textPrimary)
                .padding(.horizontal, Theme.Spacing.medium)
                .padding(.vertical, Theme.Spacing.small)
                .floatingCapsule(RoundedRectangle(cornerRadius: Theme.Radius.control))
        }
    }

    /// The tapped game, or why there is nothing to tap.
    @ViewBuilder
    private var mapCard: some View {
        if let event = model.selectedEvent {
            card(for: event)
                .shadow(color: Theme.floatingShadow, radius: 8, y: 2)
                .overlay(alignment: .topTrailing) {
                    Button {
                        model.selectedEventID = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Theme.Colors.textMuted)
                            .frame(width: 30, height: 30)
                            .background(Theme.Colors.secondary, in: Circle())
                            .frame(width: Theme.minTapTarget, height: Theme.minTapTarget)
                    }
                    .buttonStyle(.plain)
                    .padding(Theme.Spacing.tiny)
                    .accessibilityLabel(Text("Close"))
                }
        } else if model.mapPhase == .loaded && model.mapItems.isEmpty && !mapFailed {
            // Compact, so the map stays visible.
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Label("No games match your filters", systemImage: "sportscourt")
                    .font(Theme.Fonts.headline)
                    .foregroundStyle(Theme.Colors.textPrimary)
                if hasFilters {
                    Button("Clear filters", action: clearAll)
                        .buttonStyle(.secondary)
                }
            }
            .card()
            .shadow(color: Theme.floatingShadow, radius: 8, y: 2)
        }
    }

    private var map: some View {
        EventMapView(
            events: model.mapItems,
            selectedID: model.selectedEventID,
            avatars: pinAvatars,
            cityCenter: city.map { CLLocationCoordinate2D(latitude: $0.location.lat, longitude: $0.location.lng) }
                ?? CLLocationCoordinate2D(latitude: 41.7151, longitude: 44.8271),
            recenterToken: model.recenterToken,
            userFocus: model.userFocus,
            showsUserLocation: model.showsUserLocation,
            onSelect: { model.selectedEventID = $0 },
            onUserMovedMap: model.mapRegionChanged,
            onLoadFailure: { mapFailed = true }
        )
        .accessibilityLabel(Text("Map of games"))
        .task(id: model.mapItems.map(\.id)) {
            await session.photos.loadThumbnails(model.mapItems.compactMap { $0.avatars?.first?.photoID })
        }
    }

    /// First member photo per game, once loaded. Guests get none from the server.
    private var pinAvatars: [String: UIImage] {
        var result: [String: UIImage] = [:]
        for event in model.mapItems {
            if let id = event.avatars?.first?.photoID, let image = session.photos.image(id, .thumbnail) {
                result[event.id] = image
            }
        }
        return result
    }

    // MARK: - List

    private var listScreen: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.medium) {
                topControls
                listSection
            }
            .padding(Theme.Spacing.medium)
            // Room for the floating buttons under the last card.
            .padding(.bottom, Theme.minTapTarget * 2)
        }
        .refreshable { await model.reload() }
        .overlay(alignment: .bottom) {
            bottomBar
                .padding(.horizontal, Theme.Spacing.medium)
                .padding(.vertical, Theme.Spacing.small)
        }
    }

    @ViewBuilder
    private var listSection: some View {
        switch model.listPhase {
        case .idle, .loading:
            ForEach(0..<2, id: \.self) { _ in
                EventCard(model: .placeholder, onView: {})
                    .redacted(reason: .placeholder)
            }
        case .failed:
            RetryBanner { Task { await model.reload() } }
        case .loaded where model.listItems.isEmpty:
            NoResultsView(hasFilters: hasFilters, clear: clearAll, create: createEvent)
        case .loaded:
            ForEach(model.listItems) { event in
                card(for: event)
                    .task { await model.loadMoreIfNeeded(after: event) }
            }
            if model.isLoadingMore {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - Shared

    private var hasFilters: Bool {
        model.filters.activeCount > 0 || !model.filters.sportIDs.isEmpty || model.isAreaSearch
    }

    private func card(for event: EventSummary) -> some View {
        EventCard(model: cardModel(for: event)) { openEvent(event.id) }
            .task(id: event.id) {
                await session.photos.loadThumbnails((event.avatars ?? []).compactMap(\.photoID))
            }
    }

    private func cardModel(for event: EventSummary) -> EventCardModel {
        EventCardModel(
            title: event.title,
            sportName: config?.sports.first { $0.id == event.sportID }?.names.name(for: locale) ?? event.sportID,
            start: event.startAt,
            end: event.endAt,
            timeZone: event.eventTimeZone,
            area: event.venueName,
            isBeginnerFriendly: event.beginnerFriendly,
            price: event.price,
            showsMembers: event.avatars != nil,
            avatars: (event.avatars ?? []).enumerated().map { index, avatar in
                AvatarItem(
                    id: avatar.photoID ?? "\(index)",
                    initials: avatar.initial ?? "",
                    image: avatar.photoID.flatMap { session.photos.image($0, .thumbnail) }.map(Image.init))
            },
            participantCount: event.participantCount,
            spotsLeft: event.spotsLeft
        )
    }

    private func clearAll() { model.clearAll() }
}

#if DEBUG
#Preview {
    let session = AuthSession()
    let store = ConfigStore(service: MockConfigService())
    NavigationStack { DiscoverView() }
        .environment(session)
        .environment(ProtectedActionGate(session: session))
        .environment(store)
        .environment(Analytics(sink: LoggingAnalyticsSink()))
        .environment(InboxStore(service: UnconfiguredNotificationService()))
        .environment(PushRegistrar.shared)
        .environment(NotificationRouter.shared)
        .task { await store.load() }
}
#endif

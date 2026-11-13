import MapKit
import SwiftUI

struct DiscoverView: View {
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(ConfigStore.self) private var configStore
    @Environment(AuthSession.self) private var session
    @Environment(Analytics.self) private var analytics
    @Environment(\.eventService) private var eventService
    @Environment(\.locale) private var locale
    @State private var model: DiscoverModel?
    @State private var isCreatingEvent = false
    @State private var isShowingFilters = false
    @State private var openedEventID: String?
    @State private var isShowingInbox = false

    var body: some View {
        Group {
            if let model {
                DiscoverContent(model: model, config: configStore.config, openEvent: openEvent, createEvent: createEvent,
                                showFilters: { isShowingFilters = true })
            } else {
                Theme.Colors.background
            }
        }
        .background(Theme.Colors.background)
        .navigationTitle("Discover")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if session.isSignedIn {
                ToolbarItem(placement: .topBarLeading) {
                    InboxBellButton { isShowingInbox = true }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button(action: createEvent) {
                    Label("Create event", systemImage: "plus")
                }
            }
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
        .task {
            if model == nil {
                model = DiscoverModel(service: eventService, location: DeviceLocationProvider())
            }
            await model?.loadIfNeeded()
        }
        .onChange(of: configStore.config?.browsableCities) { _, cities in
            model?.validateCity(in: cities ?? [])
        }
        // Avatars and rosters depend on being signed in.
        .onChange(of: session.isSignedIn) { _, _ in
            Task { await model?.reload() }
        }
        // A blocked host's events leave the list; an unblocked host's come back.
        .onReceive(NotificationCenter.default.publisher(for: .blocksChanged)) { _ in
            Task { await model?.reload() }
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
}

/// Everything below the toolbar. Split out so it observes the model directly.
private struct DiscoverContent: View {
    @Bindable var model: DiscoverModel
    let config: AppConfig?
    let openEvent: (String) -> Void
    let createEvent: () -> Void
    let showFilters: () -> Void
    @Environment(AuthSession.self) private var session
    @Environment(\.locale) private var locale
    @State private var mapFailed = false

    private var city: City? { config?.cities.first { $0.id == model.cityID } }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.medium) {
                if let cities = config?.browsableCities, !cities.isEmpty {
                    CityMenu(cities: cities, selectedID: model.cityID, onSelect: model.selectCity)
                }

                Text("Find your next game")
                    .font(Theme.Fonts.display)
                    .foregroundStyle(Theme.Colors.textPrimary)

                filterBar
                areaNotices

                Picker("View", selection: $model.mode) {
                    Text("Map").tag(DiscoverModel.Mode.map)
                    Text("List").tag(DiscoverModel.Mode.list)
                }
                .pickerStyle(.segmented)

                switch model.mode {
                case .map: mapSection
                case .list: listSection
                }
            }
            .padding(Theme.Spacing.medium)
        }
        .refreshable { await model.reload() }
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
                    .background(model.filters.activeCount > 0 ? Theme.Colors.primary : Theme.Colors.secondary, in: Capsule())
                }
                .buttonStyle(.plain)

                SportChip(title: "All", isSelected: model.filters.sportIDs.isEmpty) {
                    model.selectSport(nil)
                }
                ForEach(config?.sports ?? []) { sport in
                    SportChip(verbatim: sport.names.name(for: locale), isSelected: model.filters.sportIDs == [sport.id]) {
                        model.selectSport(sport.id)
                    }
                }
            }
        }
        // Let chips scroll under the screen edge instead of clipping at the content padding.
        .scrollClipDisabled()
    }

    @ViewBuilder
    private var areaNotices: some View {
        if let notice = model.locationNotice {
            Label(notice, systemImage: "location.slash")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
        }
        if model.isNearSearch, let radius = model.filters.radiusKm {
            areaChip(Text("Within \(radius) km of you"))
        } else if model.isAreaSearch {
            areaChip(Text("In the map area"))
        }
    }

    private func areaChip(_ title: Text) -> some View {
        Button(action: model.clearArea) {
            HStack(spacing: Theme.Spacing.small) {
                title
                Image(systemName: "xmark.circle.fill")
                    .accessibilityHidden(true)
            }
            .font(Theme.Fonts.caption.weight(.medium))
            .foregroundStyle(Theme.Colors.textPrimary)
            .padding(.horizontal, Theme.Spacing.medium)
            .frame(minHeight: Theme.minTapTarget)
            .background(Theme.Colors.secondary, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Shows the whole city again"))
    }

    // MARK: - Map

    @ViewBuilder
    private var mapSection: some View {
        if mapFailed {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Text("The map isn't available right now. The list shows the same games.")
                    .font(Theme.Fonts.body)
                    .foregroundStyle(Theme.Colors.textMuted)
                Button("Show list") { model.mode = .list }
                    .buttonStyle(.secondary)
            }
            .card()
        } else {
            map
        }

        if model.mapPhase == .failed {
            RetryBanner { Task { await model.reload() } }
        }
        if model.mapCapped {
            Label("Showing the first 200 games. Zoom in to see everything in this area.", systemImage: "info.circle")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
        }

        if let event = model.selectedEvent {
            card(for: event)
        } else if model.mapPhase == .loaded {
            if model.mapItems.isEmpty {
                NoResultsView(hasFilters: model.filters.activeCount > 0 || !model.filters.sportIDs.isEmpty || model.isAreaSearch,
                              clear: clearAll, create: createEvent)
            } else {
                Text("Tap a pin to see the game.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
            }
        }
    }

    private var map: some View {
        EventMapView(
            events: model.mapItems,
            selectedID: model.selectedEventID,
            cityCenter: city.map { CLLocationCoordinate2D(latitude: $0.location.lat, longitude: $0.location.lng) }
                ?? CLLocationCoordinate2D(latitude: 41.7151, longitude: 44.8271),
            recenterToken: model.recenterToken,
            showsUserLocation: model.locationAuthorized,
            onSelect: { model.selectedEventID = $0 },
            onUserMovedMap: model.mapRegionChanged,
            onLoadFailure: { mapFailed = true }
        )
        .frame(height: 360)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
        .overlay(alignment: .top) {
            if model.pendingBounds != nil {
                Button("Search this area", systemImage: "arrow.clockwise", action: model.searchPendingArea)
                    .font(Theme.Fonts.headline)
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .padding(.horizontal, Theme.Spacing.medium)
                    .frame(minHeight: Theme.minTapTarget)
                    .background(Theme.Colors.background, in: Capsule())
                    .shadow(radius: 4, y: 2)
                    .padding(.top, Theme.Spacing.small)
            }
        }
        .overlay {
            if model.mapPhase == .loading {
                ProgressView()
                    .padding(Theme.Spacing.medium)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            }
        }
        .accessibilityLabel(Text("Map of games"))
    }

    // MARK: - List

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
            NoResultsView(hasFilters: model.filters.activeCount > 0 || !model.filters.sportIDs.isEmpty || model.isAreaSearch,
                          clear: clearAll, create: createEvent)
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

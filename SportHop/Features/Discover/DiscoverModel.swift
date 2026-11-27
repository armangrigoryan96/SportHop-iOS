import CoreLocation
import Observation
import SwiftUI

/// Discover state: city, applied filters, search area, and the list and map results. Both
/// views read the same `query`, so switching tabs never changes or resets the filters.
@MainActor
@Observable
final class DiscoverModel {
    enum Mode: String, CaseIterable {
        case map, list
    }

    enum Phase: Equatable {
        case idle, loading, loaded, failed
    }

    static let cityKey = "discover.cityID"
    static let defaultCityID = "tbilisi"

    var mode: Mode = .map {
        didSet { if mode != oldValue { Task { await loadIfNeeded() } } }
    }

    private(set) var query: EventQuery
    /// Shown on the map after the user pans; tapping "Search this area" applies it.
    var pendingBounds: MapBounds?
    var selectedEventID: String?
    /// Explains why the distance filter couldn't be used; the search falls back to the city.
    var locationNotice: LocalizedStringKey?

    private(set) var listItems: [EventSummary] = []
    private(set) var nextCursor: String?
    private(set) var listPhase: Phase = .idle
    private(set) var isLoadingMore = false
    private(set) var mapItems: [EventSummary] = []
    private(set) var mapCapped = false
    private(set) var mapPhase: Phase = .idle
    /// Bumped when the map should jump to the city (first load, city change, area cleared).
    private(set) var recenterToken = 0
    /// Where "My location" last moved the map; a new value moves it again.
    private(set) var userFocus: MapFocus?
    private(set) var showsUserLocation: Bool

    @ObservationIgnored private let service: EventService
    @ObservationIgnored private let location: LocationProvider
    @ObservationIgnored private let defaults: UserDefaults
    /// Results belong to one query; older answers arriving late are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var listGeneration = -1
    @ObservationIgnored private var mapGeneration = -1

    init(service: EventService, location: LocationProvider, defaults: UserDefaults = .standard) {
        self.service = service
        self.location = location
        self.defaults = defaults
        query = EventQuery(cityID: defaults.string(forKey: Self.cityKey) ?? Self.defaultCityID)
        showsUserLocation = location.isAuthorized
    }

    var cityID: String { query.cityID }
    var filters: EventFilters { query.filters }
    var isAreaSearch: Bool { query.bounds != nil && query.near == nil }
    var isNearSearch: Bool { query.near != nil }

    var selectedEvent: EventSummary? {
        guard let selectedEventID else { return nil }
        return mapItems.first { $0.id == selectedEventID } ?? listItems.first { $0.id == selectedEventID }
    }

    // MARK: - Changing the query

    /// Drops a saved city that is no longer browsable.
    func validateCity(in cities: [City]) {
        guard !cities.isEmpty, !cities.contains(where: { $0.id == query.cityID }) else { return }
        selectCity(cities.first { $0.id == Self.defaultCityID }?.id ?? cities[0].id)
    }

    /// Until the member picks a city themselves, Discover follows their home city.
    func useHomeCity(_ id: String?) {
        guard let id, defaults.string(forKey: Self.cityKey) == nil, id != query.cityID else { return }
        selectCity(id, remember: false)
    }

    /// A new city resets the map area and the distance search, which belong to the old place.
    func selectCity(_ id: String) {
        selectCity(id, remember: true)
    }

    private func selectCity(_ id: String, remember: Bool) {
        if remember { defaults.set(id, forKey: Self.cityKey) }
        var next = EventQuery(cityID: id, filters: query.filters)
        next.filters.radiusKm = nil
        pendingBounds = nil
        recenterToken += 1
        apply(next)
    }

    /// Sport chips apply immediately; nil = all sports.
    func selectSport(_ id: String?) {
        var next = query
        next.filters.sportIDs = id.map { [$0] } ?? []
        apply(next)
    }

    /// Apply from the filter sheet. A distance needs the current location, asked for now.
    func applyFilters(_ filters: EventFilters) async {
        var next = query
        next.filters = filters
        locationNotice = nil
        if filters.radiusKm != nil {
            do {
                let coordinate = try await location.currentLocation()
                next.near = .init(lat: coordinate.latitude, lng: coordinate.longitude)
                next.bounds = nil
                pendingBounds = nil
            } catch {
                next.filters.radiusKm = nil
                next.near = nil
                locationNotice = (error as? LocationFailure) == .denied
                    ? "Location is off, so results cover the whole city. You can allow it in Settings."
                    : "Couldn't get your location. Showing the whole city."
            }
        } else {
            next.near = nil
        }
        apply(next)
    }

    /// "My location": asks for permission if needed and moves the map there. Results stay as
    /// they are; the map then offers "Search this area" when it shows a new place.
    func locateMe() async {
        // The open card belongs to a game the map is about to leave.
        selectedEventID = nil
        do {
            let coordinate = try await location.currentLocation()
            locationNotice = nil
            showsUserLocation = true
            userFocus = MapFocus(id: (userFocus?.id ?? 0) + 1, coordinate: coordinate)
        } catch {
            locationNotice = (error as? LocationFailure) == .denied
                ? "Location is off. You can allow it in Settings."
                : "Couldn't get your location."
        }
    }

    func searchPendingArea() {
        guard let pendingBounds else { return }
        var next = query
        next.bounds = pendingBounds
        next.near = nil
        next.filters.radiusKm = nil
        self.pendingBounds = nil
        apply(next)
    }

    /// Back to the whole city (clears both the map area and the distance).
    func clearArea() {
        var next = query
        next.bounds = nil
        next.near = nil
        next.filters.radiusKm = nil
        pendingBounds = nil
        recenterToken += 1
        apply(next)
    }

    /// "Clear filters" from the no-results state: every filter, sport and area back to default.
    func clearAll() {
        locationNotice = nil
        pendingBounds = nil
        if query.bounds != nil || query.near != nil { recenterToken += 1 }
        apply(EventQuery(cityID: query.cityID))
    }

    /// Offers "Search this area" only when the map shows places the current results may miss:
    /// outside the area already searched, or anywhere when the city answer was capped at 200.
    /// Zooming in or tapping a cluster never needs a new search.
    func mapRegionChanged(to bounds: MapBounds) {
        let needsSearch = if let searched = query.bounds {
            !searched.contains(bounds)
        } else {
            mapCapped
        }
        pendingBounds = needsSearch ? bounds : nil
    }

    private func apply(_ next: EventQuery) {
        guard next != query else { return }
        query = next
        generation += 1
        selectedEventID = nil
        Task { await loadIfNeeded() }
    }

    // MARK: - Loading

    /// Loads results for the visible mode if they don't match the current query yet.
    func loadIfNeeded() async {
        switch mode {
        case .list where listGeneration != generation: await loadList()
        case .map where mapGeneration != generation: await loadMap()
        default: break
        }
    }

    /// Pull to refresh / retry: reloads the visible mode with the same query.
    func reload() async {
        generation += 1
        await loadIfNeeded()
    }

    func loadList() async {
        let current = generation
        let query = query
        listGeneration = current
        listPhase = .loading
        do {
            let page = try await service.search(query, cursor: nil)
            guard current == generation else { return }
            listItems = page.items
            nextCursor = page.nextCursor
            listPhase = .loaded
        } catch {
            guard current == generation else { return }
            listGeneration = -1
            listPhase = .failed
        }
    }

    func loadMoreIfNeeded(after item: EventSummary) async {
        guard item.id == listItems.last?.id, let cursor = nextCursor, !isLoadingMore else { return }
        let current = generation
        let query = query
        isLoadingMore = true
        defer { isLoadingMore = false }
        guard let page = try? await service.search(query, cursor: cursor), current == generation else { return }
        listItems += page.items.filter { new in !listItems.contains { $0.id == new.id } }
        nextCursor = page.nextCursor
    }

    func loadMap() async {
        let current = generation
        let query = query
        mapGeneration = current
        mapPhase = .loading
        do {
            let result = try await service.searchMap(query)
            guard current == generation else { return }
            mapItems = result.items
            mapCapped = result.capped
            mapPhase = .loaded
        } catch {
            guard current == generation else { return }
            mapGeneration = -1
            mapPhase = .failed
        }
    }
}

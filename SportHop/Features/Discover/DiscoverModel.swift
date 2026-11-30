import CoreLocation
import Observation
import SwiftUI

/// Discover state: applied filters, the map area, and the list and map results. There is no
/// city to pick (ticket 20): results are the games in the map area, loaded again whenever the map
/// shows a place outside it. Both views read the same `query`, so switching tabs never changes
/// or resets the filters.
@MainActor
@Observable
final class DiscoverModel {
    enum Mode: String, CaseIterable {
        case map, list
    }

    enum Phase: Equatable {
        case idle, loading, loaded, failed
    }

    /// Tbilisi, until the user's location or home city is known.
    static let defaultCenter = CLLocationCoordinate2D(latitude: 41.7151, longitude: 44.8271)

    var mode: Mode = .map {
        didSet { if mode != oldValue { Task { await loadIfNeeded() } } }
    }

    private(set) var query: EventQuery
    var selectedEventID: String?
    /// Explains why the distance filter couldn't be used; the search falls back to the map area.
    var locationNotice: LocalizedStringKey?

    private(set) var listItems: [EventSummary] = []
    private(set) var nextCursor: String?
    private(set) var listPhase: Phase = .idle
    private(set) var isLoadingMore = false
    private(set) var mapItems: [EventSummary] = []
    private(set) var mapCapped = false
    private(set) var mapPhase: Phase = .idle
    /// Where the map stands at start: the user, else their home city.
    private(set) var center = DiscoverModel.defaultCenter
    /// Bumped when the map should jump to `center`.
    private(set) var recenterToken = 0
    /// Where "My location" last moved the map; a new value moves it again.
    private(set) var userFocus: MapFocus?
    private(set) var showsUserLocation: Bool

    @ObservationIgnored private let service: EventService
    @ObservationIgnored private let location: LocationProvider
    /// Set once the map shows the user or they moved it; the home city no longer moves it then.
    @ObservationIgnored private var isPlaced = false
    /// Results belong to one query; older answers arriving late are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var listGeneration = -1
    @ObservationIgnored private var mapGeneration = -1

    init(service: EventService, location: LocationProvider) {
        self.service = service
        self.location = location
        query = EventQuery(bounds: Self.area(around: Self.defaultCenter))
        showsUserLocation = location.isAuthorized
    }

    var filters: EventFilters { query.filters }
    var isNearSearch: Bool { query.near != nil }
    /// Center of the searched area; People shows the city closest to it.
    var areaCenter: CLLocationCoordinate2D? {
        query.bounds.map { CLLocationCoordinate2D(latitude: $0.centerLat, longitude: $0.centerLng) }
    }

    /// The area searched around a spot the map moves to: twice what the map shows.
    static func area(around center: CLLocationCoordinate2D) -> MapBounds {
        MapBounds(centerLat: center.latitude, centerLng: center.longitude,
                  latSpan: EventMapView.citySpan.latitudeDelta, lngSpan: EventMapView.citySpan.longitudeDelta).scaled(2)
    }

    var selectedEvent: EventSummary? {
        guard let selectedEventID else { return nil }
        return mapItems.first { $0.id == selectedEventID } ?? listItems.first { $0.id == selectedEventID }
    }

    // MARK: - Changing the query

    /// At start the map stands on the user when location is already allowed (never asks here).
    func placeAtUser() async {
        guard !isPlaced, location.isAuthorized,
              let coordinate = try? await location.currentLocation(), !isPlaced else { return }
        isPlaced = true
        move(to: coordinate)
    }

    /// Otherwise on the member's home city, until the map shows the user or they move it.
    func useHomeCity(_ city: City?) {
        guard !isPlaced, let city else { return }
        move(to: CLLocationCoordinate2D(latitude: city.location.lat, longitude: city.location.lng))
    }

    private func move(to coordinate: CLLocationCoordinate2D) {
        center = coordinate
        recenterToken += 1
        var next = query
        next.bounds = Self.area(around: coordinate)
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
            } catch {
                next.filters.radiusKm = nil
                next.near = nil
                locationNotice = (error as? LocationFailure) == .denied
                    ? "Location is off, so results cover the map area. You can allow it in Settings."
                    : "Couldn't get your location. Showing the map area."
            }
        } else {
            next.near = nil
        }
        apply(next)
    }

    /// "My location": asks for permission if needed, moves the map there and searches around.
    func locateMe() async {
        // The open card belongs to a game the map is about to leave.
        selectedEventID = nil
        do {
            let coordinate = try await location.currentLocation()
            locationNotice = nil
            showsUserLocation = true
            isPlaced = true
            userFocus = MapFocus(id: (userFocus?.id ?? 0) + 1, coordinate: coordinate)
            var next = query
            next.bounds = Self.area(around: coordinate)
            apply(next)
        } catch {
            locationNotice = (error as? LocationFailure) == .denied
                ? "Location is off. You can allow it in Settings."
                : "Couldn't get your location."
        }
    }

    /// Back from "within N km of you" to the map area.
    func clearArea() {
        var next = query
        next.near = nil
        next.filters.radiusKm = nil
        apply(next)
    }

    /// "Clear filters" from the no-results state: every filter, sport and distance back to default.
    func clearAll() {
        locationNotice = nil
        apply(EventQuery(bounds: query.bounds))
    }

    /// The map stopped moving. Searches again when it shows places outside the searched area, or
    /// anywhere when that answer was capped at 200. A distance search ignores the map.
    func mapRegionChanged(to bounds: MapBounds) {
        isPlaced = true
        guard query.near == nil else { return }
        if let searched = query.bounds, searched.contains(bounds), !mapCapped { return }
        var next = query
        next.bounds = bounds.scaled(2)
        apply(next)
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

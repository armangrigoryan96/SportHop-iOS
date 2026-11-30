import MapKit
import SwiftUI

/// Tap the map or move it to place the pin, then name the place. Name and address are suggested
/// from the map (a tapped park or stadium fills both) and never replace what the host typed.
/// Coordinates describe the venue, never anyone's location.
struct VenuePinView: View {
    /// Cities open for events; the pin must lie near one of them, which becomes the event city.
    let cities: [City]
    let current: VenueChoice?
    let onDone: (VenueChoice) -> Void

    @State private var position: MapCameraPosition
    @State private var center: CLLocationCoordinate2D
    @State private var span: MKCoordinateSpan
    @State private var name: String
    @State private var address: String
    @State private var nameEdited: Bool
    @State private var addressEdited: Bool
    /// Last values filled in from the map; anything else in the fields was typed by the host.
    @State private var suggestedName: String?
    @State private var suggestedAddress: String?
    @State private var isPublicPlace: Bool
    @State private var looksPublic = false
    @State private var lookup: Task<Void, Never>?
    @State private var isLookingUp = false
    @State private var locator = DeviceLocationProvider()
    @State private var isLocating = false
    @State private var locationNotice: LocalizedStringKey?

    private static let nameLimit = CharacterLimit(min: 1, max: 120)
    private static let addressLimit = CharacterLimit(min: 1, max: 300)

    init(cities: [City], start: CLLocationCoordinate2D, current: VenueChoice?, onDone: @escaping (VenueChoice) -> Void) {
        self.cities = cities
        self.current = current
        self.onDone = onDone
        let start = current.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lng) } ?? start
        let region = MKCoordinateRegion(center: start, latitudinalMeters: 1500, longitudinalMeters: 1500)
        _position = State(initialValue: .region(region))
        _center = State(initialValue: start)
        _span = State(initialValue: region.span)
        _name = State(initialValue: current?.name ?? "")
        _address = State(initialValue: current?.address ?? "")
        _nameEdited = State(initialValue: current != nil)
        _addressEdited = State(initialValue: current != nil)
        _isPublicPlace = State(initialValue: current != nil)
    }

    /// The city the event will belong to; nil when the pin is far from every open city.
    private var pinCity: City? {
        City.nearest(to: center.latitude, center.longitude, in: cities, within: City.eventRadiusMeters)
    }

    private var canSave: Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedAddress = address.trimmingCharacters(in: .whitespaces)
        return Self.nameLimit.isValid(trimmedName) && Self.addressLimit.isValid(trimmedAddress) && isPublicPlace
            && pinCity != nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                map

                Text("Tap the map or move it to place the pin.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
                if let locationNotice {
                    Text(locationNotice)
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                if pinCity == nil {
                    Label("SportHop isn't available here yet. Place the pin in a city where it's open.",
                          systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.error)
                }

                FormField(label: "Place name", text: $name, limit: Self.nameLimit)
                    .onChange(of: name) { _, new in nameEdited = !new.isEmpty && new != suggestedName }
                FormField(label: "Address", text: $address, limit: Self.addressLimit, isLoading: isLookingUp)
                    .onChange(of: address) { _, new in addressEdited = !new.isEmpty && new != suggestedAddress }

                Toggle("This is a public place, like a park, pitch or sports center", isOn: $isPublicPlace)
                    .font(Theme.Fonts.headline)
                if looksPublic && !isPublicPlace {
                    Text("Looks like a public place. Turn this on if that's right.")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.primary)
                }
                Text("Never use a home address. Placing a pin doesn't book a court.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
            }
            .padding(Theme.Spacing.large)
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle("Place a pin")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Use this place") {
                    onDone(.pin(name: name.trimmingCharacters(in: .whitespaces),
                                address: address.trimmingCharacters(in: .whitespaces),
                                lat: center.latitude, lng: center.longitude))
                }
                .disabled(!canSave)
            }
        }
        .task {
            if current == nil { startLookup(at: center, nearbyPlaces: false) }
        }
        .onDisappear { lookup?.cancel() }
    }

    private var map: some View {
        MapReader { proxy in
            Map(position: $position)
                .mapStyle(.standard(pointsOfInterest: .including(PinPlaceLookup.categories)))
                .onMapCameraChange(frequency: .onEnd) { context in
                    span = context.region.span
                    let moved = context.region.center
                    // The end of our own move to a tapped point isn't a new place.
                    guard CLLocation(latitude: moved.latitude, longitude: moved.longitude)
                        .distance(from: CLLocation(latitude: center.latitude, longitude: center.longitude)) > 2 else { return }
                    center = moved
                    startLookup(at: moved, nearbyPlaces: false)
                }
                .onTapGesture { point in
                    guard let coordinate = proxy.convert(point, from: .local) else { return }
                    movePin(to: coordinate, nearbyPlaces: true)
                }
                .overlay {
                    Image(systemName: "mappin")
                        .font(.system(size: 36, weight: .bold))
                        .foregroundStyle(Theme.Colors.primary)
                        .offset(y: -18)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .accessibilityLabel(Text("Map. Tap or move it to place the pin."))
        }
        .overlay(alignment: .bottomTrailing) {
            Button {
                Task { await useMyLocation() }
            } label: {
                Group {
                    if isLocating {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "location.fill")
                    }
                }
                .frame(width: Theme.minTapTarget, height: Theme.minTapTarget)
                .background(.regularMaterial, in: Circle())
            }
            .disabled(isLocating)
            .accessibilityLabel(Text("Use my location"))
            .padding(Theme.Spacing.small)
        }
        .frame(height: 300)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
    }

    private func movePin(to coordinate: CLLocationCoordinate2D, nearbyPlaces: Bool) {
        center = coordinate
        withAnimation { position = .region(MKCoordinateRegion(center: coordinate, span: span)) }
        startLookup(at: coordinate, nearbyPlaces: nearbyPlaces)
    }

    /// Looks up the place under the pin; a newer pin cancels the older lookup. After a tap, a
    /// park or stadium near the finger wins and the pin snaps onto it.
    private func startLookup(at coordinate: CLLocationCoordinate2D, nearbyPlaces: Bool) {
        lookup?.cancel()
        isLookingUp = true
        // About 30 points of the 300-point map around the finger.
        let radius = nearbyPlaces ? span.latitudeDelta * 111_000 / 10 : 0
        lookup = Task {
            let place = await PinPlaceLookup.place(at: coordinate, nearbyRadius: radius)
            guard !Task.isCancelled else { return }
            isLookingUp = false
            guard let place else { return }
            if let snap = place.coordinate {
                center = snap
                withAnimation { position = .region(MKCoordinateRegion(center: snap, span: span)) }
            }
            apply(place)
        }
    }

    private func apply(_ place: PinPlace) {
        if !nameEdited {
            let suggestion = place.name ?? ""
            suggestedName = suggestion
            name = suggestion
        }
        if !addressEdited, let suggestion = place.address {
            suggestedAddress = suggestion
            address = suggestion
        }
        looksPublic = place.looksPublic
    }

    private func useMyLocation() async {
        isLocating = true
        defer { isLocating = false }
        do {
            let coordinate = try await locator.currentLocation()
            locationNotice = nil
            movePin(to: coordinate, nearbyPlaces: false)
        } catch {
            locationNotice = (error as? LocationFailure) == .denied
                ? "Location is off for SportHop. Turn it on in Settings or place the pin by hand."
                : "Couldn't find your location. Place the pin by hand."
        }
    }
}

/// What the map knows about the spot under the pin.
struct PinPlace {
    var name: String?
    var address: String?
    /// A park, stadium or similar place was tapped; the host still confirms it's public.
    var looksPublic: Bool
    /// Where the tapped park or stadium is, when the pin should snap onto it.
    var coordinate: CLLocationCoordinate2D?
}

@MainActor
enum PinPlaceLookup {
    /// Places shown on the map and selectable with a tap.
    static let categories: [MKPointOfInterestCategory] = [.park, .stadium, .school, .university, .fitnessCenter]

    static func place(at coordinate: CLLocationCoordinate2D, nearbyRadius: CLLocationDistance) async -> PinPlace? {
        // Only parks, stadiums and the like are shown on the map, so a place found here looks public.
        if nearbyRadius > 0, let item = await nearestPlace(to: coordinate, radius: nearbyRadius) {
            let name = item.name
            let spot = item.placemark.coordinate
            var mark: CLPlacemark = item.placemark
            if mark.thoroughfare == nil, !Task.isCancelled, let geocoded = await reverseGeocode(spot) { mark = geocoded }
            return PinPlace(name: name, address: address(of: mark, placeName: name), looksPublic: true, coordinate: spot)
        }
        guard !Task.isCancelled, let mark = await reverseGeocode(coordinate) else { return nil }
        let name = mark.areasOfInterest?.first
        return PinPlace(name: name, address: address(of: mark, placeName: name), looksPublic: false)
    }

    /// Street and number; without a street, the spot's own label, else district and city.
    /// Never repeats the place name, which already has its own field.
    static func address(of mark: CLPlacemark, placeName: String?) -> String? {
        let street = [mark.thoroughfare, mark.subThoroughfare].compactMap { $0 }.joined(separator: " ")
        if !street.isEmpty { return street }
        if let label = mark.name, !label.isEmpty, label.localizedCaseInsensitiveCompare(placeName ?? "") != .orderedSame {
            return label
        }
        let area = [mark.subLocality, mark.locality].compactMap { $0 }.joined(separator: ", ")
        return area.isEmpty ? nil : area
    }

    private static func nearestPlace(to coordinate: CLLocationCoordinate2D, radius: CLLocationDistance) async -> MKMapItem? {
        let request = MKLocalPointsOfInterestRequest(center: coordinate, radius: max(radius, 25))
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: categories)
        guard let items = try? await MKLocalSearch(request: request).start().mapItems else { return nil }
        let tap = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return items.min {
            tap.distance(from: CLLocation(latitude: $0.placemark.coordinate.latitude, longitude: $0.placemark.coordinate.longitude))
                < tap.distance(from: CLLocation(latitude: $1.placemark.coordinate.latitude, longitude: $1.placemark.coordinate.longitude))
        }
    }

    private static func reverseGeocode(_ coordinate: CLLocationCoordinate2D) async -> CLPlacemark? {
        // cancelGeocode is safe from any thread; CLGeocoder just isn't marked Sendable.
        nonisolated(unsafe) let geocoder = CLGeocoder()
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return await withTaskCancellationHandler {
            try? await geocoder.reverseGeocodeLocation(location).first
        } onCancel: {
            geocoder.cancelGeocode()
        }
    }
}

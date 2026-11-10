import MapKit
import SwiftUI

/// Choose where the event happens: a listed venue, or a pin placed on the map with a name and
/// address. Only public places; placing a pin never reserves anything.
struct VenuePickerView: View {
    let city: City
    let current: VenueChoice?
    let onPick: (VenueChoice) -> Void

    @Environment(\.hostEventService) private var service
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var search = ""
    @State private var state: LoadState<[Venue]> = .loading

    var body: some View {
        List {
            Section {
                NavigationLink {
                    VenuePinView(city: city, current: pinValue) { choice in
                        onPick(choice)
                        dismiss()
                    }
                } label: {
                    Label("Place a pin on the map", systemImage: "mappin.and.ellipse")
                        .font(Theme.Fonts.headline)
                }
            }
            Section {
                switch state {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity)
                case .empty:
                    Text("No saved places yet. Place a pin to add one.")
                        .foregroundStyle(Theme.Colors.textMuted)
                case .failed(let message):
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        Text(message).foregroundStyle(Theme.Colors.textMuted)
                        Button("Try again") { Task { await load() } }
                    }
                case .loaded(let venues):
                    ForEach(venues) { venue in
                        Button {
                            onPick(.listed(id: venue.id, name: venue.name, address: venue.address, lat: venue.lat, lng: venue.lng))
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                                Text(verbatim: venue.name).font(Theme.Fonts.headline)
                                Text(verbatim: venue.address).font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textMuted)
                                if venue.source == "manual" {
                                    Text("Added by you").font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textMuted)
                                }
                            }
                        }
                        .foregroundStyle(Theme.Colors.textPrimary)
                    }
                }
            } header: {
                Text("Places in \(city.names.name(for: locale))")
            }
        }
        .searchable(text: $search, prompt: Text("Search places"))
        .navigationTitle("Place")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { dismiss() }
            }
        }
        .task(id: search) {
            // Waits for typing to pause before asking the server.
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled else { return }
            await load()
        }
    }

    private var pinValue: VenueChoice? {
        if case .pin = current { current } else { nil }
    }

    private func load() async {
        do {
            let venues = try await service.venues(cityID: city.id, search: search.trimmingCharacters(in: .whitespaces))
            state = venues.isEmpty ? .empty : .loaded(venues)
        } catch {
            state = .failed(message: "Couldn't load places.")
        }
    }
}

/// Move the map under the fixed pin, then name the place. The address is suggested from the
/// map and can be corrected. Coordinates describe the venue, never anyone's location.
private struct VenuePinView: View {
    let city: City
    let current: VenueChoice?
    let onDone: (VenueChoice) -> Void

    @State private var position: MapCameraPosition
    @State private var center: CLLocationCoordinate2D
    @State private var name: String
    @State private var address: String
    @State private var addressEdited = false
    /// Last address filled in from the map; anything else in the field was typed by the host.
    @State private var suggestedAddress: String?
    @State private var isPublicPlace = false

    private static let nameLimit = CharacterLimit(min: 1, max: 120)
    private static let addressLimit = CharacterLimit(min: 1, max: 300)

    init(city: City, current: VenueChoice?, onDone: @escaping (VenueChoice) -> Void) {
        self.city = city
        self.current = current
        self.onDone = onDone
        let start = current.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lng) }
            ?? CLLocationCoordinate2D(latitude: city.location.lat, longitude: city.location.lng)
        _position = State(initialValue: .region(MKCoordinateRegion(center: start, latitudinalMeters: 1500, longitudinalMeters: 1500)))
        _center = State(initialValue: start)
        _name = State(initialValue: current?.name ?? "")
        _address = State(initialValue: current?.address ?? "")
        _addressEdited = State(initialValue: current != nil)
        _isPublicPlace = State(initialValue: current != nil)
    }

    private var canSave: Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedAddress = address.trimmingCharacters(in: .whitespaces)
        return Self.nameLimit.isValid(trimmedName) && Self.addressLimit.isValid(trimmedAddress) && isPublicPlace
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                Map(position: $position)
                    .mapStyle(.standard(pointsOfInterest: .including([.park, .stadium, .school, .university, .fitnessCenter])))
                    .onMapCameraChange(frequency: .onEnd) { context in
                        center = context.region.center
                    }
                    .overlay {
                        Image(systemName: "mappin")
                            .font(.system(size: 36, weight: .bold))
                            .foregroundStyle(Theme.Colors.primary)
                            .offset(y: -18)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .frame(height: 300)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
                    .accessibilityLabel(Text("Map. Move it so the pin is on the place."))

                Text("Move the map so the pin is on the place.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)

                FormField(label: "Place name", text: $name, limit: Self.nameLimit)
                FormField(label: "Address", text: $address, limit: Self.addressLimit)
                    .onChange(of: address) { _, new in addressEdited = new != suggestedAddress }

                Toggle("This is a public place, like a park, pitch or sports center", isOn: $isPublicPlace)
                    .font(Theme.Fonts.headline)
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
        .task(id: "\(center.latitude),\(center.longitude)") {
            await suggestAddress()
        }
    }

    /// Suggests the street address under the pin until the host types their own.
    private func suggestAddress() async {
        guard !addressEdited else { return }
        let location = CLLocation(latitude: center.latitude, longitude: center.longitude)
        guard let mark = try? await CLGeocoder().reverseGeocodeLocation(location).first else { return }
        let street = [mark.thoroughfare, mark.subThoroughfare].compactMap { $0 }.joined(separator: " ")
        let suggestion = street.isEmpty ? (mark.name ?? "") : street
        guard !Task.isCancelled, !suggestion.isEmpty else { return }
        suggestedAddress = suggestion
        address = suggestion
    }
}

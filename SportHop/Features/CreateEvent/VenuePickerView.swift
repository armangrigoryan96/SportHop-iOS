import CoreLocation
import SwiftUI

/// Choose where the event happens: a listed venue, or a pin placed on the map with a name and
/// address. Only public places; placing a pin never reserves anything.
struct VenuePickerView: View {
    /// Saved places are listed for this city (the event's, else the home city); a pin may go
    /// anywhere near an open city.
    let city: City
    let cities: [City]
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
                    VenuePinView(cities: cities, start: CLLocationCoordinate2D(latitude: city.location.lat, longitude: city.location.lng),
                                 current: pinValue) { choice in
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

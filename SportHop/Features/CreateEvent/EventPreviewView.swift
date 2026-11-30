import MapKit
import SwiftUI

/// What players will see, then an explicit confirmation before the event goes public.
struct EventPreviewView: View {
    let event: HostEvent
    let cityName: String?
    /// Publishes; returns a message to show if it failed.
    let publish: () async -> LocalizedStringKey?

    @Environment(ConfigStore.self) private var configStore
    @Environment(\.locale) private var locale
    @State private var isConfirming = false
    @State private var isPublishing = false
    @State private var message: LocalizedStringKey?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                Text("This is how players will see your event.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)

                SportArtwork(sportID: event.sportID ?? "")

                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    Text(verbatim: event.title ?? "").font(Theme.Fonts.title)
                    FlowLayout(spacing: Theme.Spacing.small) {
                        TagLabel(verbatim: sportName)
                        if event.beginnerFriendly { TagLabel(title: "Beginner-friendly") }
                    }
                    if let start = event.startAt, let end = event.endAt {
                        EventTimeLabel(start: start, end: end, eventTimeZone: event.eventTimeZone)
                    }
                }

                if let venue = event.venue {
                    VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                        Text(verbatim: venue.name).font(Theme.Fonts.headline)
                        Text(verbatim: [venue.address, cityName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                        Map(initialPosition: .region(MKCoordinateRegion(
                            center: CLLocationCoordinate2D(latitude: venue.lat, longitude: venue.lng),
                            latitudinalMeters: 800, longitudinalMeters: 800))) {
                            Marker(venue.name, coordinate: CLLocationCoordinate2D(latitude: venue.lat, longitude: venue.lng))
                        }
                        .frame(height: 160)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
                        .allowsHitTesting(false)
                    }
                }

                facts

                block("About", text: event.description)
                block("Equipment", text: event.equipmentNotes)
                block("Cancellation terms", text: event.cancellationNote)

                if !event.paymentInstructions.isEmpty || event.externalGroupURL != nil {
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        Label("Only accepted players see", systemImage: "lock")
                            .font(Theme.Fonts.headline)
                        if !event.paymentInstructions.isEmpty {
                            Text(verbatim: event.paymentInstructions).font(Theme.Fonts.body)
                        }
                        if let link = event.externalGroupURL {
                            Text(verbatim: link).font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textMuted)
                        }
                    }
                    .card()
                }

                if let message {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.error)
                }

                Button {
                    isConfirming = true
                } label: {
                    if isPublishing { ProgressView().tint(Theme.Colors.onPrimary) } else { Text("Publish") }
                }
                .buttonStyle(.primary)
                .frame(maxWidth: .infinity)
                .disabled(isPublishing)
            }
            .padding(Theme.Spacing.large)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle("Preview")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Publish this event?", isPresented: $isConfirming, titleVisibility: .visible) {
            Button("Publish") { Task { await confirm() } }
        } message: {
            // swiftlint:disable:next line_length
            Text("It will appear in Discover and people can ask to join. You can still edit it, but once someone is accepted the time, place and price are fixed.")
        }
    }

    private var sportName: String {
        configStore.config?.sports.first { $0.id == event.sportID }?.names.name(for: locale) ?? event.sportID ?? ""
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Label {
                PriceLabel(money: Money(minorUnits: event.priceMinor, currencyCode: event.currency ?? ""))
            } icon: { Image(systemName: "creditcard") }
            // The price line already says "Free".
            if let paymentText {
                Label(paymentText, systemImage: "banknote")
            }
            Label(bookingText, systemImage: "calendar.badge.checkmark")
            if event.hostPlays ?? true {
                Label("Up to \(event.capacity) players, including the host", systemImage: "person.3")
            } else {
                Label("Up to \(event.capacity) players; the host doesn't play", systemImage: "person.3")
            }
            if event.waitlistEnabled {
                Label("Waitlist when full", systemImage: "list.number")
            }
            if event.autoAccept ?? false {
                Label("Players join right away", systemImage: "bolt")
            } else {
                Label("You accept each request", systemImage: "person.badge.clock")
            }
            if !event.eventLanguages.isEmpty {
                Label {
                    Text(verbatim: event.eventLanguages.map { SpokenLanguages.name($0, locale: locale) }.joined(separator: ", "))
                } icon: { Image(systemName: "globe") }
            }
        }
        .font(Theme.Fonts.body)
        .card()
    }

    private var paymentText: LocalizedStringKey? {
        switch event.paymentMode {
        case .free: nil
        case .payAtVenue: "Pay at the venue"
        case .payOrganizer: "Pay the organizer"
        }
    }

    private var bookingText: LocalizedStringKey {
        switch event.bookingStatus {
        case .notNeeded: "No booking needed"
        case .notYetReserved: "Court not booked yet"
        case .hostReserved: "Host has booked the court"
        }
    }

    @ViewBuilder
    private func block(_ title: LocalizedStringKey, text: String?) -> some View {
        if let text, !text.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Text(title).font(Theme.Fonts.headline)
                Text(verbatim: text).font(Theme.Fonts.body)
            }
        }
    }

    private func confirm() async {
        isPublishing = true
        message = await publish()
        isPublishing = false
    }
}

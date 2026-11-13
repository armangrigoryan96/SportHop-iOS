import SwiftUI

/// Toolbar city switcher ("📍 Tbilisi ⌄"). The choice is remembered.
struct CityMenu: View {
    let cities: [City]
    let selectedID: String
    let onSelect: (String) -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        Menu {
            ForEach(cities) { city in
                Button {
                    onSelect(city.id)
                } label: {
                    if city.id == selectedID {
                        Label(city.names.name(for: locale), systemImage: "checkmark")
                    } else {
                        Text(verbatim: city.names.name(for: locale))
                    }
                }
            }
        } label: {
            // "📍 Tbilisi ⌄" capsule from the Discover reference.
            HStack(spacing: Theme.Spacing.small) {
                Image(systemName: "mappin.and.ellipse")
                Text(verbatim: cities.first { $0.id == selectedID }?.names.name(for: locale) ?? "")
                Image(systemName: "chevron.down")
                    .font(Theme.Fonts.caption.weight(.semibold))
            }
            .font(Theme.Fonts.headline)
            .foregroundStyle(Theme.Colors.textPrimary)
            .padding(.horizontal, Theme.Spacing.medium)
            .frame(minHeight: Theme.minTapTarget)
            .background(Theme.Colors.secondary, in: Capsule())
        }
        .accessibilityLabel(Text("City"))
        .accessibilityValue(Text(verbatim: cities.first { $0.id == selectedID }?.names.name(for: locale) ?? ""))
    }
}

struct NoResultsView: View {
    let hasFilters: Bool
    let clear: () -> Void
    let create: () -> Void

    var body: some View {
        VStack(spacing: Theme.Spacing.small) {
            EmptyStateView(
                systemImage: "sportscourt",
                title: "No games match your filters",
                message: "Try more dates or other sports, or create your own event.",
                actionTitle: "Create event",
                action: create
            )
            if hasFilters {
                Button("Clear filters", action: clear)
                    .buttonStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Loading failed: keep what's on screen and offer a retry. Never shows made-up events.
struct RetryBanner: View {
    let retry: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.medium) {
            Label("Couldn't load games.", systemImage: "exclamationmark.triangle")
                .font(Theme.Fonts.body)
                .foregroundStyle(Theme.Colors.textPrimary)
            Spacer(minLength: 0)
            Button("Try again", action: retry)
                .buttonStyle(.secondary)
                .fixedSize()
        }
        .card()
    }
}

extension EventCardModel {
    /// Shape for the loading skeleton (always redacted, never shown as text).
    static let placeholder = EventCardModel(
        title: "Loading game title", sportName: "Sport", start: .now, end: .now, timeZone: .current,
        area: "Venue name", isBeginnerFriendly: false, price: Money(minorUnits: 0, currencyCode: "GEL"),
        showsMembers: false, avatars: [], participantCount: 0, spotsLeft: 0
    )
}

/// Why the distance filter fell back to the city, and the active map area or distance (tap to clear).
struct AreaNotices: View {
    let model: DiscoverModel

    var body: some View {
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
}

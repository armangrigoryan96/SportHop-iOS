import SwiftUI

/// City switcher over the map ("📍 Tbilisi ⌄"). The choice is remembered.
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
            .floatingCapsule()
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
                .foregroundStyle(Theme.Colors.textPrimary)
                .padding(.horizontal, Theme.Spacing.medium)
                .padding(.vertical, Theme.Spacing.small)
                .floatingCapsule(RoundedRectangle(cornerRadius: Theme.Radius.control))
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
            .floatingCapsule()
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Shows the whole city again"))
    }
}

extension View {
    /// White background with a soft shadow, for controls lying on the map.
    func floatingCapsule<S: Shape>(_ shape: S = Capsule()) -> some View {
        background(Theme.Colors.background, in: shape)
            .shadow(color: Theme.floatingShadow, radius: 6, y: 2)
    }
}

/// Round button over the map. The prominent one is the blue "+".
struct FloatingCircleButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    var isProminent = false
    let action: () -> Void

    var body: some View {
        let size: CGFloat = isProminent ? 60 : 48
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: isProminent ? 24 : 18, weight: .semibold))
                .foregroundStyle(isProminent ? Theme.Colors.onPrimary : Theme.Colors.primary)
                .frame(width: size, height: size)
                .background(isProminent ? Theme.Colors.primary : Theme.Colors.background, in: Circle())
                .shadow(color: Theme.floatingShadow, radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
    }
}

/// "Who's in town" with the first few faces; opens the People list.
struct PeoplePill: View {
    let people: [PersonSummary]
    var showsFaces = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.small) {
                if showsFaces && !people.isEmpty {
                    HStack(spacing: -10) {
                        ForEach(people.prefix(3)) { person in
                            MemberAvatar(photoID: person.photoID, name: person.firstName, size: 28)
                        }
                    }
                } else {
                    Image(systemName: "person.2")
                        .foregroundStyle(Theme.Colors.primary)
                }
                Text("Who's in town")
                Image(systemName: "chevron.right")
                    .font(Theme.Fonts.caption.weight(.semibold))
                    .foregroundStyle(Theme.Colors.textMuted)
            }
            .font(Theme.Fonts.headline)
            .foregroundStyle(Theme.Colors.textPrimary)
            .padding(.horizontal, Theme.Spacing.medium)
            .frame(minHeight: Theme.minTapTarget)
            .floatingCapsule()
        }
        .buttonStyle(.plain)
    }
}

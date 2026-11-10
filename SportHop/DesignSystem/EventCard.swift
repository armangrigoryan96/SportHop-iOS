import SwiftUI

/// Data the event preview card needs, mapped from `EventSummary`.
struct EventCardModel {
    let title: String
    let sportName: String
    let start: Date
    let end: Date
    let timeZone: TimeZone
    let area: String
    let isBeginnerFriendly: Bool
    let price: Money
    /// Signed-in members see who's going; guests see a count only.
    let showsMembers: Bool
    /// Accepted members with an approved photo; empty for guests.
    let avatars: [AvatarItem]
    let participantCount: Int
    let spotsLeft: Int
}

/// "Nearby games" preview card from the Discover reference design.
struct EventCard: View {
    let model: EventCardModel
    let onView: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small + Theme.Spacing.tiny) {
            Text(model.title)
                .font(Theme.Fonts.title)
                .foregroundStyle(Theme.Colors.textPrimary)

            EventTimeLabel(start: model.start, end: model.end, eventTimeZone: model.timeZone)

            Text(model.area)
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)

            FlowLayout(spacing: Theme.Spacing.small) {
                TagLabel(verbatim: model.sportName)
                if model.isBeginnerFriendly {
                    TagLabel(title: "Beginner-friendly")
                }
                if let price = PriceFormatter.string(for: model.price, locale: locale) {
                    TagLabel(verbatim: price)
                } else {
                    TagLabel(title: "Free")
                }
            }

            // Side by side when it fits; stacked for long translations or large text.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Spacing.medium) {
                    occupancy
                    Spacer(minLength: 0)
                    viewButton
                }
                VStack(alignment: .leading, spacing: Theme.Spacing.small + Theme.Spacing.tiny) {
                    occupancy
                    viewButton
                }
            }
        }
        .card()
    }

    private var occupancy: some View {
        HStack(spacing: Theme.Spacing.small + Theme.Spacing.tiny) {
            if model.showsMembers && !model.avatars.isEmpty {
                AvatarStack(avatars: model.avatars, size: 40)
            }
            VStack(alignment: .leading, spacing: 0) {
                if !model.showsMembers {
                    Text("\(model.participantCount) going")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                Group {
                    if model.spotsLeft > 0 {
                        Text("\(model.spotsLeft) spots left")
                    } else {
                        Text("Full")
                    }
                }
                .font(Theme.Fonts.body)
                .foregroundStyle(Theme.Colors.textPrimary)
            }
            .fixedSize()
        }
    }

    private var viewButton: some View {
        Button("View event", action: onView)
            .buttonStyle(.primary)
            .fixedSize()
    }
}

#if DEBUG
#Preview {
    ScrollView {
        EventCard(model: .preview, onView: {})
            .padding()
    }
    .background(Theme.Colors.background)
}

extension EventCardModel {
    /// Illustrative sample for previews only — never seeded as a real event.
    static let preview = EventCardModel(
        title: "Casual tennis & new friends",
        sportName: "Tennis",
        start: Date().addingTimeInterval(3 * 86_400),
        end: Date().addingTimeInterval(3 * 86_400 + 5_400),
        timeZone: TimeZone(identifier: "Asia/Tbilisi")!,
        area: "Vake",
        isBeginnerFriendly: true,
        price: Money(minorUnits: 2_000, currencyCode: "GEL"),
        showsMembers: true,
        avatars: [AvatarItem(id: "1", initials: "N"), AvatarItem(id: "2", initials: "D")],
        participantCount: 2,
        spotsLeft: 2
    )
}
#endif

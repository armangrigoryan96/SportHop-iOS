import SwiftUI

/// Who plays where (ticket 22): every place of the event drawn on a court or a pitch, players in
/// join order, free places as "+". Racket sports get two sides with a net, team sports two halves,
/// anything else a plain grid. Players don't pick a place; "+" just joins.
struct ParticipantsCourt: View {
    let event: EventDetail
    /// Joining from a free place; nil when the viewer can't join now (host, member, full).
    let onJoin: (() -> Void)?
    @Environment(AuthSession.self) fileprivate var session

    private enum Shape {
        /// Two sides with a net; positions are labeled left/right when two play per side.
        case court
        /// Two halves, one team each.
        case teams
        case grid
    }

    private enum Place: Identifiable {
        case player(EventDetail.Member)
        /// Taken, but the viewer can't see who (guests).
        case hidden(Int)
        case free(Int)

        var id: String {
            switch self {
            case .player(let member): member.userID
            case .hidden(let index): "hidden-\(index)"
            case .free(let index): "free-\(index)"
            }
        }
    }

    /// After the end (or a cancellation) only who was there matters: no free places, no court.
    private var finished: Bool {
        event.viewer.action == .ended || event.status == .cancelled
    }

    private var shape: Shape {
        if finished { return .grid }
        return switch event.sportID {
        case "tennis", "padel", "badminton", "table_tennis": event.capacity <= 4 ? .court : .grid
        case "football", "basketball", "volleyball": .teams
        default: .grid
        }
    }

    /// Players first (host first, then by join time, as the server sends them), then free places.
    /// A host who doesn't play has no place.
    private var places: [Place] {
        let taken: [Place] = if let roster = event.roster {
            roster.filter { !$0.isHost || event.hostPlays != false }.map(Place.player)
        } else {
            (0..<event.participantCount).map(Place.hidden)
        }
        let free = finished ? [] : (0..<max(event.capacity - taken.count, 0)).map(Place.free)
        return taken + free
    }

    var body: some View {
        let all = places
        Group {
            switch shape {
            case .grid:
                rows(all, columns: 4)
                    .padding(Theme.Spacing.medium)
            case .court, .teams:
                let half = (all.count + 1) / 2
                VStack(spacing: 0) {
                    side(Array(all.prefix(half)), top: true)
                    Rectangle()
                        .fill(Theme.Colors.primary)
                        .frame(height: 2)
                        .accessibilityHidden(true)
                    side(Array(all.dropFirst(half)), top: false)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.Colors.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(Theme.Colors.secondary, lineWidth: 1))
    }

    private func side(_ places: [Place], top: Bool) -> some View {
        VStack(spacing: Theme.Spacing.tiny) {
            // Doubles: right/left as players stand facing the net, so the sides mirror each other.
            if shape == .court, places.count == 2, top { positions(["R", "L"]) }
            rows(places, columns: shape == .court ? 2 : 3)
            if shape == .court, places.count == 2, !top { positions(["L", "R"]) }
        }
        .padding(Theme.Spacing.medium)
    }

    private func positions(_ labels: [String]) -> some View {
        HStack(spacing: 0) {
            ForEach(labels, id: \.self) { label in
                Text(verbatim: label)
                    .font(Theme.Fonts.caption.weight(.semibold))
                    .foregroundStyle(Theme.Colors.primary)
                    .frame(maxWidth: .infinity)
            }
        }
        .accessibilityHidden(true)
    }

    private func rows(_ places: [Place], columns: Int) -> some View {
        let grid = Array(repeating: GridItem(.flexible(), spacing: Theme.Spacing.small, alignment: .top), count: columns)
        return LazyVGrid(columns: grid, spacing: Theme.Spacing.medium) {
            ForEach(places) { place in
                cell(place)
            }
        }
    }

    @ViewBuilder
    private func cell(_ place: Place) -> some View {
        switch place {
        case .player(let member):
            NavigationLink { MemberProfileView(userID: member.userID, privateChat: chatLink(member.userID)) } label: {
                VStack(spacing: Theme.Spacing.tiny) {
                    MemberAvatar(photoID: member.photoID, name: member.displayName, size: 52)
                        .overlay(alignment: .topTrailing) { levelBadge(member.level) }
                    Text(verbatim: Self.shortName(member.displayName))
                        .font(Theme.Fonts.caption.weight(.semibold))
                        .foregroundStyle(Theme.Colors.textPrimary)
                        .lineLimit(1)
                    if member.isHost {
                        Text("Host")
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
        case .hidden:
            VStack(spacing: Theme.Spacing.tiny) {
                Image(systemName: "person.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Theme.Colors.textMuted)
                    .frame(width: 52, height: 52)
                    .background(Theme.Colors.secondary, in: Circle())
                Text("Taken")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
            }
            .frame(maxWidth: .infinity)
        case .free:
            Button { onJoin?() } label: {
                VStack(spacing: Theme.Spacing.tiny) {
                    Image(systemName: "plus")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(onJoin == nil ? Theme.Colors.textMuted : Theme.Colors.primary)
                        .frame(width: 52, height: 52)
                        .overlay(Circle().strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
                        .foregroundStyle(Theme.Colors.textMuted)
                    Text("Free spot")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .disabled(onJoin == nil)
            .accessibilityLabel(Text(onJoin == nil ? "Free place" : "Free place, join"))
        }
    }

    @ViewBuilder
    private func levelBadge(_ level: String?) -> some View {
        if let text = Self.levelText(level) {
            Text(text)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Theme.Colors.onPrimary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Theme.Colors.primary, in: Capsule())
                .offset(x: 8, y: -4)
        }
    }

    static func levelText(_ level: String?) -> LocalizedStringKey? {
        switch level {
        case "beginner": "Beg"
        case "intermediate": "Int"
        case "advanced": "Adv"
        default: nil
        }
    }

    /// "Sergei Lebedev" → "Sergei L", as in the reference design. A last part that isn't a name
    /// ("Ani (demo)") is kept whole rather than cut to "Ani (".
    static func shortName(_ name: String) -> String {
        let parts = name.split(separator: " ")
        guard parts.count > 1, let initial = parts.last?.first, initial.isLetter else { return name }
        return "\(parts[0]) \(initial)"
    }
}

extension ParticipantsCourt {
    /// Host ↔ player private chat from the profile (ticket 24).
    fileprivate func chatLink(_ userID: String) -> PrivateChatLink? {
        event.privateChat(with: userID, myID: session.userID)
    }
}

import SwiftUI

struct AvatarItem: Identifiable {
    let id: String
    let initials: String
    var image: Image?
}

/// Overlapping member photos, optionally followed by empty circles for open places.
/// Decorative: the parent provides the accessible text ("2 going · 2 spots left").
struct AvatarStack: View {
    let avatars: [AvatarItem]
    var emptySlots = 0
    var size: CGFloat = 48

    private var overlap: CGFloat { size * 0.25 }

    var body: some View {
        HStack(spacing: -overlap) {
            ForEach(avatars) { avatar in
                avatarView(avatar)
            }
            ForEach(0..<max(emptySlots, 0), id: \.self) { _ in
                Circle()
                    .strokeBorder(Theme.Colors.border, lineWidth: 1.5)
                    .background(Circle().fill(Theme.Colors.background))
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }

    private func avatarView(_ avatar: AvatarItem) -> some View {
        Group {
            if let image = avatar.image {
                image.resizable().scaledToFill()
            } else if avatar.initials.isEmpty {
                Image(systemName: "person.fill")
                    .font(.system(size: size * 0.45))
                    .foregroundStyle(Theme.Colors.primary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.Colors.secondary)
            } else {
                Text(avatar.initials)
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(Theme.Colors.primary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.Colors.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Theme.Colors.background, lineWidth: 2))
    }
}

#Preview {
    VStack(spacing: Theme.Spacing.medium) {
        AvatarStack(avatars: [
            AvatarItem(id: "1", initials: "N"),
            AvatarItem(id: "2", initials: "D")
        ])
        AvatarStack(
            avatars: [AvatarItem(id: "1", initials: "N"), AvatarItem(id: "2", initials: "D")],
            emptySlots: 2
        )
    }
    .padding()
    .background(Theme.Colors.background)
}

import SwiftUI

/// Selectable sport filter chip ("All", "Football", "Tennis", ...).
struct SportChip: View {
    private let title: Text
    let isSelected: Bool
    let action: () -> Void
    private var isFloating = false

    /// UI string from the string catalog, e.g. "All".
    init(title: LocalizedStringKey, isSelected: Bool, action: @escaping () -> Void) {
        self.title = Text(title)
        self.isSelected = isSelected
        self.action = action
    }

    /// Already-localized name from the server (sports' localized display names).
    init(verbatim title: String, isSelected: Bool, action: @escaping () -> Void) {
        self.title = Text(verbatim: title)
        self.isSelected = isSelected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            title
                .font(Theme.Fonts.headline)
                .foregroundStyle(isSelected ? Theme.Colors.onPrimary : Theme.Colors.textPrimary)
                .padding(.horizontal, Theme.Spacing.medium + Theme.Spacing.tiny)
                .frame(minHeight: Theme.minTapTarget)
                .background(isSelected ? Theme.Colors.primary : unselectedFill, in: Capsule())
                .overlay(Capsule().strokeBorder(isSelected || isFloating ? .clear : Theme.Colors.border))
                .shadow(color: isFloating ? Theme.floatingShadow : .clear, radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var unselectedFill: Color { isFloating ? Theme.Colors.background : Theme.Colors.secondary }

    /// White with a soft shadow, for chips lying on the map.
    func floating() -> SportChip {
        var chip = self
        chip.isFloating = true
        return chip
    }
}

/// Non-interactive label, e.g. "Beginner-friendly".
struct TagLabel: View {
    private let title: Text
    private let systemImage: String?

    init(title: LocalizedStringKey, systemImage: String? = nil) {
        self.title = Text(title)
        self.systemImage = systemImage
    }

    /// Already-localized text, e.g. a sport name from the server.
    init(verbatim title: String, systemImage: String? = nil) {
        self.title = Text(verbatim: title)
        self.systemImage = systemImage
    }

    var body: some View {
        Group {
            if let systemImage {
                Label { title } icon: { Image(systemName: systemImage) }
            } else {
                title
            }
        }
        .font(Theme.Fonts.caption.weight(.medium))
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(.horizontal, Theme.Spacing.medium)
        .padding(.vertical, Theme.Spacing.tiny + 2)
        .background(Theme.Colors.secondary, in: Capsule())
    }
}

#Preview {
    VStack(alignment: .leading, spacing: Theme.Spacing.medium) {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.small) {
                SportChip(title: "All", isSelected: true) {}
                SportChip(title: "Football", isSelected: false) {}
                SportChip(title: "Tennis", isSelected: false) {}
                SportChip(title: "Basketball", isSelected: false) {}
            }
        }
        TagLabel(title: "Beginner-friendly")
    }
    .padding()
    .background(Theme.Colors.background)
}

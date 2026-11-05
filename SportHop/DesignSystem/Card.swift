import SwiftUI

/// Rounded container with a hairline border. Height always follows content,
/// so longer translated text is never truncated.
struct CardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(Theme.Spacing.medium + Theme.Spacing.tiny)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .fill(Theme.Colors.background)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(Theme.Colors.border)
            )
    }
}

extension View {
    func card() -> some View {
        modifier(CardModifier())
    }
}

#Preview {
    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
        Text("Casual tennis & new friends").font(Theme.Fonts.title)
        Text("Sunday, 16:00 · Vake").foregroundStyle(Theme.Colors.textMuted)
    }
    .card()
    .padding()
    .background(Theme.Colors.background)
}

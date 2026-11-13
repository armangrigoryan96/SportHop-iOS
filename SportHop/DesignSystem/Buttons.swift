import SwiftUI

/// Filled primary-blue capsule, e.g. "Request to join", "View event".
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Fonts.headline)
            .foregroundStyle(Theme.Colors.onPrimary)
            .padding(.horizontal, Theme.Spacing.large)
            .padding(.vertical, Theme.Spacing.small + Theme.Spacing.tiny)
            .frame(minHeight: Theme.minTapTarget)
            .background(Theme.Colors.primary, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.4)
    }
}

/// Light-blue capsule with primary-blue text, for less prominent actions.
struct SecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Fonts.headline)
            .foregroundStyle(Theme.Colors.primary)
            .padding(.horizontal, Theme.Spacing.large)
            .padding(.vertical, Theme.Spacing.small + Theme.Spacing.tiny)
            .frame(minHeight: Theme.minTapTarget)
            .background(Theme.Colors.secondary, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.4)
    }
}

/// Round icon button, e.g. the "+" create action and back/share buttons.
struct CircleIconButtonStyle: ButtonStyle {
    var filled = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title3.weight(.semibold))
            .foregroundStyle(filled ? Theme.Colors.onPrimary : Theme.Colors.primary)
            .frame(width: Theme.minTapTarget + Theme.Spacing.small, height: Theme.minTapTarget + Theme.Spacing.small)
            .background(filled ? Theme.Colors.primary : Theme.Colors.secondary, in: Circle())
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    static var primary: PrimaryButtonStyle { PrimaryButtonStyle() }
}

extension ButtonStyle where Self == SecondaryButtonStyle {
    static var secondary: SecondaryButtonStyle { SecondaryButtonStyle() }
}

extension ButtonStyle where Self == CircleIconButtonStyle {
    static var circleIcon: CircleIconButtonStyle { CircleIconButtonStyle() }
    static var circleIconSubtle: CircleIconButtonStyle { CircleIconButtonStyle(filled: false) }
}

#Preview {
    VStack(spacing: Theme.Spacing.medium) {
        Button("Request to join") {}.buttonStyle(.primary)
        Button("Request to join") {}.buttonStyle(.primary).disabled(true)
        Button("Withdraw") {}.buttonStyle(.secondary)
        HStack {
            Button { } label: { Image(systemName: "plus") }.buttonStyle(.circleIcon)
            Button { } label: { Image(systemName: "arrow.left") }.buttonStyle(.circleIconSubtle)
        }
    }
    .padding()
    .background(Theme.Colors.background)
}

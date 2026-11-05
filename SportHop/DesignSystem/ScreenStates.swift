import SwiftUI

/// Common state of a screen that loads data from the server.
enum LoadState<Value> {
    case loading
    case loaded(Value)
    case empty
    case failed(message: LocalizedStringKey)
}

/// Switches between skeleton, empty, error and content views for a `LoadState`.
struct LoadStateView<Value, Content: View, Skeleton: View, Empty: View>: View {
    let state: LoadState<Value>
    let retry: () -> Void
    @ViewBuilder let skeleton: () -> Skeleton
    @ViewBuilder let empty: () -> Empty
    @ViewBuilder let content: (Value) -> Content

    var body: some View {
        switch state {
        case .loading:
            skeleton()
                .redacted(reason: .placeholder)
                .accessibilityLabel(Text("Loading"))
        case .loaded(let value):
            content(value)
        case .empty:
            empty()
        case .failed(let message):
            ErrorStateView(message: message, retry: retry)
        }
    }
}

/// Centers content vertically when it fits and scrolls when it doesn't
/// (large accessibility text on small phones).
struct CenteredScrollView<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                content()
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// Explains why a list is empty and offers the next step.
struct EmptyStateView: View {
    let systemImage: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    var actionTitle: LocalizedStringKey?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: Theme.Spacing.medium) {
            Image(systemName: systemImage)
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(Theme.Colors.primary)
                .accessibilityHidden(true)
            Text(title)
                .font(Theme.Fonts.title)
                .foregroundStyle(Theme.Colors.textPrimary)
            Text(message)
                .font(Theme.Fonts.body)
                .foregroundStyle(Theme.Colors.textMuted)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.primary)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(Theme.Spacing.large)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// Failure with a retry action. Never shows raw technical errors.
struct ErrorStateView: View {
    let message: LocalizedStringKey
    let retry: () -> Void

    var body: some View {
        VStack(spacing: Theme.Spacing.medium) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 44))
                .foregroundStyle(Theme.Colors.primary)
                .accessibilityHidden(true)
            Text("Something went wrong")
                .font(Theme.Fonts.title)
                .foregroundStyle(Theme.Colors.textPrimary)
            Text(message)
                .font(Theme.Fonts.body)
                .foregroundStyle(Theme.Colors.textMuted)
            Button("Try again", action: retry)
                .buttonStyle(.primary)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(Theme.Spacing.large)
        .frame(maxWidth: .infinity)
    }
}

/// Banner shown at the top of the app while offline. Uses icon + text, not color alone.
struct OfflineBanner: View {
    var body: some View {
        Label("You're offline. Showing saved information.", systemImage: "wifi.slash")
            .font(Theme.Fonts.caption.weight(.medium))
            .foregroundStyle(Theme.Colors.onPrimary)
            .padding(.horizontal, Theme.Spacing.medium)
            .padding(.vertical, Theme.Spacing.small)
            .frame(maxWidth: .infinity)
            .background(Theme.Colors.textPrimary)
            .accessibilityAddTraits(.isStaticText)
    }
}

#Preview("Empty") {
    EmptyStateView(
        systemImage: "calendar",
        title: "No events yet",
        message: "Find a game nearby or host your own.",
        actionTitle: "Discover events",
        action: {}
    )
    .background(Theme.Colors.background)
}

#Preview("Error") {
    ErrorStateView(message: "Check your connection and try again.", retry: {})
        .background(Theme.Colors.background)
}

#Preview("Offline") {
    OfflineBanner()
}

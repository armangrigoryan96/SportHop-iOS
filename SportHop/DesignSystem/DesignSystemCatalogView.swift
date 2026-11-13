#if DEBUG
import SwiftUI

/// Debug-only gallery of design system components (Profile → Design system).
struct DesignSystemCatalogView: View {
    @State private var selectedSport = "All"
    @State private var displayName = ""
    @State private var about = ""
    @State private var isLoading = true
    private let sports = ["All", "Football", "Tennis", "Basketball", "Volleyball"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                Text("Find your next game")
                    .font(Theme.Fonts.display)
                    .foregroundStyle(Theme.Colors.textPrimary)

                section("Colors") {
                    FlowLayout(spacing: Theme.Spacing.small) {
                        swatch(Theme.Colors.background)
                        swatch(Theme.Colors.surface)
                        swatch(Theme.Colors.primary)
                        swatch(Theme.Colors.secondary)
                        swatch(Theme.Colors.textPrimary)
                        swatch(Theme.Colors.textMuted)
                        swatch(Theme.Colors.error)
                        swatch(Theme.Colors.success)
                    }
                }

                section("Buttons") {
                    Button("Request to join") {}.buttonStyle(.primary)
                    Button("Withdraw request") {}.buttonStyle(.secondary)
                    Button("Disabled") {}.buttonStyle(.primary).disabled(true)
                    HStack {
                        Button { } label: { Image(systemName: "plus") }
                            .buttonStyle(.circleIcon)
                            .accessibilityLabel("Create event")
                        Button { } label: { Image(systemName: "square.and.arrow.up") }
                            .buttonStyle(.circleIconSubtle)
                            .accessibilityLabel("Share")
                    }
                }

                section("Sport chips & tags") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Theme.Spacing.small) {
                            ForEach(sports, id: \.self) { sport in
                                SportChip(title: LocalizedStringKey(sport), isSelected: sport == selectedSport) {
                                    selectedSport = sport
                                }
                            }
                        }
                    }
                    TagLabel(title: "Beginner-friendly")
                }

                section("Avatar stack") {
                    AvatarStack(
                        avatars: [AvatarItem(id: "1", initials: "N"), AvatarItem(id: "2", initials: "D")],
                        emptySlots: 2
                    )
                }

                section("Price") {
                    PriceLabel(money: Money(minorUnits: 2_000, currencyCode: "GEL"))
                    PriceLabel(money: Money(minorUnits: 300_000, currencyCode: "AMD"))
                    PriceLabel(money: Money(minorUnits: 0, currencyCode: "RUB"))
                }

                section("Event card") {
                    EventCard(model: .preview, onView: {})
                }

                section("Loading skeleton") {
                    Toggle("Loading", isOn: $isLoading)
                    LoadStateView(
                        state: isLoading ? .loading : .loaded(EventCardModel.preview),
                        retry: {},
                        skeleton: { EventCard(model: .preview, onView: {}) },
                        empty: { EmptyView() },
                        content: { EventCard(model: $0, onView: {}) }
                    )
                }

                section("Empty state") {
                    EmptyStateView(
                        systemImage: "sportscourt",
                        title: "No games match your filters",
                        message: "Try wider dates or other sports, or create an event.",
                        actionTitle: "Create event",
                        action: {}
                    )
                    .card()
                }

                section("Error state") {
                    ErrorStateView(message: "Check your connection and try again.", retry: {})
                        .card()
                }

                section("Offline banner") {
                    OfflineBanner()
                }

                section("Form fields") {
                    FormField(label: "Display name", text: $displayName,
                              limit: CharacterLimit(min: 2, max: 40),
                              error: displayName.count == 1 ? "Use 2–40 characters" : nil)
                    FormField(label: "About me", text: $about,
                              limit: CharacterLimit(min: 0, max: 500), multiline: true)
                }
            }
            .padding(Theme.Spacing.medium)
        }
        .background(Theme.Colors.background)
        .navigationTitle("Design system")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small + Theme.Spacing.tiny) {
            Text(title)
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
            content()
        }
    }

    private func swatch(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: Theme.Radius.control)
            .fill(color)
            .frame(width: 48, height: 48)
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).strokeBorder(Theme.Colors.border))
    }
}

#Preview {
    NavigationStack { DesignSystemCatalogView() }
}
#endif

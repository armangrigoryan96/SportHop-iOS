import SwiftUI

struct DiscoverView: View {
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(ConfigStore.self) private var configStore
    @Environment(Analytics.self) private var analytics
    @Environment(\.locale) private var locale
    @State private var isCreatingEvent = false
    /// nil = "All". Real filtering arrives with the event list in SC-04.
    @State private var selectedSportID: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                Text("Find your next game")
                    .font(Theme.Fonts.display)
                    .foregroundStyle(Theme.Colors.textPrimary)

                LoadStateView(
                    state: configStore.state,
                    retry: { Task { await configStore.load() } },
                    skeleton: { sportChips(SkeletonData.sports) },
                    empty: { EmptyView() },
                    content: { sportChips($0.sports) }
                )
            }
            .padding(Theme.Spacing.medium)
        }
        .background(Theme.Colors.background)
        .navigationTitle("Discover")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    gate.perform(.createEvent) {
                        analytics.track(.createEventOpened)
                        isCreatingEvent = true
                    }
                } label: {
                    Label("Create event", systemImage: "plus")
                }
            }
        }
        .navigationDestination(isPresented: $isCreatingEvent) {
            CreateEventPlaceholderView()
        }
    }

    private func sportChips(_ sports: [Sport]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.small) {
                SportChip(title: "All", isSelected: selectedSportID == nil) {
                    selectedSportID = nil
                }
                ForEach(sports) { sport in
                    SportChip(verbatim: sport.names.name(for: locale),
                              isSelected: selectedSportID == sport.id) {
                        selectedSportID = sport.id
                    }
                }
            }
        }
        // Let chips scroll under the screen edge instead of clipping at the content padding.
        .scrollClipDisabled()
    }
}

/// Placeholder shapes shown (redacted) while config loads.
private enum SkeletonData {
    static let sports = ["Football", "Tennis", "Basketball"].map {
        Sport(id: $0, names: LocalizedNames(["en": $0]))
    }
}

/// Placeholder until the event form is built in SC-05.
struct CreateEventPlaceholderView: View {
    var body: some View {
        Text("Create event")
            .navigationTitle("New event")
    }
}

#if DEBUG
#Preview {
    let session = AuthSession()
    let store = ConfigStore(service: MockConfigService())
    NavigationStack { DiscoverView() }
        .environment(session)
        .environment(ProtectedActionGate(session: session))
        .environment(store)
        .environment(Analytics(sink: LoggingAnalyticsSink()))
        .task { await store.load() }
}
#endif

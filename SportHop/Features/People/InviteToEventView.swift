import SwiftUI

/// Picks one of my upcoming events and invites the person to it. They get an inbox item (and a
/// push) that opens the event, where they ask to join as usual.
struct InviteToEventView: View {
    let person: PersonSummary
    @Environment(\.myEventsService) private var myEvents
    @Environment(\.peopleService) private var people
    @Environment(\.dismiss) private var dismiss
    @State private var state: LoadState<[MyEventCard]> = .loading
    @State private var sendingID: String?
    @State private var invitedIDs: Set<String> = []
    @State private var failure: LocalizedStringKey?

    var body: some View {
        LoadStateView(
            state: state,
            retry: { Task { await load() } },
            skeleton: { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) },
            empty: {
                CenteredScrollView {
                    EmptyStateView(
                        systemImage: "calendar.badge.plus",
                        title: "No upcoming events",
                        message: "Host a game first, then invite people to it."
                    )
                }
            },
            content: { events in
                List(events) { event in
                    row(event)
                }
                .scrollContentBackground(.hidden)
            }
        )
        .background(Theme.Colors.background)
        .navigationTitle(Text("Invite \(person.firstName)"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
        }
        .alert(Text("Couldn't invite"), isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            if let failure { Text(failure) }
        }
        .task { await load() }
    }

    private func row(_ event: MyEventCard) -> some View {
        Button {
            Task { await invite(event) }
        } label: {
            HStack(spacing: Theme.Spacing.medium) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                    Text(verbatim: event.title ?? "")
                        .font(Theme.Fonts.headline)
                    if let start = event.startAt {
                        Text(start.formatted(Date.FormatStyle(timeZone: event.eventTimeZone).day().month(.abbreviated).hour().minute()))
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                    }
                }
                Spacer(minLength: 0)
                if invitedIDs.contains(event.id) {
                    Label("Invited", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Theme.Colors.primary)
                } else if sendingID == event.id {
                    ProgressView()
                } else {
                    Text("Invite").foregroundStyle(Theme.Colors.primary)
                }
            }
            .foregroundStyle(Theme.Colors.textPrimary)
        }
        .disabled(sendingID != nil || invitedIDs.contains(event.id))
        .listRowBackground(Theme.Colors.background)
    }

    private func load() async {
        state = .loading
        do {
            let page = try await myEvents.page(.hosting, cursor: nil)
            let upcoming = page.items.filter { $0.isHost && $0.phase == .upcoming }
            state = upcoming.isEmpty ? .empty : .loaded(upcoming)
        } catch {
            state = .failed(message: "Check your connection and try again.")
        }
    }

    private func invite(_ event: MyEventCard) async {
        sendingID = event.id
        defer { sendingID = nil }
        do {
            try await people.invite(userID: person.id, toEvent: event.id)
            invitedIDs.insert(event.id)
        } catch APIError.conflict {
            failure = "They're already in this event or asked to join."
        } catch APIError.rateLimited {
            failure = "You can send up to 20 invites a day."
        } catch APIError.notFound {
            failure = "This member can't be invited right now."
        } catch {
            failure = "Check your connection and try again."
        }
    }
}

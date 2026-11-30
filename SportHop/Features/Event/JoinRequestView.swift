import SwiftUI

/// Asks for a place (or a waitlist spot). Shows the cost and cancellation terms first; nothing is
/// paid now. The answer says whether the player is in (instant joining, ticket 21), pending or
/// waitlisted.
struct JoinRequestView: View {
    let event: EventDetail
    let onDone: () -> Void

    @Environment(\.membershipService) private var service
    @Environment(PushRegistrar.self) private var registrar
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var isBusy = false
    @State private var message: LocalizedStringKey?
    @State private var result: MembershipStatus?

    private static let noteLimit = CharacterLimit(min: 0, max: 300)

    private var trimmed: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isWaitlist: Bool { event.viewer.action == .joinWaitlist }
    private var joinsAtOnce: Bool { !isWaitlist && event.autoAccept == true }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                if let result {
                    outcome(result)
                } else {
                    form
                }
            }
            .padding(Theme.Spacing.large)
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle(isWaitlist ? "Join waitlist" : joinsAtOnce ? "Join" : "Request to join")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(result == nil ? "Close" : "Done") { close() }
                    .disabled(isBusy)
            }
        }
        .interactiveDismissDisabled(isBusy)
    }

    @ViewBuilder
    private var form: some View {
        if isWaitlist {
            Text("This event is full. If a place opens, the host may admit you from the waitlist.")
                .font(Theme.Fonts.body)
        }
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text("Cost")
                .font(Theme.Fonts.headline)
            PriceLabel(money: event.price)
            Text(joinsAtOnce ? "No payment now. Once you're in, the host shares how to pay."
                             : "No payment now. If the host accepts you, they share how to pay.")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
            if !event.cancellationNote.isEmpty {
                Text("Cancellation terms")
                    .font(Theme.Fonts.caption.weight(.semibold))
                    .padding(.top, Theme.Spacing.tiny)
                Text(verbatim: event.cancellationNote)
                    .font(Theme.Fonts.body)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        FormField(label: "Introduce yourself (optional)", text: $note, limit: Self.noteLimit, multiline: true)
        if let message {
            Label(message, systemImage: "exclamationmark.circle")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.error)
        }
        Button {
            Task { await send() }
        } label: {
            if isBusy { ProgressView().tint(Theme.Colors.onPrimary) } else { Text(joinsAtOnce ? "Join" : "Send request") }
        }
        .buttonStyle(.primary)
        .frame(maxWidth: .infinity)
        .disabled(!Self.noteLimit.isValid(trimmed) || isBusy)
    }

    private func outcome(_ status: MembershipStatus) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.medium) {
            switch status {
            case .waitlisted:
                Label("You're on the waitlist", systemImage: "hourglass")
                    .font(Theme.Fonts.headline)
                Text("The host sees waiting players when a place opens. Nobody is admitted automatically.")
            case .accepted:
                Label("You're in", systemImage: "checkmark.circle")
                    .font(Theme.Fonts.headline)
                Text("You can open the event chat now.")
            default:
                Label("Request pending", systemImage: "hourglass")
                    .font(Theme.Fonts.headline)
                Text("The host will review your request. You'll get a notice when they decide.")
            }
            Button("Done") { close() }
                .buttonStyle(.primary)
                .frame(maxWidth: .infinity)
        }
        .font(Theme.Fonts.body)
    }

    private func send() async {
        isBusy = true
        message = nil
        defer { isBusy = false }
        do {
            result = try await service.request(eventID: event.id, note: trimmed).status
            // The first request is when hearing back starts to matter (SC-09).
            await registrar.askAfterFirstAction()
        } catch {
            message = MembershipMessages.command(error)
        }
    }

    /// The details reload either way: a refused request may mean the event filled up.
    private func close() {
        onDone()
        dismiss()
    }
}

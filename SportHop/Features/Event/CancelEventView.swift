import SwiftUI

/// The host cancels a published event with a reason. Everyone accepted, pending or waitlisted is
/// told once; payments made outside the app are settled with the host, never refunded by SportHop.
struct CancelEventView: View {
    let eventID: String
    let onCancelled: () -> Void

    @Environment(\.hostEventService) private var service
    @Environment(\.dismiss) private var dismiss
    @State private var reason = ""
    @State private var isConfirming = false
    @State private var isBusy = false
    @State private var message: LocalizedStringKey?

    private static let reasonLimit = CharacterLimit(min: 1, max: 500)

    private var trimmed: String { reason.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                // swiftlint:disable:next line_length
                Text("Everyone who joined or asked to join gets a notice with your reason. Open requests are closed and the event leaves Discover. This can't be undone.")
                    .font(Theme.Fonts.body)
                FormField(label: "Reason", text: $reason, limit: Self.reasonLimit, multiline: true)
                Label("Refunds are arranged with the organizer. SportHop doesn't refund payments.", systemImage: "banknote")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
                if let message {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.error)
                }
                Button(role: .destructive) {
                    isConfirming = true
                } label: {
                    if isBusy { ProgressView().tint(Theme.Colors.onPrimary) } else { Text("Cancel event") }
                }
                .buttonStyle(.primary)
                .frame(maxWidth: .infinity)
                .disabled(!Self.reasonLimit.isValid(trimmed) || isBusy)
            }
            .padding(Theme.Spacing.large)
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle("Cancel event")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { dismiss() }
                    .disabled(isBusy)
            }
        }
        .interactiveDismissDisabled(isBusy)
        .confirmationDialog("Cancel this event for everyone?", isPresented: $isConfirming, titleVisibility: .visible) {
            Button("Cancel event", role: .destructive) { Task { await cancel() } }
            Button("Keep event", role: .cancel) {}
        }
    }

    private func cancel() async {
        isBusy = true
        message = nil
        defer { isBusy = false }
        do {
            _ = try await service.cancel(id: eventID, reason: trimmed)
            onCancelled()
            dismiss()
        } catch {
            message = EventMessages.command(error)
        }
    }
}

/// Shown at the top of a cancelled event, with the host's reason.
struct CancelledEventNotice: View {
    let event: EventDetail

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Label("This event was cancelled", systemImage: "xmark.circle")
                .font(Theme.Fonts.headline)
            if let reason = event.cancelReason {
                TranslatableText(text: reason)
            }
            Text("Refunds are arranged with the organizer.")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

extension EventDetailsView {
    /// Leaving never resets a payment: settling up stays between the player and the host.
    static func leaveMessage(_ event: EventDetail) -> LocalizedStringKey {
        guard event.viewer.action == .openChat else { return "You can send a new request later if places remain." }
        if event.viewer.paymentStatus == .hostConfirmed {
            // swiftlint:disable:next line_length
            return "The host confirmed your payment. Any refund is between you and the host. You'll lose access to the chat and payment details."
        }
        return "Your place goes to someone else. You'll lose access to the chat and payment details."
    }
}

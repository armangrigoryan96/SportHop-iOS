import SwiftUI

/// After the event, for an accepted player: the organizer's attendance mark (only they and the host
/// see it) and the private "Would you play with this group again?" question. Answers are product
/// feedback, never a rating of anyone.
struct PostEventSection: View {
    let event: EventDetail
    let onChanged: () -> Void

    @Environment(\.membershipService) private var service
    @Environment(NetworkMonitor.self) private var network
    @State private var answered: FeedbackAnswer?
    @State private var isBusy = false
    @State private var message: LocalizedStringKey?

    var body: some View {
        if let attendance = event.viewer.attendance, attendance != .unknown {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Text("Reported by organizer")
                    .font(Theme.Fonts.caption.weight(.semibold))
                    .foregroundStyle(Theme.Colors.textMuted)
                Label(ManageMembersView.attendanceTitle(attendance), systemImage: ManageMembersView.attendanceIcon(attendance))
                    .font(Theme.Fonts.headline)
                Text("Only you and the host see this. It isn't shown on your profile.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
            }
            .foregroundStyle(Theme.Colors.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
        }
        if event.viewer.feedback == .open || answered != nil {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                if answered != nil {
                    Label("Thanks! Your answer stays private.", systemImage: "checkmark.circle")
                        .font(Theme.Fonts.headline)
                } else {
                    Text("Would you play with this group again?")
                        .font(Theme.Fonts.headline)
                    Text("Private. It helps us improve SportHop and is never shown to anyone.")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                    HStack(spacing: Theme.Spacing.small) {
                        Button("Yes") { answer(.yes) }.buttonStyle(.primary)
                        Button("No") { answer(.notAgain) }.buttonStyle(.secondary)
                        Button("Skip") { answer(.skip) }.buttonStyle(.secondary)
                    }
                    .disabled(isBusy || !network.isOnline)
                    if let message {
                        Label(message, systemImage: "exclamationmark.circle")
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.error)
                    }
                }
            }
            .foregroundStyle(Theme.Colors.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
        }
    }

    private func answer(_ value: FeedbackAnswer) {
        isBusy = true
        message = nil
        Task {
            do {
                answered = try await service.answerFeedback(eventID: event.id, value)
                onChanged()
            } catch {
                message = MembershipMessages.command(error)
            }
            isBusy = false
        }
    }
}

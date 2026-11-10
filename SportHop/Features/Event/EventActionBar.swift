import SwiftUI

/// Bottom call to action, one per server `viewer.action`. Chat arrives with SC-08, so its button
/// shows but stays disabled until then.
struct EventActionBar: View {
    let event: EventDetail
    var onEdit: () -> Void = {}
    var onCancel: () -> Void = {}
    var onRequest: () -> Void = {}
    var onLeave: () -> Void = {}
    @Environment(ProtectedActionGate.self) private var gate

    var body: some View {
        VStack(spacing: Theme.Spacing.small) {
            if let status {
                Label(status, systemImage: statusIcon)
                    .font(Theme.Fonts.headline)
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .frame(maxWidth: .infinity)
            }
            if event.viewer.action == .manage {
                hostButtons
            } else if let primary {
                Button(primary.title, action: primary.action ?? {})
                    .buttonStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .disabled(primary.action == nil)
            }
            if let secondary {
                Button(secondary, role: .destructive, action: onLeave)
                    .buttonStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
            if event.viewer.action == .openChat {
                Text("Chat opens in the next update.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
            }
        }
        .multilineTextAlignment(.center)
        .padding(Theme.Spacing.medium)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
    }

    /// Editing stops at the start time; cancelling is possible until the end.
    @ViewBuilder
    private var hostButtons: some View {
        HStack(spacing: Theme.Spacing.small) {
            Button("Edit event", action: onEdit)
                .buttonStyle(.primary)
                .disabled(event.startAt <= .now)
            Button("Cancel event", action: onCancel)
                .buttonStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        if event.startAt <= .now {
            Text("The event has started, so it can't be edited. You can still cancel it.")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
        }
    }

    private struct Primary {
        let title: LocalizedStringKey
        /// Nil until the command exists (chat, SC-08).
        let action: (() -> Void)?
    }

    private var primary: Primary? {
        switch event.viewer.action {
        case .signIn: Primary(title: "Sign in to request", action: requestThroughGate)
        case .completeProfile: Primary(title: "Complete profile", action: requestThroughGate)
        case .request: Primary(title: "Request to join", action: onRequest)
        case .joinWaitlist: Primary(title: "Join waitlist", action: onRequest)
        case .openChat: Primary(title: "Open chat", action: nil)
        case .manage: nil
        case .pending, .waitlisted, .full, .started, .ended, .cancelled, .unavailable: nil
        }
    }

    private var secondary: LocalizedStringKey? {
        switch event.viewer.action {
        case .pending: "Withdraw request"
        case .waitlisted: "Leave waitlist"
        case .openChat: "Leave event"
        default: nil
        }
    }

    private var status: LocalizedStringKey? {
        switch event.viewer.action {
        case .pending: "Request pending"
        case .waitlisted: "You're on the waitlist"
        case .full: "Full"
        case .started: "This event has started"
        case .ended: "Event ended"
        case .cancelled: "Event cancelled"
        case .unavailable: "You can't request this event"
        default: nil
        }
    }

    private var statusIcon: String {
        switch event.viewer.action {
        case .pending, .waitlisted: "hourglass"
        case .cancelled, .unavailable: "xmark.circle"
        default: "info.circle"
        }
    }

    /// Sign-in and onboarding (photo included) through the gate; the details reload after.
    private func requestThroughGate() {
        gate.perform(.requestToJoin(eventID: event.id)) {}
    }
}

import SwiftUI

/// Bottom call to action, one per server `viewer.action`. Sign-in and profile completion work
/// now (through the protected-action gate); join, leave, chat and manage commands arrive with
/// SC-06–SC-08, so those buttons show the right state but stay disabled until then.
struct EventActionBar: View {
    let event: EventDetail
    @Environment(ProtectedActionGate.self) private var gate

    var body: some View {
        VStack(spacing: Theme.Spacing.small) {
            if let status {
                Label(status, systemImage: statusIcon)
                    .font(Theme.Fonts.headline)
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .frame(maxWidth: .infinity)
            }
            if let primary {
                Button(primary.title, action: primary.action ?? {})
                    .buttonStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .disabled(primary.action == nil)
            }
            if let secondary {
                Button(secondary, action: {})
                    .buttonStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .disabled(true)
            }
            if primary?.action == nil && (primary != nil || secondary != nil) {
                Text("Joining and leaving open in the next update.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
            }
        }
        .multilineTextAlignment(.center)
        .padding(Theme.Spacing.medium)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
    }

    private struct Primary {
        let title: LocalizedStringKey
        /// Nil until the command exists (SC-06+).
        let action: (() -> Void)?
    }

    private var primary: Primary? {
        switch event.viewer.action {
        case .signIn: Primary(title: "Sign in to request", action: requestThroughGate)
        case .completeProfile: Primary(title: "Complete profile", action: requestThroughGate)
        case .request: Primary(title: "Request to join", action: nil)
        case .joinWaitlist: Primary(title: "Join waitlist", action: nil)
        case .openChat: Primary(title: "Open chat", action: nil)
        case .manage: Primary(title: "Manage event", action: nil)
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

import SwiftUI

/// What only the host and accepted players see: payment instructions and the group link. Also the
/// viewer's own payment status, which stays visible for a while after leaving. A host-confirmed
/// payment means the host says they received it; SportHop never checks bank transfers.
struct MemberPrivateSection: View {
    let event: EventDetail
    /// Called after a change, so the details reload.
    let onChanged: () -> Void

    @Environment(\.membershipService) private var service
    @Environment(AuthSession.self) private var session
    @State private var isBusy = false
    @State private var message: LocalizedStringKey?

    var body: some View {
        if let details = event.privateDetails, event.viewer.action != .manage {
            card(title: "For players") {
                if !details.paymentInstructions.isEmpty {
                    Text("How to pay")
                        .font(Theme.Fonts.caption.weight(.semibold))
                    Text(verbatim: details.paymentInstructions)
                        .textSelection(.enabled)
                }
                if let url = details.externalGroupURL {
                    Link(destination: url) {
                        Label(url.host() == "t.me" ? "Open Telegram group" : "Open WhatsApp group",
                              systemImage: "bubble.left.and.bubble.right")
                    }
                    .buttonStyle(.secondary)
                }
                if details.paymentInstructions.isEmpty && details.externalGroupURL == nil {
                    Text("The host hasn't added payment details or a group link.")
                        .foregroundStyle(Theme.Colors.textMuted)
                }
            }
        }
        if let status = event.viewer.paymentStatus {
            card(title: "Your payment") {
                Label(Self.title(status), systemImage: Self.icon(status))
                    .font(Theme.Fonts.headline)
                Text("Confirmed by organizer means the host says they received it. SportHop doesn't verify bank transfers.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
                if status == .unconfirmed && event.viewer.membershipStatus == .accepted {
                    Button {
                        Task { await reportPaid() }
                    } label: {
                        if isBusy { ProgressView() } else { Text("I've paid") }
                    }
                    .buttonStyle(.secondary)
                    .disabled(isBusy)
                }
                if let message {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Color.red)
                }
            }
        }
    }

    static func title(_ status: PaymentStatus) -> LocalizedStringKey {
        switch status {
        case .unconfirmed: "Unconfirmed"
        case .participantReported: "You reported paying"
        case .hostConfirmed: "Confirmed by organizer"
        }
    }

    static func icon(_ status: PaymentStatus) -> String {
        switch status {
        case .unconfirmed: "circle.dashed"
        case .participantReported: "paperplane"
        case .hostConfirmed: "checkmark.seal"
        }
    }

    private func card<Content: View>(title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text(title)
                .font(Theme.Fonts.headline)
            content()
        }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func reportPaid() async {
        guard let userID = session.userID else { return }
        isBusy = true
        message = nil
        defer { isBusy = false }
        do {
            _ = try await service.reportPaid(eventID: event.id, userID: userID)
            onChanged()
        } catch {
            message = MembershipMessages.command(error)
        }
    }
}

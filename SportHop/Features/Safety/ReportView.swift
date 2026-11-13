import SwiftUI

/// Report a member, event, message or photo. Moderators review it; a report alone never bans
/// anyone. The emergency note stays visible in every state, also when the limit is reached.
struct ReportView: View {
    let target: ReportTarget

    @Environment(\.safetyService) private var service
    @Environment(\.dismiss) private var dismiss
    @State private var reason: ReportReason?
    @State private var explanation = ""
    @State private var isBusy = false
    @State private var sent = false
    @State private var message: LocalizedStringKey?

    private static let explanationLimit = CharacterLimit(min: 0, max: 1000)

    private var trimmed: String { explanation.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                if sent {
                    Label("Thanks, we got your report", systemImage: "checkmark.circle")
                        .font(Theme.Fonts.headline)
                    // swiftlint:disable:next line_length
                    Text("A moderator will look at it, usually within 24 hours. You can follow its status in Settings → My reports. The other member isn't told who reported them.")
                        .font(Theme.Fonts.body)
                } else {
                    Text("What's wrong?")
                        .font(Theme.Fonts.headline)
                    VStack(spacing: 0) {
                        ForEach(ReportReason.allCases) { option in
                            Button { reason = option } label: {
                                HStack {
                                    Text(option.title)
                                    Spacer()
                                    if reason == option {
                                        Image(systemName: "checkmark").foregroundStyle(Theme.Colors.primary)
                                    }
                                }
                                .padding(.vertical, Theme.Spacing.small)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(reason == option ? .isSelected : [])
                            Divider()
                        }
                    }
                    FormField(label: "Details (optional)", text: $explanation, limit: Self.explanationLimit, multiline: true)
                    if let message {
                        Label(message, systemImage: "exclamationmark.circle")
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.error)
                    }
                    Button {
                        Task { await send() }
                    } label: {
                        if isBusy { ProgressView().tint(Theme.Colors.onPrimary) } else { Text("Send report") }
                    }
                    .buttonStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .disabled(reason == nil || !Self.explanationLimit.isValid(trimmed) || isBusy)
                }
                Label("If someone is in danger right now, call the local emergency number (112).",
                      systemImage: "phone.badge.waveform")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
            }
            .padding(Theme.Spacing.large)
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle("Report")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(sent ? "Done" : "Close") { dismiss() }
                    .disabled(isBusy)
            }
        }
        .interactiveDismissDisabled(isBusy)
    }

    private func send() async {
        guard let reason else { return }
        isBusy = true
        message = nil
        defer { isBusy = false }
        do {
            _ = try await service.report(target, reason: reason, explanation: trimmed)
            sent = true
        } catch APIError.rateLimited {
            message = "You've sent several reports in the last hour. Try again later."
        } catch APIError.notFound {
            message = "This is no longer available."
        } catch {
            message = "Check your connection and try again."
        }
    }
}

/// On an event where someone blocked (either way) is accepted. Nobody is removed silently.
struct BlockedMemberNotice: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Label("A blocked member is in this event", systemImage: "hand.raised")
                .font(Theme.Fonts.headline)
            // swiftlint:disable:next line_length
            Text("You don't see their profile or messages. Blocking doesn't remove anyone from an event you share, so you may meet them there. You can leave the event or report them.")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

import SwiftUI

/// Groups messages by the viewer's calendar day for the date separators.
enum ChatTimeline {
    static let bottomID = "chat-bottom"

    struct Day: Equatable {
        let day: Date
        let messages: [ChatMessage]
    }

    static func days(_ messages: [ChatMessage], calendar: Calendar = .current) -> [Day] {
        var result: [Day] = []
        for message in messages {
            let day = calendar.startOfDay(for: message.createdAt)
            if result.last?.day == day {
                result[result.count - 1] = Day(day: day, messages: result[result.count - 1].messages + [message])
            } else {
                result.append(Day(day: day, messages: [message]))
            }
        }
        return result
    }

    /// Plain text with web links marked, so tapping one goes through the app's confirmation.
    /// Nothing else is interpreted: no HTML, Markdown or previews.
    static func linked(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return attributed }
        let range = NSRange(text.startIndex..., in: text)
        for match in detector.matches(in: text, range: range) {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let textRange = Range(match.range, in: text),
                  let start = AttributedString.Index(textRange.lowerBound, within: attributed),
                  let end = AttributedString.Index(textRange.upperBound, within: attributed) else { continue }
            attributed[start..<end].link = url
            attributed[start..<end].underlineStyle = .single
        }
        return attributed
    }
}

struct DaySeparator: View {
    let day: Date

    var body: some View {
        Text(label)
            .font(Theme.Fonts.caption.weight(.semibold))
            .foregroundStyle(Theme.Colors.textMuted)
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, Theme.Spacing.tiny)
            .background(Theme.Colors.border, in: Capsule())
            .padding(.vertical, Theme.Spacing.small)
            .frame(maxWidth: .infinity)
    }

    private var label: LocalizedStringKey {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return "\(day.formatted(.dateTime.weekday(.wide).day().month(.wide)))"
    }
}

struct MessageRow: View {
    let message: ChatMessage
    let showsAuthor: Bool
    let onDelete: () -> Void
    let onReport: () -> Void

    var body: some View {
        if let systemText = message.systemText {
            Label(systemText, systemImage: "info.circle")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Spacing.tiny)
        } else if message.mine {
            HStack {
                Spacer(minLength: Theme.Spacing.xLarge)
                VStack(alignment: .trailing, spacing: Theme.Spacing.tiny) {
                    bubble
                    HStack(spacing: Theme.Spacing.tiny) {
                        Text(message.createdAt, format: .dateTime.hour().minute())
                        if !message.removed {
                            Image(systemName: "checkmark")
                                .accessibilityLabel(Text("Sent"))
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(Theme.Colors.textMuted)
                }
            }
        } else {
            HStack(alignment: .top, spacing: Theme.Spacing.small) {
                if showsAuthor {
                    MemberAvatar(photoID: message.author?.photoID, name: authorName, size: 32)
                } else {
                    Color.clear.frame(width: 32, height: 1)
                }
                VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                    if showsAuthor {
                        Text(verbatim: authorName)
                            .font(Theme.Fonts.caption.weight(.semibold))
                            .foregroundStyle(Theme.Colors.textMuted)
                    }
                    bubble
                    Text(message.createdAt, format: .dateTime.hour().minute())
                        .font(.caption2)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                Spacer(minLength: Theme.Spacing.xLarge)
            }
        }
    }

    private var authorName: String {
        message.author?.displayName ?? String(localized: "Former member")
    }

    @ViewBuilder
    private var bubble: some View {
        if message.removed {
            Label("Message deleted", systemImage: "trash")
                .font(Theme.Fonts.caption.italic())
                .foregroundStyle(Theme.Colors.textMuted)
                .padding(.horizontal, Theme.Spacing.small + Theme.Spacing.tiny)
                .padding(.vertical, Theme.Spacing.small)
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.Colors.border))
                .contextMenu {
                    Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
                }
        } else {
            Text(ChatTimeline.linked(message.body ?? ""))
                .font(Theme.Fonts.body)
                .foregroundStyle(message.mine ? Theme.Colors.onPrimary : Theme.Colors.textPrimary)
                .tint(message.mine ? Theme.Colors.onPrimary : Theme.Colors.primary)
                .padding(.horizontal, Theme.Spacing.small + Theme.Spacing.tiny)
                .padding(.vertical, Theme.Spacing.small)
                .background(message.mine ? AnyShapeStyle(Theme.Colors.primary) : AnyShapeStyle(.background),
                            in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.body }
                    if !message.mine {
                        Button("Report", systemImage: "flag", action: onReport)
                    }
                    Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
                }
        }
    }
}

/// A message not stored yet: sending, or failed with retry and delete.
struct OutgoingRow: View {
    let message: OutgoingMessage
    let error: LocalizedStringKey?
    let onTap: () -> Void

    var body: some View {
        HStack {
            Spacer(minLength: Theme.Spacing.xLarge)
            VStack(alignment: .trailing, spacing: Theme.Spacing.tiny) {
                Button(action: onTap) {
                    Text(verbatim: message.text)
                        .font(Theme.Fonts.body)
                        .foregroundStyle(Theme.Colors.onPrimary)
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, Theme.Spacing.small + Theme.Spacing.tiny)
                        .padding(.vertical, Theme.Spacing.small)
                        .background(Theme.Colors.primary.opacity(message.failed ? 0.45 : 0.7),
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                }
                .buttonStyle(.plain)
                .disabled(!message.failed)
                if message.failed {
                    Label(error ?? "Not sent. Tap to try again or delete.", systemImage: "exclamationmark.circle")
                        .font(.caption2)
                        .foregroundStyle(Theme.Colors.error)
                } else {
                    Label("Sending…", systemImage: "clock")
                        .font(.caption2)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
            }
        }
    }
}

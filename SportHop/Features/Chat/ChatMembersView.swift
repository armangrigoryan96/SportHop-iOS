import SwiftUI

/// Who a private chat opened from the members list is with.
struct PrivateChatTarget: Hashable {
    let memberID: String
    let name: String
}

/// A private chat reachable from a profile opened inside an event (ticket 24).
struct PrivateChatLink: Hashable {
    let eventID: String
    let eventTitle: String
    /// The chat's member (the player, whoever opens it).
    let memberID: String
}

extension EventDetail {
    /// Host → an accepted player, or an accepted player → the host, while the chat is open.
    func privateChat(with userID: String, myID: String?) -> PrivateChatLink? {
        guard status == .published, endAt > .now, let roster, let myID, userID != myID else { return nil }
        if viewer.isHost {
            guard roster.contains(where: { $0.userID == userID && !$0.isHost }) else { return nil }
            return PrivateChatLink(eventID: id, eventTitle: title, memberID: userID)
        }
        guard viewer.membershipStatus == .accepted, userID == host.id else { return nil }
        return PrivateChatLink(eventID: id, eventTitle: title, memberID: myID)
    }
}

/// Accepted members of the event, linking to their profiles. The host can write privately to
/// each member; a member can write privately to the host.
struct ChatMembersView: View {
    let event: EventDetail
    let myID: String?
    let onMessage: (EventDetail.Member) -> Void
    @Environment(\.dismiss) private var dismiss

    private func canMessage(_ member: EventDetail.Member) -> Bool {
        guard member.userID != myID else { return false }
        return event.viewer.isHost ? !member.isHost : member.isHost
    }

    var body: some View {
        List(event.roster ?? []) { member in
            HStack {
                NavigationLink { MemberProfileView(userID: member.userID) } label: {
                    HStack(spacing: Theme.Spacing.small + Theme.Spacing.tiny) {
                        MemberAvatar(photoID: member.photoID, name: member.displayName, size: 40)
                        Text(verbatim: member.displayName)
                        if member.isHost { TagLabel(title: "Host") }
                    }
                }
                if canMessage(member) {
                    Button { onMessage(member) } label: {
                        Image(systemName: "bubble.left")
                            .frame(minWidth: Theme.minTapTarget, minHeight: Theme.minTapTarget)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Message \(member.displayName) privately"))
                }
            }
        }
        .navigationTitle("Members")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}

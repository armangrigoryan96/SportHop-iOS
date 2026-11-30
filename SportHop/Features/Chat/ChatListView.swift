import SwiftUI

/// Event chats the caller can open, most recent activity first. Chat opens once the host accepts a
/// request; guests and members without accepted events see why it is empty.
struct ChatListView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ProtectedActionGate.self) private var gate
    @Environment(NetworkMonitor.self) private var network
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.chatService) private var service
    @Environment(\.chatRealtime) private var realtime
    @State private var model = ChatListModel()

    var body: some View {
        Group {
            if !session.isSignedIn {
                CenteredScrollView {
                    EmptyStateView(
                        systemImage: "bubble.left.and.bubble.right",
                        title: "Chat opens after you join",
                        message: "Each event has a private chat for the host and accepted players. Sign in and ask to join an event.",
                        actionTitle: "Sign in",
                        action: { gate.perform(.signIn) {} })
                }
            } else if model.failed && model.chats.isEmpty {
                ErrorStateView(message: "Check your connection and try again.", retry: refresh)
            } else if !model.loaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.chats.isEmpty {
                CenteredScrollView {
                    EmptyStateView(
                        systemImage: "bubble.left.and.bubble.right",
                        title: "No chats yet",
                        message: "Event chat opens after the host accepts your request.")
                }
                .refreshable { await model.load(service) }
            } else {
                list
            }
        }
        .background(Theme.Colors.background)
        .navigationTitle("Chat")
        .navigationDestination(for: ChatRoute.self) { route in
            ConversationView(eventID: route.eventID, title: route.title, memberID: route.memberID, peerName: route.peerName)
                .onAppear { model.markOpened(route.eventID + "/" + (route.memberID ?? "")) }
        }
        .onAppear(perform: refresh)
        // New messages and membership changes update counts and the list while it is open.
        .task(id: session.userID) {
            guard let userID = session.userID else { return }
            for await _ in realtime.signals(eventID: nil, userID: userID) {
                // A burst of messages costs one reload.
                try? await Task.sleep(for: .milliseconds(500))
                await model.load(service)
            }
        }
        .onChange(of: session.userID) { _, userID in
            model = ChatListModel()
            if userID != nil { refresh() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh() }
        }
        .onChange(of: network.isOnline) { _, online in
            if online { refresh() }
        }
    }

    private var list: some View {
        List {
            if let cachedAt = model.cachedAt {
                Label {
                    Text("Saved copy from \(cachedAt.formatted(date: .abbreviated, time: .shortened))")
                } icon: {
                    Image(systemName: "icloud.slash")
                }
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
                .listRowBackground(Color.clear)
            }
            ForEach(model.chats) { chat in
                NavigationLink(value: ChatRoute(eventID: chat.eventID, title: chat.title,
                                                memberID: chat.threadMemberID, peerName: chat.peer?.displayName)) {
                    ChatRow(chat: chat)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable { await model.load(service) }
    }

    private func refresh() {
        guard session.isSignedIn else { return }
        Task { await model.load(service) }
    }
}

struct ChatRoute: Hashable {
    let eventID: String
    let title: String?
    /// Set for a private chat between the host and this member.
    var memberID: String?
    var peerName: String?
}

private struct ChatRow: View {
    let chat: ChatSummary
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: Theme.Spacing.small + Theme.Spacing.tiny) {
            if let peer = chat.peer {
                MemberAvatar(photoID: peer.photoID, name: peer.displayName, size: 48)
                    .accessibilityHidden(true)
            } else {
                RoundedRectangle(cornerRadius: Theme.Radius.control)
                    .fill(Theme.Colors.primary.gradient)
                    .frame(width: 48, height: 48)
                    .overlay {
                        Image(systemName: SportSymbol.name(for: chat.sportID))
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(Theme.Colors.onPrimary)
                    }
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                if let peer = chat.peer {
                    HStack(spacing: Theme.Spacing.tiny) {
                        Image(systemName: "lock.fill")
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                            .accessibilityLabel(Text("Private chat"))
                        Text(verbatim: peer.displayName)
                            .font(Theme.Fonts.headline)
                            .foregroundStyle(Theme.Colors.textPrimary)
                            .lineLimit(1)
                    }
                    Text(verbatim: chat.title)
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                        .lineLimit(1)
                } else {
                    Text(verbatim: chat.title)
                        .font(Theme.Fonts.headline)
                        .foregroundStyle(Theme.Colors.textPrimary)
                        .lineLimit(2)
                }
                Text(verbatim: EventTimeFormatter.format(
                    start: chat.startAt, end: chat.endAt, eventTimeZone: chat.eventTimeZone, locale: locale).venueLocal)
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
                if chat.readOnly {
                    HStack(spacing: Theme.Spacing.tiny) {
                        Image(systemName: "lock")
                        Text(chat.phase == .cancelled ? "Cancelled · read-only" : "Ended · read-only")
                    }
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
                }
            }
            // The separator starts under the title on every row.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: Theme.Spacing.tiny) {
                if chat.unreadCount > 0 {
                    Text(verbatim: chat.unreadCount > 99 ? "99+" : "\(chat.unreadCount)")
                        .font(Theme.Fonts.caption.weight(.semibold))
                        .foregroundStyle(Theme.Colors.onPrimary)
                        .padding(.horizontal, Theme.Spacing.small)
                        .padding(.vertical, Theme.Spacing.tiny)
                        .background(chat.muted ? Theme.Colors.textMuted : Theme.Colors.primary, in: Capsule())
                        .accessibilityLabel(Text("\(chat.unreadCount) unread"))
                }
                if chat.muted {
                    Image(systemName: "bell.slash")
                        .foregroundStyle(Theme.Colors.textMuted)
                        .accessibilityLabel(Text("Muted"))
                }
            }
        }
        .padding(.vertical, Theme.Spacing.tiny)
    }
}

#if DEBUG
#Preview {
    let session = AuthSession()
    NavigationStack { ChatListView() }
        .environment(session)
        .environment(ProtectedActionGate(session: session))
        .environment(NetworkMonitor(isOnline: true))
}
#endif

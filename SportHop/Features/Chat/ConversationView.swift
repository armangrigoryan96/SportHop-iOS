import SwiftUI

/// One event chat, or the private chat between the host and one member: header linking to the
/// event, members, messages by day, own delivery state and the composer. Text only, shown as typed;
/// links open after a confirmation. Losing access clears the chat on screen and on disk.
struct ConversationView: View {
    let eventID: String
    /// Shown until the event loads (e.g. offline).
    var title: String?
    /// The member of a private chat with the host; nil for the event chat.
    var memberID: String?
    /// The other person of a private chat.
    var peerName: String?

    @Environment(\.chatService) private var service
    @Environment(\.chatRealtime) private var realtime
    @Environment(\.eventService) private var eventService
    @Environment(\.scenePhase) private var scenePhase
    @Environment(NetworkMonitor.self) private var network
    @Environment(AuthSession.self) private var session
    @Environment(Analytics.self) private var analytics
    @State private var model: ConversationModel?
    @State private var event: EventDetail?
    @State private var showsMembers = false
    @State private var showsEvent = false
    @State private var groupLink: URL?
    @State private var muteFailed = false
    @State private var privateChat: PrivateChatTarget?

    var body: some View {
        Group {
            if let model {
                switch model.status {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed:
                    ErrorStateView(message: "Check your connection and try again.", retry: { Task { await model.refresh() } })
                case .unavailable:
                    CenteredScrollView {
                        EmptyStateView(systemImage: "lock", title: "Chat unavailable",
                                       message: "You're no longer a member of this event, or its chat has closed.")
                    }
                case .ready:
                    ConversationContent(model: model, event: event, peerName: peerName)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.Colors.background)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button { showsEvent = true } label: {
                    VStack(spacing: 0) {
                        Text(verbatim: peerName ?? event?.title ?? title ?? "")
                            .font(Theme.Fonts.headline)
                            .foregroundStyle(Theme.Colors.textPrimary)
                            .lineLimit(1)
                        if peerName != nil {
                            Text(verbatim: event?.title ?? title ?? "")
                                .font(.caption2)
                                .foregroundStyle(Theme.Colors.textMuted)
                                .lineLimit(1)
                        } else {
                            Text("Event details")
                                .font(.caption2)
                                .foregroundStyle(Theme.Colors.textMuted)
                        }
                    }
                }
                .accessibilityHint(Text("Opens the event"))
            }
            if let model, model.status == .ready, memberID == nil {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { showsMembers = true } label: {
                            Label("Members", systemImage: "person.2")
                        }
                        .disabled(event?.roster == nil)
                        if let url = event?.privateDetails?.externalGroupURL {
                            Button { groupLink = url } label: {
                                Label(ExternalGroupLink.title(url), systemImage: "arrow.up.right.square")
                            }
                        }
                        Button {
                            Task { muteFailed = !(await model.setMuted(!model.muted)) && model.status == .ready }
                        } label: {
                            if model.muted {
                                Label("Unmute chat", systemImage: "bell")
                            } else {
                                Label("Mute chat", systemImage: "bell.slash")
                            }
                        }
                    } label: {
                        Label("Chat options", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
        .externalGroupConfirmation($groupLink)
        .alert(Text("Couldn't change notifications"), isPresented: $muteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and try again.")
        }
        .navigationDestination(isPresented: $showsEvent) {
            EventDetailsView(eventID: eventID)
        }
        .sheet(isPresented: $showsMembers) {
            if let event {
                NavigationStack {
                    ChatMembersView(event: event, myID: session.userID) { member in
                        showsMembers = false
                        // The private chat is keyed by the member, whoever opens it.
                        privateChat = PrivateChatTarget(
                            memberID: event.viewer.isHost ? member.userID : (session.userID ?? ""), name: member.displayName)
                    }
                }
            }
        }
        .navigationDestination(item: $privateChat) { target in
            ConversationView(eventID: eventID, title: event?.title ?? title, memberID: target.memberID, peerName: target.name)
        }
        .task {
            if model == nil {
                let created = ConversationModel(eventID: eventID, memberID: memberID, service: service)
                created.onSendFailed = { [analytics, eventID] in analytics.track(.messageSendFailed, eventID: eventID) }
                model = created
            }
            await reload()
            await model?.loadMuted()
        }
        // Live updates while the screen is open; leaving the screen closes the subscription.
        .task(id: session.userID) {
            guard let userID = session.userID else { return }
            for await signal in realtime.signals(eventID: eventID, userID: userID) {
                guard let model, model.status != .unavailable else { break }
                await model.handle(signal)
            }
        }
        // Its pushes don't show as banners while it is on screen.
        .onAppear { if memberID == nil { NotificationRouter.shared.openChatEventID = eventID } }
        .onDisappear {
            if memberID == nil, NotificationRouter.shared.openChatEventID == eventID {
                NotificationRouter.shared.openChatEventID = nil
            }
        }
        // Signing out or switching accounts leaves nothing of this chat on screen.
        .onChange(of: session.userID) { _, _ in model?.becomeUnavailable() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await reload() } }
        }
        .onChange(of: network.isOnline) { _, online in
            if online { Task { await reload() } }
        }
    }

    private func reload() async {
        guard let model, model.status != .unavailable else { return }
        async let messages: Void = model.refresh()
        async let details: Void = loadEvent()
        _ = await (messages, details)
    }

    private func loadEvent() async {
        do {
            event = try await eventService.event(id: eventID)
        } catch {
            // Offline: the saved title stays. Chat access itself is decided by the chat routes.
        }
    }
}

private struct ConversationContent: View {
    let model: ConversationModel
    let event: EventDetail?
    let peerName: String?
    @State private var draft = ""
    /// The own message whose text the composer is changing.
    @State private var editing: ChatMessage?
    @State private var editFailed = false
    @State private var pendingLink: URL?
    @State private var deleting: ChatMessage?
    @State private var reporting: ReportTarget?
    @State private var failedAction: OutgoingMessage?
    @State private var deleteFailed = false
    @FocusState private var composerFocused: Bool
    @Environment(\.openURL) private var openURL

    private var isHost: Bool { event?.viewer.isHost == true }

    /// Writing stops at the end or a cancellation; the server decides in any case.
    private var readOnly: Bool {
        guard let event else { return false }
        return event.status != .published || event.endAt <= .now
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: Theme.Spacing.small) {
                    header
                    ForEach(ChatTimeline.days(model.messages), id: \.day) { group in
                        DaySeparator(day: group.day)
                        ForEach(Array(group.messages.enumerated()), id: \.element.id) { index, message in
                            MessageRow(message: message,
                                       showsAuthor: index == 0 || group.messages[index - 1].author?.id != message.author?.id
                                           || group.messages[index - 1].kind == .system,
                                       canReact: !readOnly,
                                       onReact: { emoji in Task { await model.react(message, emoji: emoji) } },
                                       onEdit: { startEditing(message) },
                                       onDelete: { deleting = message },
                                       onReport: { reporting = ReportTarget(kind: .message, id: message.id) })
                                .id(message.id)
                        }
                    }
                    ForEach(model.outgoing) { message in
                        OutgoingRow(message: message, error: model.sendErrors[message.id],
                                    onTap: { if message.failed { failedAction = message } })
                            .id(message.id)
                    }
                    Color.clear.frame(height: 1).id(ChatTimeline.bottomID)
                }
                .padding(.horizontal, Theme.Spacing.medium)
                .padding(.vertical, Theme.Spacing.small)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: model.messages.last?.id) { _, _ in scrollToBottom(proxy) }
            .onChange(of: model.outgoing.count) { _, _ in scrollToBottom(proxy) }
        }
        // Links in messages go through the confirmation first.
        .environment(\.openURL, OpenURLAction { url in
            pendingLink = url
            return .handled
        })
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .sheet(item: $reporting) { target in
            NavigationStack { ReportView(target: target) }
        }
        .confirmationDialog(Text("Open external link?"), isPresented: Binding(
            get: { pendingLink != nil }, set: { if !$0 { pendingLink = nil } }),
            titleVisibility: .visible, presenting: pendingLink) { url in
            Button("Open \(url.host() ?? url.absoluteString)") { openURL(url) }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text("This link was posted by a member and leaves SportHop: \(url.absoluteString)")
        }
        .confirmationDialog(Text("Delete this message?"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { message in
            // Only the author can delete for everyone, and only once.
            if message.mine && !message.removed {
                Button("Delete for everyone", role: .destructive) {
                    Task { if !(await model.delete(message)) { deleteFailed = model.status == .ready } }
                }
            }
            Button("Delete for me", role: .destructive) {
                Task { if !(await model.hide(message)) { deleteFailed = model.status == .ready } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { message in
            if message.mine && !message.removed {
                // swiftlint:disable:next line_length
                Text("For everyone: members see that a message was deleted, and anyone who read it may remember it. For me: only you stop seeing it.")
            } else {
                Text("Only you stop seeing it, on all your devices. Others still see it.")
            }
        }
        .confirmationDialog(Text("Message not sent"), isPresented: Binding(
            get: { failedAction != nil }, set: { if !$0 { failedAction = nil } }),
            titleVisibility: .visible, presenting: failedAction) { message in
            Button("Try again") { Task { await model.retry(message.id) } }
            Button("Delete", role: .destructive) { model.discard(message.id) }
            Button("Cancel", role: .cancel) {}
        }
        .alert(Text("Couldn't save the change"), isPresented: $editFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and try again.")
        }
        .alert(Text("Couldn't delete the message"), isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and try again.")
        }
    }

    @ViewBuilder
    private var header: some View {
        if model.hasOlder {
            Button {
                Task { await model.loadOlder() }
            } label: {
                if model.isLoadingOlder { ProgressView() } else { Text("Load earlier messages") }
            }
            .buttonStyle(.secondary)
            .padding(.bottom, Theme.Spacing.small)
        } else if let peerName {
            Label("Only you and \(peerName) see this chat.", systemImage: "lock")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()
        } else {
            Label("Everyone accepted into this event, including players who join later, can read the whole chat history.",
                  systemImage: "info.circle")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()
        }
        if let cachedAt = model.cachedAt {
            Label {
                Text("Saved copy from \(cachedAt.formatted(date: .abbreviated, time: .shortened))")
            } icon: {
                Image(systemName: "icloud.slash")
            }
            .font(Theme.Fonts.caption)
            .foregroundStyle(Theme.Colors.textMuted)
        }
    }

    @ViewBuilder
    private var composer: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
            if readOnly {
                Label(event?.status == .cancelled ? "The event was cancelled. This chat is read-only."
                      : "The event has ended. This chat is read-only.", systemImage: "lock")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
                    .frame(maxWidth: .infinity)
            } else {
                if editing != nil {
                    EditingBanner {
                        editing = nil
                        draft = ""
                    }
                } else if isHost && composerFocused && peerName == nil {
                    Text("Players accepted later will also see what you post here.")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                HStack(alignment: .bottom, spacing: Theme.Spacing.small) {
                    TextField("Message", text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .focused($composerFocused)
                        .padding(.horizontal, Theme.Spacing.small + Theme.Spacing.tiny)
                        .padding(.vertical, Theme.Spacing.small)
                        .background(Theme.Colors.background, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.Colors.border))
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 32))
                    }
                    .disabled(!canSend)
                    .accessibilityLabel(Text("Send"))
                    .frame(minWidth: Theme.minTapTarget, minHeight: Theme.minTapTarget)
                }
                if draft.count > 1800 {
                    Text(verbatim: "\(draft.count)/2000")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(draft.count > 2000 ? Theme.Colors.error : Theme.Colors.textMuted)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.medium)
        .padding(.vertical, Theme.Spacing.small)
        .background(.regularMaterial)
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.count <= 2000
    }

    private func send() {
        guard canSend else { return }
        let text = draft
        draft = ""
        if let message = editing {
            editing = nil
            guard text != message.body else { return }
            Task { if !(await model.edit(message, text: text)) { editFailed = model.status == .ready } }
        } else {
            Task { await model.send(text) }
        }
    }

    private func startEditing(_ message: ChatMessage) {
        editing = message
        draft = message.body ?? ""
        composerFocused = true
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation { proxy.scrollTo(ChatTimeline.bottomID, anchor: .bottom) }
    }
}

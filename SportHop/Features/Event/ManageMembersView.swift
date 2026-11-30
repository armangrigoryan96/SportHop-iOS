import SwiftUI

/// The host's roster tools: open requests (accept or decline), accepted players (remove with a
/// short reason) and, for paid events, a private payment column. Declines carry no reason, and a
/// removal reason stays with the host. Payment marks are the host's word, not bank verification.
/// After the end, a separate Attendance section lets the host mark who came, for seven days.
struct ManageMembersView: View {
    let event: EventDetail
    /// Called after any change, so the event screen reloads too.
    let onChanged: () -> Void

    @Environment(\.membershipService) private var service
    @Environment(AuthSession.self) fileprivate var session
    @Environment(\.eventService) private var eventService
    @State private var requests: JoinRequestList?
    @State private var roster: [EventDetail.Member] = []
    /// Fresh details; the passed-in event may be older (attendance, ended state).
    @State private var detail: EventDetail?
    @State private var payments: [PaymentRecord] = []
    @State private var loadFailed = false
    @State private var busyUserID: String?
    @State private var removing: EventDetail.Member?
    @State private var message: LocalizedStringKey?

    private var isPaid: Bool { event.paymentMode != .free }
    private var current: EventDetail { detail ?? event }
    private var isOver: Bool { current.viewer.action == .ended || current.viewer.action == .cancelled }

    var body: some View {
        List {
            if let requests {
                Section {
                    Text("\(requests.participantCount) of \(requests.capacity) places taken")
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                if !isOver { requestSection(requests) }
                if current.viewer.attendanceOpen == true || roster.contains(where: { ($0.attendance ?? .unknown) != .unknown }) {
                    attendanceSection
                }
                playersSection
                if isPaid { formerPlayersSection }
            } else if loadFailed {
                Section {
                    Text("Check your connection and try again.")
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Players")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $removing) { member in
            NavigationStack {
                RemoveMemberView(name: member.displayName) { reason in
                    await decide(member.userID, .remove, reason: reason)
                }
            }
        }
        .alert(Text("Couldn't save"), isPresented: Binding(
            get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    // MARK: Sections

    @ViewBuilder
    private func requestSection(_ list: JoinRequestList) -> some View {
        Section("Requests") {
            if list.requests.isEmpty {
                Text("No open requests.")
                    .foregroundStyle(Theme.Colors.textMuted)
            }
            ForEach(list.requests) { item in
                RequestRow(item: item, isFull: list.participantCount >= list.capacity, isBusy: busyUserID == item.userID,
                           onAccept: { Task { await decide(item.userID, .accept) } },
                           onDecline: { Task { await decide(item.userID, .decline) } })
            }
        }
    }

    private var playersSection: some View {
        Section {
            ForEach(roster.filter { !$0.isHost }) { member in
                HStack(spacing: Theme.Spacing.small) {
                    NavigationLink { MemberProfileView(userID: member.userID, privateChat: chatLink(member.userID)) } label: {
                        HStack(spacing: Theme.Spacing.small) {
                            MemberAvatar(photoID: member.photoID, name: member.displayName, size: 36)
                            Text(verbatim: member.displayName)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    if isPaid, let record = payments.first(where: { $0.userID == member.userID }) {
                        paymentMenu(record)
                    }
                }
                .swipeActions {
                    if !isOver { Button("Remove", role: .destructive) { removing = member } }
                }
                .contextMenu {
                    if !isOver {
                        Button("Remove from event", systemImage: "person.badge.minus", role: .destructive) { removing = member }
                    }
                }
            }
            if roster.allSatisfy(\.isHost) {
                Text("Nobody has joined yet.")
                    .foregroundStyle(Theme.Colors.textMuted)
            }
        } header: {
            Text("Going")
        } footer: {
            VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                if !isOver { Text("Swipe left to remove a player.") }
                if isPaid {
                    Text("Only you see this payment column. Confirm what you received; SportHop doesn't verify bank transfers.")
                }
            }
        }
    }

    /// Who came, marked by the host. Starts unknown; acceptance alone says nothing about it.
    private var attendanceSection: some View {
        Section {
            ForEach(roster.filter { !$0.isHost }) { member in
                HStack(spacing: Theme.Spacing.small) {
                    MemberAvatar(photoID: member.photoID, name: member.displayName, size: 36)
                    Text(verbatim: member.displayName)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    attendanceMenu(member)
                }
            }
        } header: {
            Text("Attendance")
        } footer: {
            if current.viewer.attendanceOpen == true {
                Text("You can mark who came for 7 days after the event. Only you and the player see it. It doesn't change payments.")
            } else {
                Text("Marking closed 7 days after the event.")
            }
        }
    }

    private func attendanceMenu(_ member: EventDetail.Member) -> some View {
        let status = member.attendance ?? .unknown
        return Menu {
            Button("Attended", systemImage: "checkmark.circle") { Task { await mark(member.userID, .attended) } }
            Button("No-show", systemImage: "xmark.circle") { Task { await mark(member.userID, .noShow) } }
            Button("Not marked", systemImage: "circle.dashed") { Task { await mark(member.userID, .unknown) } }
        } label: {
            Label(Self.attendanceTitle(status), systemImage: Self.attendanceIcon(status))
                .font(Theme.Fonts.caption)
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(status == .unknown ? Theme.Colors.textMuted : Theme.Colors.primary)
        }
        .disabled(busyUserID == member.userID || current.viewer.attendanceOpen != true)
    }

    static func attendanceTitle(_ status: AttendanceStatus) -> LocalizedStringKey {
        switch status {
        case .unknown: "Not marked"
        case .attended: "Attended"
        case .noShow: "No-show"
        }
    }

    static func attendanceIcon(_ status: AttendanceStatus) -> String {
        switch status {
        case .unknown: "circle.dashed"
        case .attended: "checkmark.circle"
        case .noShow: "xmark.circle"
        }
    }

    /// People who left or were removed but have a payment record, so refunds can be settled.
    @ViewBuilder
    private var formerPlayersSection: some View {
        let former = payments.filter { $0.membershipStatus != .accepted }
        if !former.isEmpty {
            Section("Left or removed") {
                ForEach(former) { record in
                    HStack(spacing: Theme.Spacing.small) {
                        MemberAvatar(photoID: record.photoID, name: record.displayName ?? "", size: 36)
                        Text(verbatim: record.displayName ?? "")
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        paymentMenu(record)
                    }
                }
            }
        }
    }

    private func paymentMenu(_ record: PaymentRecord) -> some View {
        Menu {
            Button("Confirmed by organizer", systemImage: "checkmark.seal") {
                Task { await setPayment(record.userID, .hostConfirmed) }
            }
            Button("Unconfirmed", systemImage: "circle.dashed") {
                Task { await setPayment(record.userID, .unconfirmed) }
            }
        } label: {
            Label(Self.hostTitle(record.status), systemImage: MemberPrivateSection.icon(record.status))
                .font(Theme.Fonts.caption)
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(record.status == .hostConfirmed ? Theme.Colors.primary : Theme.Colors.textMuted)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .disabled(busyUserID == record.userID)
    }

    static func hostTitle(_ status: PaymentStatus) -> LocalizedStringKey {
        switch status {
        case .unconfirmed: "Unconfirmed"
        case .participantReported: "Says paid"
        case .hostConfirmed: "Confirmed"
        }
    }

    // MARK: Commands

    private func load() async {
        do {
            async let list = service.requests(eventID: event.id)
            async let detail = eventService.event(id: event.id)
            let records = isPaid ? try await service.payments(eventID: event.id) : []
            requests = try await list
            let fresh = try await detail
            self.detail = fresh
            roster = fresh.roster ?? []
            payments = records
            loadFailed = false
        } catch {
            loadFailed = requests == nil
        }
    }

    private func decide(_ userID: String, _ decision: MemberDecision, reason: String? = nil) async {
        busyUserID = userID
        defer { busyUserID = nil }
        do {
            _ = try await service.decide(eventID: event.id, userID: userID, decision, reason: reason)
        } catch {
            message = MembershipMessages.command(error)
        }
        await load()
        onChanged()
    }

    private func mark(_ userID: String, _ status: AttendanceStatus) async {
        busyUserID = userID
        defer { busyUserID = nil }
        do {
            _ = try await service.markAttendance(eventID: event.id, userID: userID, status)
        } catch {
            message = MembershipMessages.command(error)
        }
        await load()
        onChanged()
    }

    private func setPayment(_ userID: String, _ status: PaymentStatus) async {
        busyUserID = userID
        defer { busyUserID = nil }
        do {
            _ = try await service.setPayment(eventID: event.id, userID: userID, status)
        } catch {
            message = MembershipMessages.command(error)
        }
        await load()
    }
}

/// One request: approved photo and name, About preview, sports, languages and the note.
private struct RequestRow: View {
    let item: JoinRequestList.Item
    let isFull: Bool
    let isBusy: Bool
    let onAccept: () -> Void
    let onDecline: () -> Void
    @Environment(ConfigStore.self) private var configStore
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            NavigationLink { MemberProfileView(userID: item.userID) } label: {
                HStack(spacing: Theme.Spacing.small) {
                    MemberAvatar(photoID: item.photoID, name: item.displayName, size: 44)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: item.displayName)
                            .font(Theme.Fonts.headline)
                        if item.status == .waitlisted {
                            Text("Waitlist")
                                .font(Theme.Fonts.caption)
                                .foregroundStyle(Theme.Colors.textMuted)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            if !item.aboutPreview.isEmpty {
                Text(verbatim: item.aboutPreview)
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
                    .lineLimit(3)
            }
            FlowLayout(spacing: Theme.Spacing.tiny) {
                ForEach(item.sports, id: \.self) { TagLabel(verbatim: sportName($0)) }
                ForEach(item.languages, id: \.self) { TagLabel(verbatim: SpokenLanguages.name($0, locale: locale)) }
            }
            if !item.requestNote.isEmpty {
                Text(verbatim: "“\(item.requestNote)”")
                    .font(Theme.Fonts.body)
            }
            HStack(spacing: Theme.Spacing.small) {
                Button("Accept", action: onAccept)
                    .buttonStyle(.primary)
                    .disabled(isFull || isBusy)
                Button("Decline", role: .destructive, action: onDecline)
                    .buttonStyle(.secondary)
                    .disabled(isBusy)
            }
            if isFull {
                Text("No places left. Accept once someone leaves.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
            }
        }
        .padding(.vertical, Theme.Spacing.tiny)
    }

    private func sportName(_ id: String) -> String {
        configStore.config?.sports.first { $0.id == id }?.names.name(for: locale) ?? id
    }
}

/// Removal needs a short reason. Only the host keeps it; the player just learns they were removed.
private struct RemoveMemberView: View {
    let name: String
    let onRemove: (String) async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var reason = ""
    @State private var isBusy = false

    private static let reasonLimit = CharacterLimit(min: 1, max: 200)
    private var trimmed: String { reason.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                Text("\(name) loses their place, the chat and payment details. The reason stays private to you.")
                    .font(Theme.Fonts.body)
                FormField(label: "Reason", text: $reason, limit: Self.reasonLimit, multiline: true)
                Button(role: .destructive) {
                    Task {
                        isBusy = true
                        await onRemove(trimmed)
                        isBusy = false
                        dismiss()
                    }
                } label: {
                    if isBusy { ProgressView().tint(Theme.Colors.onPrimary) } else { Text("Remove from event") }
                }
                .buttonStyle(.primary)
                .frame(maxWidth: .infinity)
                .disabled(!Self.reasonLimit.isValid(trimmed) || isBusy)
            }
            .padding(Theme.Spacing.large)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle("Remove player")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { dismiss() }
                    .disabled(isBusy)
            }
        }
        .interactiveDismissDisabled(isBusy)
    }
}

extension ManageMembersView {
    /// The host writes privately to a player from their profile (ticket 24).
    fileprivate func chatLink(_ userID: String) -> PrivateChatLink? {
        event.privateChat(with: userID, myID: session.userID)
    }
}

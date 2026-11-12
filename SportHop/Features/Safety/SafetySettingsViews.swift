import SwiftUI

/// Settings → Blocked members. Unblocking doesn't bring anyone back into events.
struct BlockedMembersView: View {
    @Environment(\.safetyService) private var service
    @State private var state: LoadState<[BlockedMember]> = .loading
    @State private var failed = false
    @State private var unblocking: BlockedMember?

    var body: some View {
        LoadStateView(
            state: state,
            retry: { Task { await load() } },
            skeleton: { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) },
            empty: {
                Text("You haven't blocked anyone.")
                    .font(Theme.Fonts.body)
                    .foregroundStyle(Theme.Colors.textMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            },
            content: { members in
                List {
                    Section {
                        ForEach(members) { member in
                            HStack {
                                Text(verbatim: member.displayName)
                                Spacer()
                                Button("Unblock") { unblocking = member }
                                    .buttonStyle(.borderless)
                            }
                        }
                    } footer: {
                        Text("Blocked members can't see your profile, and you don't see their profile or messages.")
                    }
                }
                .scrollContentBackground(.hidden)
            }
        )
        .background(Theme.Colors.background)
        .navigationTitle("Blocked members")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .confirmationDialog(Text("Unblock this member?"), isPresented: Binding(
            get: { unblocking != nil }, set: { if !$0 { unblocking = nil } }),
            titleVisibility: .visible, presenting: unblocking) { member in
            Button("Unblock \(member.displayName)") { Task { await unblock(member) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("You'll see each other's profiles and messages again and can join each other's events.")
        }
        .alert(Text("Couldn't unblock"), isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and try again.")
        }
    }

    private func load() async {
        do {
            let members = try await service.blockedMembers()
            state = members.isEmpty ? .empty : .loaded(members)
        } catch {
            state = .failed(message: "Check your connection and try again.")
        }
    }

    private func unblock(_ member: BlockedMember) async {
        do {
            try await service.unblock(userID: member.userID)
            NotificationCenter.default.post(name: .blocksChanged, object: nil)
            await load()
        } catch {
            failed = true
        }
    }
}

/// Settings → My reports: the member's own reports and where each one is.
struct MyReportsView: View {
    @Environment(\.safetyService) private var service
    @State private var state: LoadState<[Report]> = .loading

    var body: some View {
        LoadStateView(
            state: state,
            retry: { Task { await load() } },
            skeleton: { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) },
            empty: {
                Text("You haven't sent any reports.")
                    .font(Theme.Fonts.body)
                    .foregroundStyle(Theme.Colors.textMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            },
            content: { reports in
                List(reports) { report in
                    VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                        HStack {
                            Text(Self.targetName(report.targetType)).font(Theme.Fonts.headline)
                            Spacer()
                            Text(Self.stateName(report.state))
                                .font(Theme.Fonts.caption)
                                .foregroundStyle(Theme.Colors.textMuted)
                        }
                        Text(report.reason.title).font(Theme.Fonts.body)
                        Text(report.createdAt, format: .dateTime.day().month().year())
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                    }
                }
                .scrollContentBackground(.hidden)
            }
        )
        .background(Theme.Colors.background)
        .navigationTitle("My reports")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            let reports = try await service.myReports()
            state = reports.isEmpty ? .empty : .loaded(reports)
        } catch {
            state = .failed(message: "Check your connection and try again.")
        }
    }

    private static func targetName(_ kind: ReportTarget.Kind) -> LocalizedStringKey {
        switch kind {
        case .user: "Member"
        case .event: "Event"
        case .message: "Message"
        case .photo: "Photo"
        }
    }

    private static func stateName(_ state: Report.State) -> LocalizedStringKey {
        switch state {
        case .open: "Received"
        case .inReview: "In review"
        case .closed: "Closed"
        }
    }
}

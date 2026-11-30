import SwiftUI

/// Ticket 30: the score of an ended game. Everyone sees it once the host entered it; members also
/// see who played on which side. The host enters, corrects or removes it here.
struct EventScoreSection: View {
    let event: EventDetail
    let onChanged: () -> Void
    @State private var editing = false

    private var ended: Bool { event.viewer.action == .ended && event.status != .cancelled }
    private var isHost: Bool { event.viewer.isHost }

    var body: some View {
        if ended, event.score != nil || isHost {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                HStack {
                    Text("Score").font(Theme.Fonts.headline)
                    Spacer(minLength: 0)
                    if isHost, event.score != nil {
                        Button("Edit") { editing = true }
                    }
                }
                if let score = event.score {
                    Text(verbatim: score.text)
                        .font(Theme.Fonts.display.monospacedDigit())
                    if score.winner == nil {
                        Text("Draw").font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textMuted)
                    }
                    side("Side A", ids: score.sideA, won: score.winner == .sideA)
                    side("Side B", ids: score.sideB, won: score.winner == .sideB)
                } else {
                    Text("Enter the result so players see it on the event and in their profiles.")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                    Button("Enter score", systemImage: "trophy") { editing = true }
                        .buttonStyle(.primary)
                }
            }
            .foregroundStyle(Theme.Colors.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
            .sheet(isPresented: $editing) {
                NavigationStack { ScoreEditorView(event: event, onSaved: onChanged) }
            }
        }
    }

    @ViewBuilder
    private func side(_ title: LocalizedStringKey, ids: [String]?, won: Bool) -> some View {
        let names = (ids ?? []).compactMap { id in event.roster?.first { $0.userID == id }?.displayName }
        if !names.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.small) {
                Image(systemName: won ? "trophy.fill" : "person.2")
                    .foregroundStyle(won ? Theme.Colors.success : Theme.Colors.textMuted)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textMuted)
                    Text(verbatim: names.joined(separator: ", ")).font(Theme.Fonts.body)
                }
            }
        }
    }
}

/// The host's score form: sets (racket sports, up to five) or one total, and each player's side.
struct ScoreEditorView: View {
    let event: EventDetail
    let onSaved: () -> Void
    @Environment(\.membershipService) private var service
    @Environment(NetworkMonitor.self) private var network
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [Row]
    /// Player → side; missing means they didn't play.
    @State private var sides: [String: EventScore.Side]
    @State private var isBusy = false
    @State private var message: LocalizedStringKey?
    @State private var confirmsDelete = false

    struct Row: Identifiable {
        let id = UUID()
        var first: String
        var second: String
    }

    init(event: EventDetail, onSaved: @escaping () -> Void) {
        self.event = event
        self.onSaved = onSaved
        let rows = event.score?.sets.map { Row(first: String($0[0]), second: String($0[1])) } ?? [Row(first: "", second: "")]
        _rows = State(initialValue: rows)
        var sides: [String: EventScore.Side] = [:]
        if let score = event.score, score.sideA != nil {
            for id in score.sideA ?? [] { sides[id] = .sideA }
            for id in score.sideB ?? [] { sides[id] = .sideB }
        } else {
            // As on the court: the first half on side A, the rest on side B.
            let players = Self.players(event)
            let half = (players.count + 1) / 2
            for (index, player) in players.enumerated() { sides[player.userID] = index < half ? .sideA : .sideB }
        }
        _sides = State(initialValue: sides)
    }

    private static func players(_ event: EventDetail) -> [EventDetail.Member] {
        (event.roster ?? []).filter { !$0.isHost || event.hostPlays != false }
    }

    private var bySets: Bool { EventScore.bySets(event.sportID) }

    private var sets: [[Int]]? {
        let parsed = rows.map { [Int($0.first), Int($0.second)] }
        guard parsed.allSatisfy({ $0.allSatisfy { $0 != nil && (0...999).contains($0!) } }) else { return nil }
        return parsed.map { $0.compactMap { $0 } }
    }

    private var canSave: Bool {
        sets != nil && sides.values.contains(.sideA) && sides.values.contains(.sideB) && !isBusy && network.isOnline
    }

    var body: some View {
        Form {
            Section {
                ForEach($rows) { $row in
                    HStack {
                        if bySets {
                            Text("Set \((rows.firstIndex { $0.id == row.id } ?? 0) + 1)")
                        } else {
                            Text("Side A – Side B")
                        }
                        Spacer()
                        number($row.first)
                        Text(verbatim: "–")
                        number($row.second)
                    }
                }
                .onDelete(perform: bySets && rows.count > 1 ? { rows.remove(atOffsets: $0) } : nil)
                if bySets && rows.count < 5 {
                    Button("Add set", systemImage: "plus") { rows.append(Row(first: "", second: "")) }
                }
            } header: {
                Text(bySets ? "Sets, side A first" : "Score")
            }
            Section {
                ForEach(Self.players(event)) { player in
                    HStack {
                        Text(verbatim: player.displayName)
                        Spacer()
                        Picker(selection: Binding(get: { sides[player.userID] }, set: { sides[player.userID] = $0 })) {
                            Text(verbatim: "A").tag(EventScore.Side?.some(.sideA))
                            Text(verbatim: "B").tag(EventScore.Side?.some(.sideB))
                            Text(verbatim: "—").tag(EventScore.Side?.none)
                        } label: {
                            Text(verbatim: player.displayName)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 150)
                    }
                }
            } header: {
                Text("Who played on which side")
            } footer: {
                Text("“—” means the player didn't play.")
            }
            if let message {
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Theme.Colors.error)
            }
            if event.score != nil {
                Button("Remove score", role: .destructive) { confirmsDelete = true }
                    .disabled(isBusy || !network.isOnline)
            }
        }
        .navigationTitle("Score")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }.disabled(!canSave)
            }
        }
        .confirmationDialog("Remove the score?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Remove score", role: .destructive) { remove() }
        }
    }

    private func number(_ text: Binding<String>) -> some View {
        TextField(text: text, prompt: Text(verbatim: "0")) { EmptyView() }
            .keyboardType(.numberPad)
            .multilineTextAlignment(.center)
            .frame(width: 52)
            .padding(.vertical, Theme.Spacing.tiny)
            .background(Theme.Colors.secondary, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .onChange(of: text.wrappedValue) { _, value in
                let digits = String(value.filter(\.isNumber).prefix(3))
                if digits != value { text.wrappedValue = digits }
            }
    }

    private func save() {
        guard let sets else { return }
        run {
            _ = try await service.setScore(
                eventID: event.id, sets: sets,
                sideA: sides.filter { $0.value == .sideA }.map(\.key),
                sideB: sides.filter { $0.value == .sideB }.map(\.key))
        }
    }

    private func remove() {
        run { try await service.deleteScore(eventID: event.id) }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        isBusy = true
        message = nil
        Task {
            do {
                try await action()
                onSaved()
                dismiss()
            } catch APIError.validation {
                message = "Check the score and the sides."
            } catch {
                message = MembershipMessages.command(error)
            }
            isBusy = false
        }
    }
}

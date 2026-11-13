import Observation
import SwiftUI

/// People in the Discover city: filters, the paged list and its state. The city comes from
/// Discover, so switching between Events and People keeps it.
@MainActor
@Observable
final class PeopleModel {
    enum Phase: Equatable {
        case idle, loading, loaded
        case failed(LocalizedStringKey)
    }

    private(set) var query: PeopleQuery
    private(set) var items: [PersonSummary] = []
    private(set) var nextCursor: String?
    private(set) var phase: Phase = .idle
    private(set) var isLoadingMore = false

    @ObservationIgnored private let service: PeopleService
    /// Answers for an older query are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadedGeneration = -1

    init(service: PeopleService, cityID: String) {
        self.service = service
        query = PeopleQuery(cityID: cityID)
    }

    func setCity(_ id: String) {
        var next = query
        next.cityID = id
        apply(next)
    }

    /// nil = all sports.
    func selectSport(_ id: String?) {
        var next = query
        next.sportID = id
        apply(next)
    }

    func setLevel(_ level: SkillLevel?) {
        var next = query
        next.level = level
        apply(next)
    }

    func setWhen(_ when: PeopleQuery.When?) {
        var next = query
        next.when = when
        apply(next)
    }

    func clearFilters() {
        apply(PeopleQuery(cityID: query.cityID))
    }

    private func apply(_ next: PeopleQuery) {
        guard next != query else { return }
        query = next
        generation += 1
        Task { await loadIfNeeded() }
    }

    func loadIfNeeded() async {
        guard loadedGeneration != generation else { return }
        await load()
    }

    /// Pull to refresh, retry, a block or a changed own setting.
    func reload() async {
        generation += 1
        await load()
    }

    private func load() async {
        let current = generation
        let query = query
        loadedGeneration = current
        phase = .loading
        do {
            let page = try await service.people(query, cursor: nil)
            guard current == generation else { return }
            items = page.items
            nextCursor = page.nextCursor
            phase = .loaded
        } catch {
            guard current == generation else { return }
            loadedGeneration = -1
            phase = .failed(Self.message(for: error))
        }
    }

    func loadMoreIfNeeded(after item: PersonSummary) async {
        guard item.id == items.last?.id, let cursor = nextCursor, !isLoadingMore else { return }
        let current = generation
        let query = query
        isLoadingMore = true
        defer { isLoadingMore = false }
        guard let page = try? await service.people(query, cursor: cursor), current == generation else { return }
        items += page.items.filter { new in !items.contains { $0.id == new.id } }
        nextCursor = page.nextCursor
    }

    static func message(for error: Error) -> LocalizedStringKey {
        switch error as? APIError {
        case .forbidden: "Finish your profile to see people."
        case .rateLimited: "Too many requests. Wait a minute and try again."
        default: "Check your connection and try again."
        }
    }
}

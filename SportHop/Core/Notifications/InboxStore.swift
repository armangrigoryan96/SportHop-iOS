import Foundation
import Observation

/// The signed-in user's inbox, shared by the Discover bell and the inbox screen. The server keeps
/// read state across devices, so every change goes there and the store follows its answer.
@MainActor
@Observable
final class InboxStore {
    private(set) var items: [InboxItem] = []
    private(set) var unreadCount = 0
    private(set) var nextCursor: String?
    private(set) var loaded = false
    private(set) var failed = false
    private(set) var isLoadingMore = false
    @ObservationIgnored private let service: NotificationService

    init(service: NotificationService) {
        self.service = service
    }

    /// Reloads the first page (and the unread count). Older pages already shown are dropped.
    func refresh() async {
        do {
            let page = try await service.inbox(cursor: nil)
            items = page.items
            nextCursor = page.nextCursor
            unreadCount = page.unreadCount
            loaded = true
            failed = false
        } catch {
            if !loaded { failed = true }
        }
    }

    func loadMore() async {
        guard let cursor = nextCursor, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        guard let page = try? await service.inbox(cursor: cursor) else { return }
        let known = Set(items.map(\.id))
        items += page.items.filter { !known.contains($0.id) }
        nextCursor = page.nextCursor
        unreadCount = page.unreadCount
    }

    /// Shown as read at once; a failed call is retried by the next refresh.
    func markRead(_ item: InboxItem) async {
        guard let index = items.firstIndex(where: { $0.id == item.id }), items[index].isUnread else { return }
        items[index].readAt = .now
        unreadCount = max(unreadCount - 1, 0)
        if let left = try? await service.markRead(ids: [item.id]) { unreadCount = left }
    }

    func markAllRead() async {
        let before = (items, unreadCount)
        for index in items.indices where items[index].isUnread { items[index].readAt = .now }
        unreadCount = 0
        do {
            unreadCount = try await service.markRead(ids: nil)
        } catch {
            (items, unreadCount) = before
        }
    }

    /// Sign-out: nothing of the previous account stays on screen.
    func clear() {
        items = []
        unreadCount = 0
        nextCursor = nil
        loaded = false
        failed = false
    }
}

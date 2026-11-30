import Foundation

/// A message typed here and not stored yet. Kept on disk until sent or discarded, so it survives
/// the app closing; every retry goes back to the server, which rechecks membership.
struct OutgoingMessage: Codable, Equatable, Identifiable, Sendable {
    /// Also the `client_message_id`, so a retry never creates a second copy.
    let id: String
    let text: String
    let createdAt: Date
    var failed: Bool
}

/// The chat list and each conversation as last seen online, in the account's private cache folder
/// (removed on sign-out). A conversation is dropped as soon as access ends.
struct ChatCache: Sendable {
    struct Conversation: Codable, Equatable, Sendable {
        var messages: [ChatMessage]
        var outgoing: [OutgoingMessage]
        var savedAt: Date
    }

    struct List: Codable, Equatable, Sendable {
        let chats: [ChatSummary]
        let savedAt: Date
    }

    /// The newest messages kept per chat.
    static let keptMessages = 100

    var directory: URL = PrivateDataRegistry.privateCacheDirectory.appending(path: "chat")

    private func url(_ name: String) -> URL { directory.appending(path: "\(name).json") }

    func saveList(_ chats: [ChatSummary], at date: Date = .now) {
        write(List(chats: chats, savedAt: date), to: url("chats"))
    }

    func loadList() -> List? { read(url("chats")) }

    func save(_ conversation: Conversation, eventID: String) {
        var trimmed = conversation
        trimmed.messages = Array(conversation.messages.suffix(Self.keptMessages))
        write(trimmed, to: url("event-\(eventID)"))
    }

    func load(eventID: String) -> Conversation? { read(url("event-\(eventID)")) }

    func remove(eventID: String) {
        try? FileManager.default.removeItem(at: url("event-\(eventID)"))
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func write<Value: Encodable>(_ value: Value, to url: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    private func read<Value: Decodable>(_ url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }
}

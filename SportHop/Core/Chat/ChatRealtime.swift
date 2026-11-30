import Foundation
import Realtime
import SwiftUI

/// What realtime tells the app. Payloads never carry text (the server allows content-free
/// columns only), so each signal is a reason to ask the API.
enum ChatSignal: Equatable, Sendable {
    /// A message was posted in this event.
    case message(eventID: String)
    /// A message became a tombstone.
    case removed(eventID: String, messageID: String)
    /// An existing message was edited or got a reaction: reload it.
    case changed(eventID: String, sequence: Int64)
    /// The caller's own membership changed; anything but `accepted` ends chat access.
    case membership(eventID: String, status: String)
    /// The socket came back after a drop: fetch what was missed.
    case reconnected
}

protocol ChatRealtime: Sendable {
    /// Signals for one event's chat, or for every chat the caller can read when `eventID` is nil.
    /// Ending the stream closes the subscription.
    func signals(eventID: String?, userID: String) -> AsyncStream<ChatSignal>
    /// Closes every subscription and the socket (sign-out).
    func disconnect() async
    /// Hands a refreshed session token to the socket.
    func refreshAuth() async
}

struct NoChatRealtime: ChatRealtime {
    func signals(eventID: String?, userID: String) -> AsyncStream<ChatSignal> { AsyncStream { $0.finish() } }
    func disconnect() async {}
    func refreshAuth() async {}
}

/// Supabase Postgres Changes on `messages` and the caller's own `event_memberships`, checked by
/// RLS for every change: a member removed while the socket is open receives nothing more.
final class LiveChatRealtime: ChatRealtime {
    private let client: RealtimeClientV2

    init(supabaseURL: URL, anonKey: String, auth: AuthService) {
        client = RealtimeClientV2(
            url: supabaseURL.appending(path: "realtime/v1"),
            options: RealtimeClientOptions(headers: ["apikey": anonKey], accessToken: { await auth.accessToken() }))
    }

    func signals(eventID: String?, userID: String) -> AsyncStream<ChatSignal> {
        let client = client
        let channel = client.channel("chat:\(eventID ?? "all"):\(UUID().uuidString)")
        return AsyncStream { continuation in
            let task = Task {
                await client.setAuth()
                let messages = channel.postgresChange(
                    AnyAction.self, table: "messages", filter: eventID.map { .eq("event_id", value: $0) })
                let memberships = channel.postgresChange(
                    AnyAction.self, table: "event_memberships", filter: .eq("user_id", value: userID))
                let statuses = channel.statusChange
                do {
                    try await channel.subscribeWithError()
                } catch {
                    continuation.finish()
                    return
                }
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for await action in messages {
                            if let signal = Self.messageSignal(action) { continuation.yield(signal) }
                        }
                    }
                    group.addTask {
                        for await action in memberships {
                            if let signal = Self.membershipSignal(action) { continuation.yield(signal) }
                        }
                    }
                    // The session token refreshes hourly; the socket needs each new one.
                    group.addTask {
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .seconds(300))
                            await client.setAuth()
                        }
                    }
                    group.addTask {
                        var wasSubscribed = false
                        for await status in statuses where status == .subscribed {
                            if wasSubscribed { continuation.yield(.reconnected) }
                            wasSubscribed = true
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                Task { await client.removeChannel(channel) }
            }
        }
    }

    func disconnect() async {
        await client.removeAllChannels()
        client.disconnect()
    }

    func refreshAuth() async {
        await client.setAuth()
    }

    private static func messageSignal(_ action: AnyAction) -> ChatSignal? {
        switch action {
        case .insert(let insert):
            return insert.record["event_id"]?.stringValue.map { .message(eventID: $0) }
        case .update(let update):
            guard let eventID = update.record["event_id"]?.stringValue,
                  let id = update.record["id"]?.stringValue else { return nil }
            if update.record["removed_at"]?.stringValue != nil { return .removed(eventID: eventID, messageID: id) }
            let value = update.record["sequence"]
            if let sequence = value?.intValue.map(Int64.init) ?? value?.doubleValue.map(Int64.init)
                ?? value?.stringValue.flatMap(Int64.init) {
                return .changed(eventID: eventID, sequence: sequence)
            }
            return .message(eventID: eventID)
        case .delete:
            // Purged after the archive closed; the next read answers 404.
            return nil
        }
    }

    private static func membershipSignal(_ action: AnyAction) -> ChatSignal? {
        let record: [String: AnyJSON]
        switch action {
        case .insert(let insert): record = insert.record
        case .update(let update): record = update.record
        case .delete: return nil
        }
        guard let eventID = record["event_id"]?.stringValue, let status = record["status"]?.stringValue else { return nil }
        return .membership(eventID: eventID, status: status)
    }
}

extension AppEnvironment {
    func makeChatRealtime(auth: AuthService) -> ChatRealtime {
        guard let supabaseURL, let supabaseAnonKey, auth is SupabaseAuthService else { return NoChatRealtime() }
        return LiveChatRealtime(supabaseURL: supabaseURL, anonKey: supabaseAnonKey, auth: auth)
    }
}

private struct ChatRealtimeKey: EnvironmentKey {
    static let defaultValue: ChatRealtime = NoChatRealtime()
}

extension EnvironmentValues {
    var chatRealtime: ChatRealtime {
        get { self[ChatRealtimeKey.self] }
        set { self[ChatRealtimeKey.self] = newValue }
    }
}

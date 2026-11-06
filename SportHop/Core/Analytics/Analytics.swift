import Foundation
import Observation
import os

/// Where batches of events are delivered.
protocol AnalyticsSink: Sendable {
    func send(_ events: [AnalyticsEvent]) async throws
}

struct LiveAnalyticsSink: AnalyticsSink {
    let client: APIClient

    func send(_ events: [AnalyticsEvent]) async throws {
        let _: APIEnvelope<IgnoredData> = try await client.post("v1/analytics/events", body: AnalyticsBatch(events: events))
    }
}

/// Used when no backend is configured: logs event names in Debug, sends nothing.
struct LoggingAnalyticsSink: AnalyticsSink {
    private static let logger = Logger(subsystem: "com.sporthop.app", category: "analytics")

    func send(_ events: [AnalyticsEvent]) async throws {
        for event in events {
            Self.logger.debug("analytics \(event.name.rawValue, privacy: .public)")
        }
    }
}

/// Buffers funnel events in memory and sends them in batches. Analytics is best-effort:
/// failures never block the user, and the buffer is capped so it can't grow forever offline.
@MainActor
@Observable
final class Analytics {
    static let batchSize = 20
    static let bufferLimit = 200

    @ObservationIgnored private let sink: AnalyticsSink
    @ObservationIgnored private let appVersion: String
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private(set) var buffer: [AnalyticsEvent] = []
    @ObservationIgnored private var isFlushing = false

    init(
        sink: AnalyticsSink,
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
        now: @escaping () -> Date = Date.init
    ) {
        self.sink = sink
        self.appVersion = appVersion
        self.now = now
    }

    func track(_ name: AnalyticsEventName, cityID: String? = nil, sportID: String? = nil, eventID: String? = nil) {
        let event = AnalyticsEvent(
            name: name, cityID: cityID, sportID: sportID, eventID: eventID,
            appVersion: appVersion, platform: "ios", timestamp: now()
        )
        append([event])
        if buffer.count >= Self.batchSize {
            Task { await flush() }
        }
    }

    /// Sends everything buffered. Call when the app goes to background.
    func flush() async {
        guard !isFlushing, !buffer.isEmpty else { return }
        isFlushing = true
        defer { isFlushing = false }

        let batch = buffer
        buffer.removeAll()
        do {
            try await sink.send(batch)
        } catch {
            // Put the batch back in front of anything tracked meanwhile; retry on next flush.
            buffer = batch + buffer
            trimToLimit()
        }
    }

    private func append(_ events: [AnalyticsEvent]) {
        buffer.append(contentsOf: events)
        trimToLimit()
    }

    /// Drops the oldest events beyond the limit.
    private func trimToLimit() {
        if buffer.count > Self.bufferLimit {
            buffer.removeFirst(buffer.count - Self.bufferLimit)
        }
    }
}

extension AppEnvironment {
    func makeAnalyticsSink(tokenProvider: @escaping APIClient.TokenProvider = { nil }) -> AnalyticsSink {
        guard let apiBaseURL = effectiveAPIBaseURL else { return LoggingAnalyticsSink() }
        return LiveAnalyticsSink(client: APIClient(baseURL: apiBaseURL, tokenProvider: tokenProvider))
    }
}

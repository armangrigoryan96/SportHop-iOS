import SwiftUI

/// Formats event times in the venue's timezone (never the device's),
/// and adds the viewer's local time only when it differs.
enum EventTimeFormatter {
    struct Output: Equatable {
        /// e.g. "Sun 9 Nov, 16:00–17:30 GMT+4"
        let venueLocal: String
        /// e.g. "13:00–14:30" — nil when the viewer is in the venue's timezone offset.
        let viewerLocal: String?
    }

    static func format(
        start: Date,
        end: Date,
        eventTimeZone: TimeZone,
        viewerTimeZone: TimeZone = .current,
        locale: Locale
    ) -> Output {
        let day = Date.FormatStyle(locale: locale, timeZone: eventTimeZone)
            .weekday(.abbreviated).day().month(.abbreviated)
        let venueTime = timeStyle(locale: locale, timeZone: eventTimeZone)
        let zoneName = eventTimeZone.localizedName(for: .shortStandard, locale: locale)
            ?? eventTimeZone.identifier

        let venueLocal = "\(start.formatted(day)), \(start.formatted(venueTime))–\(end.formatted(venueTime)) \(zoneName)"

        let sameOffset = eventTimeZone.secondsFromGMT(for: start) == viewerTimeZone.secondsFromGMT(for: start)
        guard !sameOffset else { return Output(venueLocal: venueLocal, viewerLocal: nil) }

        let viewerTime = timeStyle(locale: locale, timeZone: viewerTimeZone)
        let viewerDay = Date.FormatStyle(locale: locale, timeZone: viewerTimeZone)
            .weekday(.abbreviated).day().month(.abbreviated)
        let crossesDay = start.formatted(day) != start.formatted(viewerDay)
        let viewerStart = crossesDay
            ? "\(start.formatted(viewerDay)), \(start.formatted(viewerTime))"
            : start.formatted(viewerTime)
        return Output(venueLocal: venueLocal, viewerLocal: "\(viewerStart)–\(end.formatted(viewerTime))")
    }

    private static func timeStyle(locale: Locale, timeZone: TimeZone) -> Date.FormatStyle {
        Date.FormatStyle(locale: locale, timeZone: timeZone).hour().minute()
    }
}

/// Event date/time row: venue-local time, plus "Your time" when different.
struct EventTimeLabel: View {
    let start: Date
    let end: Date
    let eventTimeZone: TimeZone
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var viewerTimeZone

    var body: some View {
        let output = EventTimeFormatter.format(
            start: start, end: end,
            eventTimeZone: eventTimeZone, viewerTimeZone: viewerTimeZone,
            locale: locale
        )
        VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
            Text(output.venueLocal)
                .font(Theme.Fonts.headline)
                .foregroundStyle(Theme.Colors.textPrimary)
            if let viewerLocal = output.viewerLocal {
                Text("Your time: \(viewerLocal)")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)
            }
        }
        // Wrap instead of truncating with large text sizes.
        .fixedSize(horizontal: false, vertical: true)
    }
}

#Preview {
    let start = Date(timeIntervalSince1970: 1_762_689_600) // 2025-11-09 12:00 UTC
    VStack(alignment: .leading, spacing: Theme.Spacing.medium) {
        EventTimeLabel(start: start, end: start.addingTimeInterval(5400),
                       eventTimeZone: TimeZone(identifier: "Asia/Tbilisi")!)
            .environment(\.timeZone, TimeZone(identifier: "Asia/Tbilisi")!)
        EventTimeLabel(start: start, end: start.addingTimeInterval(5400),
                       eventTimeZone: TimeZone(identifier: "Asia/Tbilisi")!)
            .environment(\.timeZone, TimeZone(identifier: "Europe/Berlin")!)
    }
    .padding()
}

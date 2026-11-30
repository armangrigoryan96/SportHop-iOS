import CoreLocation
import Foundation

/// One event in Discover results (`GET /v1/events`): list rows, map markers and the preview
/// card. Guests get counts only; `avatars` come for signed-in members.
struct EventSummary: Decodable, Equatable, Identifiable, Sendable {
    /// An accepted member in the preview stack: approved photo if any, and the first initial.
    struct Avatar: Decodable, Equatable, Sendable {
        let photoID: String?
        let initial: String?

        enum CodingKeys: String, CodingKey {
            case photoID = "photo_id"
            case initial
        }
    }

    struct Location: Decodable, Equatable, Sendable {
        let lat: Double
        let lng: Double

        var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lng) }
    }

    let id: String
    let title: String
    let sportID: String
    let cityID: String
    let venueName: String
    let venueAddress: String?
    let location: Location
    let startAt: Date
    let endAt: Date
    /// IANA timezone of the venue; event times are shown in it, never inferred from the device.
    let timezone: String
    let beginnerFriendly: Bool
    let eventLanguages: [String]
    let priceMinor: Int
    let currency: String
    let capacity: Int
    let waitlistEnabled: Bool
    /// Accepted members, host included.
    let participantCount: Int
    let spotsLeft: Int
    let avatars: [Avatar]?

    enum CodingKeys: String, CodingKey {
        case id, title, location, timezone, currency, capacity, avatars
        case sportID = "sport_id"
        case cityID = "city_id"
        case venueName = "venue_name"
        case venueAddress = "venue_address"
        case startAt = "start_at"
        case endAt = "end_at"
        case beginnerFriendly = "beginner_friendly"
        case eventLanguages = "event_languages"
        case priceMinor = "price_minor"
        case waitlistEnabled = "waitlist_enabled"
        case participantCount = "participant_count"
        case spotsLeft = "spots_left"
    }

    var price: Money { Money(minorUnits: priceMinor, currencyCode: currency) }
    var eventTimeZone: TimeZone { TimeZone(identifier: timezone) ?? .gmt }
}

/// Map answer: at most 200 events; `capped` means there are more than shown.
struct EventMapResult: Decodable, Equatable, Sendable {
    let items: [EventSummary]
    let capped: Bool
}

struct EventPage: Equatable, Sendable {
    let items: [EventSummary]
    let nextCursor: String?
}

/// Filters the user applies with Apply/Clear. Shared by the list and the map.
struct EventFilters: Equatable, Sendable {
    enum Price: String, CaseIterable, Sendable {
        case any, free, paid
    }

    static let maxDays = 90
    static let radiusOptions = [2, 5, 10, 25]

    var sportIDs: Set<String> = []
    /// Calendar days (yyyy-MM-dd) in the city's timezone; nil = the next 7 days.
    var fromDay: String?
    var toDay: String?
    var beginnerOnly = false
    var language: String?
    var price: Price = .any
    var availableOnly = false
    /// Kilometers from the user's current location; needs location permission.
    var radiusKm: Int?

    /// How many sheet filters differ from the defaults (sport chips are counted separately).
    var activeCount: Int {
        [fromDay != nil || toDay != nil, beginnerOnly, language != nil, price != .any, availableOnly, radiusKm != nil]
            .filter { $0 }.count
    }
}

/// Map rectangle sent as `bbox`.
struct MapBounds: Equatable, Sendable {
    /// The server accepts at most 60° per side for a search without a city (ticket 20).
    static let maxSpan = 60.0

    let minLat: Double
    let minLng: Double
    let maxLat: Double
    let maxLng: Double

    /// Rectangle around a center, trimmed to what the server accepts.
    init(centerLat: Double, centerLng: Double, latSpan: Double, lngSpan: Double) {
        let halfLat = min(latSpan, Self.maxSpan) / 2
        let halfLng = min(lngSpan, Self.maxSpan) / 2
        minLat = max(centerLat - halfLat, -90)
        maxLat = min(centerLat + halfLat, 90)
        minLng = max(centerLng - halfLng, -180)
        maxLng = min(centerLng + halfLng, 180)
    }

    var centerLat: Double { (minLat + maxLat) / 2 }
    var centerLng: Double { (minLng + maxLng) / 2 }

    /// The same center with each side `factor` times longer, so small pans stay inside.
    func scaled(_ factor: Double) -> MapBounds {
        MapBounds(centerLat: centerLat, centerLng: centerLng,
                  latSpan: (maxLat - minLat) * factor, lngSpan: (maxLng - minLng) * factor)
    }

    /// True when `other` lies inside these bounds, allowing a small margin so tiny drags
    /// and the map's own adjustments don't count as leaving the area.
    func contains(_ other: MapBounds, margin: Double = 0.1) -> Bool {
        let latPad = (maxLat - minLat) * margin
        let lngPad = (maxLng - minLng) * margin
        return other.minLat >= minLat - latPad && other.maxLat <= maxLat + latPad
            && other.minLng >= minLng - lngPad && other.maxLng <= maxLng + lngPad
    }
}

/// Everything one search sends. List and map use the same query; only `view` and the cursor
/// differ, so both show the same events.
struct EventQuery: Equatable, Sendable {
    enum View: String, Sendable {
        case list, map
    }

    /// The map area searched; Discover always has one. There is no city: the map decides (ticket 20).
    var filters = EventFilters()
    var bounds: MapBounds?
    /// Current location for the distance filter; used for this query only, never stored.
    var near: EventSummary.Location?

    func queryItems(view: View, cursor: String? = nil) -> [URLQueryItem] {
        var items: [URLQueryItem] = []
        if let from = filters.fromDay { items.append(.init(name: "from", value: from)) }
        if let until = filters.toDay { items.append(.init(name: "to", value: until)) }
        if !filters.sportIDs.isEmpty { items.append(.init(name: "sport", value: filters.sportIDs.sorted().joined(separator: ","))) }
        if let language = filters.language { items.append(.init(name: "language", value: language)) }
        if filters.beginnerOnly { items.append(.init(name: "beginner", value: "true")) }
        if filters.price != .any { items.append(.init(name: "price", value: filters.price.rawValue)) }
        if filters.availableOnly { items.append(.init(name: "available", value: "true")) }
        // Distance from the user wins over the map rectangle; the server takes only one.
        if let near, let radius = filters.radiusKm {
            items.append(.init(name: "lat", value: String(near.lat)))
            items.append(.init(name: "lng", value: String(near.lng)))
            items.append(.init(name: "radius_km", value: String(radius)))
        } else if let bounds {
            items.append(.init(name: "bbox", value: [bounds.minLat, bounds.minLng, bounds.maxLat, bounds.maxLng]
                .map { String($0) }.joined(separator: ",")))
        }
        items.append(.init(name: "view", value: view.rawValue))
        if let cursor { items.append(.init(name: "cursor", value: cursor)) }
        return items
    }
}

/// yyyy-MM-dd for a picked calendar day, as the user saw it in the date picker.
enum DayFormat {
    static func string(from date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func date(from string: String, calendar: Calendar = .current) -> Date? {
        let parts = string.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}

/// SF Symbol for a sport's map marker.
enum SportSymbol {
    static func name(for sportID: String) -> String {
        switch sportID {
        case "football": "soccerball"
        case "tennis", "padel": "tennis.racket"
        case "basketball": "basketball.fill"
        case "volleyball": "volleyball.fill"
        case "badminton": "figure.badminton"
        case "table_tennis": "figure.table.tennis"
        case "running": "figure.run"
        default: "sportscourt.fill"
        }
    }
}

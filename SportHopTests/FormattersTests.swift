import Foundation
@testable import SportHop
import Testing

struct PriceFormatterTests {
    private let en = Locale(identifier: "en_US")

    @Test func freeHasNoPriceString() {
        #expect(PriceFormatter.string(for: Money(minorUnits: 0, currencyCode: "GEL"), locale: en) == nil)
    }

    @Test(arguments: ["GEL", "AMD", "RUB"])
    func launchCurrenciesUseTwoMinorDigits(code: String) {
        #expect(PriceFormatter.fractionDigits(for: code) == 2)
    }

    @Test func wholeAmountDropsZeroFraction() throws {
        let text = try #require(PriceFormatter.string(for: Money(minorUnits: 2_000, currencyCode: "GEL"), locale: en))
        #expect(text.contains("20"))
        #expect(!text.contains("20.00"))
    }

    @Test func fractionalAmountKeepsMinorUnits() throws {
        let text = try #require(PriceFormatter.string(for: Money(minorUnits: 2_050, currencyCode: "GEL"), locale: en))
        #expect(text.contains("20.5"))
    }
}

struct EventTimeFormatterTests {
    private let tbilisi = TimeZone(identifier: "Asia/Tbilisi")!
    private let berlin = TimeZone(identifier: "Europe/Berlin")!
    private let en = Locale(identifier: "en_GB")
    // 2026-11-08 12:00 UTC = 16:00 in Tbilisi (UTC+4), 13:00 in Berlin (UTC+1)
    private let start = Date(timeIntervalSince1970: 1_794_139_200)
    private var end: Date { start.addingTimeInterval(90 * 60) }

    @Test func showsVenueLocalTimeRegardlessOfDevice() {
        let output = EventTimeFormatter.format(start: start, end: end, eventTimeZone: tbilisi,
                                               viewerTimeZone: berlin, locale: en)
        #expect(output.venueLocal.contains("16:00–17:30"))
    }

    @Test func addsViewerTimeOnlyWhenDifferent() {
        let away = EventTimeFormatter.format(start: start, end: end, eventTimeZone: tbilisi,
                                             viewerTimeZone: berlin, locale: en)
        #expect(away.viewerLocal == "13:00–14:30")

        let local = EventTimeFormatter.format(start: start, end: end, eventTimeZone: tbilisi,
                                              viewerTimeZone: tbilisi, locale: en)
        #expect(local.viewerLocal == nil)
    }

    @Test func sameInstantForViewersInDifferentTimezones() {
        let fromBerlin = EventTimeFormatter.format(start: start, end: end, eventTimeZone: tbilisi,
                                                   viewerTimeZone: berlin, locale: en)
        let fromTokyo = EventTimeFormatter.format(start: start, end: end, eventTimeZone: tbilisi,
                                                  viewerTimeZone: TimeZone(identifier: "Asia/Tokyo")!, locale: en)
        #expect(fromBerlin.venueLocal == fromTokyo.venueLocal)
    }
}

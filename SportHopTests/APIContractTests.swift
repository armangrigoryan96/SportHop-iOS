import Foundation
@testable import SportHop
import Testing

/// Decodes the JSON examples in docs/api — the contract shared with the backend.
struct APIContractTests {
    private func exampleConfig() throws -> AppConfig {
        let bundle = Bundle(for: BundleToken.self)
        let url = try #require(bundle.url(forResource: "v1-config.example", withExtension: "json"))
        return try APIClient.decoder.decode(APIEnvelope<AppConfig>.self, from: Data(contentsOf: url)).data
    }

    @Test func configExampleMatchesHandoffDefaults() throws {
        let config = try exampleConfig()

        #expect(config.cities.map(\.id) == ["tbilisi", "yerevan", "moscow"])
        let tbilisi = try #require(config.cities.first)
        #expect(tbilisi.timezone == "Asia/Tbilisi")
        #expect(tbilisi.timeZone != nil)
        #expect(tbilisi.currency == "GEL")
        #expect(tbilisi.countryCode == "GE")

        #expect(config.sports.count == 8)
        #expect(config.supportedUiLanguages == ["en", "ru"])
    }

    @Test func featureFlagNamesKeepSnakeCase() throws {
        let config = try exampleConfig()
        #expect(config.isEnabled("event_creation"))
        #expect(!config.isEnabled("unknown_flag"))
    }

    @Test func disabledCitiesAreNotBrowsable() throws {
        let config = try exampleConfig()
        #expect(config.browsableCities.map(\.id) == ["tbilisi", "yerevan"])
    }

    @Test func localizedNamesFallBackToEnglish() throws {
        let config = try exampleConfig()
        let football = try #require(config.sports.first)
        #expect(football.names.name(for: Locale(identifier: "ru")) == "Футбол")
        #expect(football.names.name(for: Locale(identifier: "ka")) == "Football")
    }

    @Test func mockServiceReturnsTheContractExample() async throws {
        let mock = try await MockConfigService(delay: .zero).fetchConfig()
        #expect(mock == (try exampleConfig()))
    }
}

private final class BundleToken {}

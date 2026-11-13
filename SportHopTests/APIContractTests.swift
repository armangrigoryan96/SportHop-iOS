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

    @Test func supportEmailDecodesAndMailHasVersionAndUserID() throws {
        let config = try exampleConfig()
        #expect(config.supportEmail == "support@example.com")
        let mail = SupportMail(email: "support@example.com", userID: "u-1", appVersion: "1.2", build: "34")
        let components = try #require(mail.mailURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        #expect(components.scheme == "mailto")
        #expect(components.path == "support@example.com")
        let body = try #require(components.queryItems?.first { $0.name == "body" }?.value)
        #expect(body.contains("App version: 1.2 (34)"))
        #expect(body.contains("User ID: u-1"))
        let gmail = try #require(mail.gmailURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        #expect(gmail.scheme == "googlegmail")
        #expect(gmail.queryItems?.first { $0.name == "to" }?.value == "support@example.com")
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

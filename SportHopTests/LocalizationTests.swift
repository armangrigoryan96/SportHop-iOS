import Foundation
@testable import SportHop
import Testing

struct AppLanguageTests {
    private let system = Locale(identifier: "en_GE")

    @Test func systemKeepsDeviceLocale() {
        #expect(AppLanguage.system.locale(system: system) == system)
    }

    @Test func explicitLanguageOverridesLanguageButKeepsRegion() {
        let russian = AppLanguage.russian.locale(system: system)
        #expect(russian.language.languageCode == .russian)
        #expect(russian.region == .init("GE"))
    }
}

struct LocalizationTests {
    private func bundle(_ language: String) throws -> Bundle {
        let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    @Test(arguments: ["Discover", "My events", "Chat", "Profile", "Sign in", "Try again"])
    func russianTranslationExists(key: String) throws {
        let ru = try bundle("ru").localizedString(forKey: key, value: nil, table: nil)
        #expect(ru != key)
    }

    @Test func russianPluralsUseCorrectForms() throws {
        let format = try bundle("ru").localizedString(forKey: "%lld spots left", value: nil, table: nil)
        let ru = Locale(identifier: "ru")
        #expect(String(format: format, locale: ru, 1) == "Осталось 1 место")
        #expect(String(format: format, locale: ru, 3) == "Осталось 3 места")
        #expect(String(format: format, locale: ru, 5) == "Осталось 5 мест")
    }
}

import Foundation

/// UI language chosen inside the app (supported UI languages for v1: EN, RU).
/// Spoken languages on a profile are a separate field.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case english = "en"
    case russian = "ru"

    static let storageKey = "appLanguage"

    var id: String { rawValue }

    /// Locale to inject into the SwiftUI environment. Changing the environment
    /// locale re-renders text in place without recreating views, so form input survives.
    func locale(system: Locale = .autoupdatingCurrent) -> Locale {
        switch self {
        case .system:
            return system
        case .english, .russian:
            // Keep the user's region (currency/number conventions), swap the language.
            var components = Locale.Components(locale: system)
            components.languageComponents.languageCode = Locale.LanguageCode(rawValue)
            components.languageComponents.script = nil
            return Locale(components: components)
        }
    }
}

import Foundation

/// Build-time environment from Config/*.xcconfig (via Info.plist).
/// Only public values live here — no service credentials in the app bundle.
struct AppEnvironment: Equatable {
    enum Name: String {
        case dev, staging, production
    }

    let name: Name
    /// Base URL of the `api` Edge Function (…/functions/v1/api). Nil when not configured yet.
    let apiBaseURL: URL?
    /// Supabase project URL and public anon key for Supabase Auth. Nil when not configured.
    var supabaseURL: URL?
    var supabaseAnonKey: String?
    /// Google OAuth iOS client ID. Nil hides "Continue with Google" outside Debug mock mode.
    var googleClientID: String?
    /// Requires the Sign in with Apple entitlement (paid Apple Developer team).
    var isAppleSignInEnabled = false

    static let current: AppEnvironment = {
        let configured = AppEnvironment(infoDictionary: Bundle.main.infoDictionary ?? [:])
        #if DEBUG
        // UI tests pass `-mockBackend YES` to sign in with the built-in mock, not a real project.
        if UserDefaults.standard.bool(forKey: "mockBackend") {
            return AppEnvironment(name: configured.name, apiBaseURL: nil)
        }
        #endif
        return configured
    }()

    init(name: Name, apiBaseURL: URL?) {
        self.name = name
        self.apiBaseURL = apiBaseURL
    }

    init(infoDictionary: [String: Any]) {
        func value(_ key: String) -> String? {
            let raw = (infoDictionary[key] as? String ?? "").trimmingCharacters(in: .whitespaces)
            return raw.isEmpty ? nil : raw
        }
        name = value("AppEnvironment").flatMap(Name.init(rawValue:)) ?? .dev
        apiBaseURL = value("APIBaseURL").flatMap(URL.init(string:))
        supabaseURL = value("SupabaseURL").flatMap(URL.init(string:))
        supabaseAnonKey = value("SupabaseAnonKey")
        googleClientID = value("GoogleClientID")
        isAppleSignInEnabled = value("SignInWithAppleEnabled") == "YES"
    }

    /// True when sign-in uses the built-in mock instead of a Supabase project (Debug only).
    var usesMockAuth: Bool {
        #if DEBUG
        supabaseURL == nil || supabaseAnonKey == nil
        #else
        false
        #endif
    }
}

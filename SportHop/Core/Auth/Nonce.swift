import CryptoKit
import Foundation

/// Nonce for Google/Apple ID tokens: the provider gets the SHA-256 hash, Supabase Auth gets
/// the raw value and checks that the token was issued for this sign-in attempt.
struct Nonce {
    let raw: String

    init(raw: String = Nonce.random()) {
        self.raw = raw
    }

    var sha256: String {
        SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func random(length: Int = 32) -> String {
        let charset = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in charset.randomElement(using: &generator)! })
    }
}

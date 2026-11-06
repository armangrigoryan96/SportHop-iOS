import AuthenticationServices
import GoogleSignIn
import SwiftUI

/// Native Google sign-in. Requests only the basic profile and email (the SDK default);
/// never contacts or calendar.
@MainActor
enum GoogleSignInFlow {
    static func configure(clientID: String?) {
        guard let clientID else { return }
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID)
    }

    static func credential() async throws -> ProviderCredential {
        guard GIDSignIn.sharedInstance.configuration != nil,
              let presenter = UIApplication.shared.topViewController else {
            throw AuthFailure.providerUnavailable
        }
        let nonce = Nonce()
        do {
            let result = try await GIDSignIn.sharedInstance.signIn(
                withPresenting: presenter, hint: nil, additionalScopes: nil, nonce: nonce.sha256)
            guard let idToken = result.user.idToken?.tokenString else { throw AuthFailure.unknown }
            return ProviderCredential(method: .google, idToken: idToken,
                                      accessToken: result.user.accessToken.tokenString, rawNonce: nonce.raw)
        } catch let error as NSError where error.domain == kGIDSignInErrorDomain {
            throw error.code == GIDSignInError.canceled.rawValue ? AuthFailure.cancelled : AuthFailure.unknown
        } catch let error as URLError {
            throw error.code == .notConnectedToInternet ? AuthFailure.offline : AuthFailure.unknown
        }
    }

    /// Clears the Google SDK's own cached account on sign-out.
    static func signOut() {
        GIDSignIn.sharedInstance.signOut()
    }
}

/// Native Sign in with Apple, used with SwiftUI's `SignInWithAppleButton`.
enum AppleSignInFlow {
    static func configure(_ request: ASAuthorizationAppleIDRequest, nonce: Nonce) {
        request.requestedScopes = [.fullName, .email]
        request.nonce = nonce.sha256
    }

    static func credential(from result: Result<ASAuthorization, Error>, nonce: Nonce) throws -> ProviderCredential {
        switch result {
        case .success(let authorization):
            guard let apple = authorization.credential as? ASAuthorizationAppleIDCredential,
                  let tokenData = apple.identityToken,
                  let idToken = String(data: tokenData, encoding: .utf8) else {
                throw AuthFailure.unknown
            }
            // Apple sends the name only the first time; nil later must not erase it.
            let name = apple.fullName.map { PersonNameComponentsFormatter().string(from: $0) }
            return ProviderCredential(method: .apple, idToken: idToken, rawNonce: nonce.raw,
                                      fullName: name?.isEmpty == false ? name : nil)
        case .failure(let error):
            switch (error as? ASAuthorizationError)?.code {
            case .canceled: throw AuthFailure.cancelled
            case .unknown, .notHandled: throw AuthFailure.providerUnavailable
            default: throw AuthFailure.unknown
            }
        }
    }
}

extension UIApplication {
    /// Top-most view controller of the key window, for SDKs that present their own UI.
    var topViewController: UIViewController? {
        let window = connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

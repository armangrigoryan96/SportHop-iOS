import AuthenticationServices
import SwiftUI

/// Linked sign-in methods. Linking needs proof of ownership (the provider's own sign-in)
/// from a recently authenticated session; the last method can't be removed.
struct SignInMethodsView: View {
    @Environment(AuthSession.self) private var session

    var environment = AppEnvironment.current
    @State private var methods: [SignInMethod] = []
    @State private var appleNonce = Nonce()
    @State private var isWorking = false
    @State private var error: LocalizedStringKey?

    var body: some View {
        List {
            Section {
                ForEach(SignInMethod.allCases, id: \.self) { method in
                    row(method)
                }
            } footer: {
                Text("To link a method, sign in with it here. We never merge accounts just because the email matches.")
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Theme.Colors.error)
            }
        }
        .disabled(isWorking)
        .navigationTitle("Sign-in methods")
        .task { await load() }
    }

    @ViewBuilder
    private func row(_ method: SignInMethod) -> some View {
        let isLinked = methods.contains(method)
        HStack {
            Label(title(method), systemImage: icon(method))
            Spacer()
            if isLinked {
                if methods.count > 1 {
                    Button("Remove", role: .destructive) { Task { await unlink(method) } }
                        .buttonStyle(.borderless)
                } else {
                    Text("Only method").foregroundStyle(Theme.Colors.textMuted)
                }
            } else if method == .apple, environment.isAppleSignInEnabled {
                SignInWithAppleButton(.continue) { request in
                    appleNonce = Nonce()
                    AppleSignInFlow.configure(request, nonce: appleNonce)
                } onCompletion: { result in
                    let nonce = appleNonce
                    Task { await link { try AppleSignInFlow.credential(from: result, nonce: nonce) } }
                }
                .frame(width: 140, height: 36)
            } else if method == .google, environment.googleClientID != nil || environment.usesMockAuth {
                Button("Link") {
                    Task {
                        await link {
                            if environment.usesMockAuth {
                                return ProviderCredential(method: .google, idToken: "mock", rawNonce: Nonce().raw)
                            }
                            return try await GoogleSignInFlow.credential()
                        }
                    }
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func title(_ method: SignInMethod) -> LocalizedStringKey {
        switch method {
        case .google: "Google"
        case .apple: "Apple"
        case .email: "Email code"
        }
    }

    private func icon(_ method: SignInMethod) -> String {
        switch method {
        case .google: "g.circle"
        case .apple: "apple.logo"
        case .email: "envelope"
        }
    }

    private func load() async {
        await perform { methods = try await session.auth.currentMethods() }
    }

    private func link(_ credential: @escaping () async throws -> ProviderCredential) async {
        await perform {
            // Server checks the sign-in is recent before any provider is linked.
            try await session.meService.checkCanLinkProvider()
            methods = try await session.auth.link(try await credential())
        }
    }

    private func unlink(_ method: SignInMethod) async {
        await perform { methods = try await session.auth.unlink(method) }
    }

    private func perform(_ work: () async throws -> Void) async {
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await work()
        } catch {
            self.error = AuthMessages.message(for: error)
        }
    }
}

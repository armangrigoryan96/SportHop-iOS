import AuthenticationServices
import SwiftUI

/// Sign-in choices: Google, Apple (native) and an email code as fallback.
/// One account per person: whichever method is used first creates it.
struct SignInView: View {
    @Environment(AuthSession.self) private var session
    @Environment(Analytics.self) private var analytics

    var environment = AppEnvironment.current
    @State private var appleNonce = Nonce()
    @State private var isWorking = false
    @State private var error: LocalizedStringKey?

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.medium) {
                Text("Sign in to continue")
                    .font(Theme.Fonts.title)
                Text("Browse freely as a guest. Hosting, joining and chat need an account.")
                    .foregroundStyle(Theme.Colors.textMuted)

                if session.notice == .sessionExpired {
                    Label("Your session has expired. Sign in again to continue.", systemImage: "clock.arrow.circlepath")
                        .font(Theme.Fonts.caption)
                        .padding(Theme.Spacing.small + Theme.Spacing.tiny)
                        .frame(maxWidth: .infinity)
                        .background(Theme.Colors.secondary, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                }

                VStack(spacing: Theme.Spacing.small) {
                    if environment.googleClientID != nil || environment.usesMockAuth {
                        Button {
                            Task { await signInWithGoogle() }
                        } label: {
                            Label("Continue with Google", systemImage: "g.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.primary)
                    }

                    if environment.isAppleSignInEnabled {
                        SignInWithAppleButton(.continue) { request in
                            appleNonce = Nonce()
                            AppleSignInFlow.configure(request, nonce: appleNonce)
                        } onCompletion: { result in
                            Task { await signInWithApple(result) }
                        }
                        .signInWithAppleButtonStyle(.black)
                        .frame(height: Theme.minTapTarget + Theme.Spacing.small)
                        .clipShape(Capsule())
                    } else if environment.usesMockAuth {
                        Button {
                            Task { await signInWithMock(.apple) }
                        } label: {
                            Label("Continue with Apple", systemImage: "apple.logo")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.primary)
                    }

                    NavigationLink {
                        EmailCodeView()
                    } label: {
                        Label("Continue with email", systemImage: "envelope")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.secondary)
                }
                .disabled(isWorking)

                if isWorking {
                    ProgressView()
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.error)
                }

                #if DEBUG
                if environment.usesMockAuth {
                    Button("Continue as test user") {
                        Task { await signInAsTestUser() }
                    }
                    .buttonStyle(.secondary)
                }
                #endif
            }
            .multilineTextAlignment(.center)
            .padding(Theme.Spacing.large)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
    }

    private func signInWithGoogle() async {
        #if DEBUG
        if environment.usesMockAuth {
            await signInWithMock(.google)
            return
        }
        #endif
        await run { try await session.signIn(with: try await GoogleSignInFlow.credential()) }
    }

    private func signInWithApple(_ result: Result<ASAuthorization, Error>) async {
        let nonce = appleNonce
        await run { try await session.signIn(with: try AppleSignInFlow.credential(from: result, nonce: nonce)) }
    }

    private func signInWithMock(_ method: SignInMethod) async {
        await run {
            try await session.signIn(with: ProviderCredential(method: method, idToken: "mock", rawNonce: Nonce().raw))
        }
    }

    #if DEBUG
    private func signInAsTestUser() async {
        guard let mock = session.meService as? MockMeService else { return }
        await mock.seed(MockMeService.readyAccount(id: "mock-google-user"))
        await signInWithMock(.google)
    }
    #endif

    private func run(_ attempt: () async throws -> Void) async {
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await attempt()
            analytics.track(.signInCompleted)
        } catch {
            self.error = AuthMessages.message(for: error)
        }
    }
}

/// Email fallback: a 6-digit code sent by Supabase Auth.
struct EmailCodeView: View {
    @Environment(AuthSession.self) private var session
    @Environment(Analytics.self) private var analytics

    @State private var email = ""
    @State private var code = ""
    @State private var sentTo: String?
    @State private var isWorking = false
    @State private var error: LocalizedStringKey?
    @State private var resendAvailableAt = Date.distantPast

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.medium) {
                if let sentTo {
                    Text("Enter the 6-digit code we sent to \(sentTo).")
                    FormField(label: "Code", text: $code)
                        .textContentType(.oneTimeCode)
                        .keyboardType(.numberPad)
                    Button("Sign in") { Task { await verify(email: sentTo) } }
                        .buttonStyle(.primary)
                        .accessibilityIdentifier("verifyEmailCode")
                        .disabled(isWorking || code.count != 6)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let wait = Int(resendAvailableAt.timeIntervalSince(context.date).rounded(.up))
                        Button(wait > 0 ? "Resend code in \(wait) s" : "Resend code") {
                            Task { await send(to: sentTo) }
                        }
                        .disabled(isWorking || wait > 0)
                    }
                    Button("Use a different email") {
                        self.sentTo = nil
                        code = ""
                        error = nil
                    }
                    #if DEBUG
                    if AppEnvironment.current.usesMockAuth {
                        Text(verbatim: "Test codes: 123456 (valid), 000000 (expired)")
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                    }
                    #endif
                } else {
                    Text("We'll email you a code. No password needed.")
                    FormField(label: "Email", text: $email)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Send code") { Task { await send(to: email.trimmingCharacters(in: .whitespaces)) } }
                        .buttonStyle(.primary)
                        .disabled(isWorking || !email.contains("@"))
                }

                if isWorking { ProgressView() }
                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.error)
                }
            }
            .padding(Theme.Spacing.large)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle("Email sign-in")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func send(to address: String) async {
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await session.sendEmailCode(to: address)
            sentTo = address
            code = ""
            resendAvailableAt = .now.addingTimeInterval(60)
        } catch {
            self.error = AuthMessages.message(for: error)
        }
    }

    private func verify(email: String) async {
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await session.verifyEmailCode(code, email: email)
            analytics.track(.signInCompleted)
        } catch {
            self.error = AuthMessages.message(for: error)
        }
    }
}

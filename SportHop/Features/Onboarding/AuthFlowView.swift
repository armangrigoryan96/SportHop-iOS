import SwiftUI

/// Sheet shown by `ProtectedActionGate`: sign-in, then whichever onboarding step the server
/// says is next, then back to the action the user started. Closing it keeps the user signed
/// in; unfinished onboarding resumes next time.
struct AuthFlowView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ProtectedActionGate.self) private var gate

    var body: some View {
        NavigationStack {
            content
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { gate.cancel() }
                    }
                }
        }
        // A new step starts a fresh stack (e.g. the email screen pushed during sign-in).
        .id(stepID)
        .onChange(of: session.me) { gate.resume() }
        .onChange(of: session.state) { gate.resume() }
    }

    private var stepID: String {
        guard session.isSignedIn else { return "sign-in" }
        return session.me.map { "\($0.onboarding.nextStep)" } ?? "loading"
    }

    @ViewBuilder
    private var content: some View {
        if !session.isSignedIn {
            SignInView()
        } else if let me = session.me {
            switch me.onboarding.nextStep {
            case .blocked: AgeBlockedView()
            case .ageGate: AgeGateView(mode: .ageGate)
            case .consentUpdate: AgeGateView(mode: .consentUpdate)
            case .profile: ProfileBasicsStep(me: me)
            case .photos: PhotosStep(me: me)
            case .about: AboutStep(me: me)
            case .done:
                if let action = gate.pendingAction, action.needsParticipation, !me.participation.ready {
                    ReadinessView(me: me)
                } else {
                    ProgressView().task { gate.resume() }
                }
            }
        } else if let error = session.meError {
            ErrorStateView(message: AuthMessages.message(for: error)) {
                Task { await session.refreshMe() }
            }
            .background(Theme.Colors.background)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.Colors.background)
                .task { await session.refreshMe() }
        }
    }
}

/// Onboarding finished, but joining/hosting still needs a photo (one in review is enough).
struct ReadinessView: View {
    @Environment(ProtectedActionGate.self) private var gate
    let me: Me

    private var photoRejected: Bool { me.photos.contains { $0.reviewStatus == .rejected } }

    var body: some View {
        CenteredScrollView {
            VStack(spacing: Theme.Spacing.medium) {
                Image(systemName: photoRejected ? "exclamationmark.triangle" : "person.crop.square.badge.camera")
                    .font(.system(size: 44))
                    .foregroundStyle(Theme.Colors.primary)
                    .accessibilityHidden(true)
                if photoRejected {
                    Text("Your photo wasn't approved")
                        .font(Theme.Fonts.title)
                    Text("""
                        Add another photo in your profile to join or host events. \
                        It should clearly show you and follow the community guidelines.
                        """)
                        .foregroundStyle(Theme.Colors.textMuted)
                } else {
                    Text("Add a photo to join or host")
                        .font(Theme.Fonts.title)
                    Text("To keep games safe, joining and hosting need a profile photo. Others see it once a moderator approves it.")
                        .foregroundStyle(Theme.Colors.textMuted)
                }
                Button("OK") { gate.cancel() }
                    .buttonStyle(.primary)
            }
            .multilineTextAlignment(.center)
            .padding(Theme.Spacing.large)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
    }
}

/// Under 18: the account can't be activated. Browsing as a guest stays possible.
struct AgeBlockedView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ProtectedActionGate.self) private var gate

    var body: some View {
        CenteredScrollView {
            VStack(spacing: Theme.Spacing.medium) {
                Image(systemName: "person.badge.shield.checkmark")
                    .font(.system(size: 44))
                    .foregroundStyle(Theme.Colors.primary)
                    .accessibilityHidden(true)
                Text("SportHop is for adults")
                    .font(Theme.Fonts.title)
                Text("You need to be 18 or older to create a SportHop profile. You can still browse events as a guest.")
                    .foregroundStyle(Theme.Colors.textMuted)
                Button("Sign out") {
                    Task {
                        await session.signOut()
                        gate.cancel()
                    }
                }
                .buttonStyle(.primary)
            }
            .multilineTextAlignment(.center)
            .padding(Theme.Spacing.large)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
    }
}

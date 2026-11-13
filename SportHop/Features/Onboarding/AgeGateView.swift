import SwiftUI

/// Private date of birth, 18+ confirmation, terms/privacy acceptance and community guidelines,
/// all before any profile is created. `consentUpdate` asks only for re-acceptance of new versions.
struct AgeGateView: View {
    enum Mode {
        case ageGate
        case consentUpdate
    }

    @Environment(AuthSession.self) private var session
    @Environment(ConfigStore.self) private var configStore

    let mode: Mode
    @State private var dateOfBirth = Calendar.current.date(byAdding: .year, value: -25, to: .now) ?? .now
    @State private var pickedDate = false
    @State private var confirmsAdult = false
    @State private var acceptsTerms = false
    @State private var readGuidelines = false
    @State private var isSaving = false
    @State private var error: LocalizedStringKey?

    private var canContinue: Bool {
        acceptsTerms && readGuidelines && (mode == .consentUpdate || (pickedDate && confirmsAdult))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                if mode == .ageGate {
                    Text("Before you start")
                        .font(Theme.Fonts.title)
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        DatePicker("Date of birth", selection: $dateOfBirth,
                                   in: Self.earliestBirthDate...Date.now, displayedComponents: .date)
                            .font(Theme.Fonts.headline)
                            .onChange(of: dateOfBirth) { pickedDate = true }
                        Label("Private. Other members never see your date of birth.", systemImage: "lock")
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textMuted)
                    }
                    Toggle("I confirm I am 18 or older", isOn: $confirmsAdult)
                } else {
                    Text("We've updated our terms")
                        .font(Theme.Fonts.title)
                    Text("Please review and accept them to keep using SportHop.")
                        .foregroundStyle(Theme.Colors.textMuted)
                }

                if let documents = configStore.config?.legalDocuments {
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        if let terms = documents["terms"] { Link("Terms of Service", destination: terms.url) }
                        if let privacy = documents["privacy"] { Link("Privacy Policy", destination: privacy.url) }
                    }
                    Toggle("I agree to the Terms of Service and Privacy Policy", isOn: $acceptsTerms)

                    CommunityGuidelinesSummary(url: documents["guidelines"]?.url)
                    Toggle("I've read the community guidelines", isOn: $readGuidelines)
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.error)
                }
            }
            .padding(Theme.Spacing.large)
        }
        .safeAreaInset(edge: .bottom) {
            Button("Continue") { Task { await submit() } }
                .buttonStyle(.primary)
                .frame(maxWidth: .infinity)
                .disabled(!canContinue || isSaving)
                .padding(.vertical, Theme.Spacing.small)
                .background(Theme.Colors.background)
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .task {
            if configStore.config == nil { await configStore.load() }
        }
    }

    private static let earliestBirthDate = Calendar.current.date(from: DateComponents(year: 1900, month: 1, day: 1)) ?? .distantPast

    private func submit() async {
        guard let versions = configStore.config?.legalVersions else {
            error = "Couldn't load the terms. Check your connection and try again."
            return
        }
        isSaving = true
        error = nil
        defer { isSaving = false }
        let patch: OnboardingPatch = mode == .ageGate
            ? .ageGate(dateOfBirth: dateOfBirth, versions: versions, calendar: .current)
            : .consent(versions)
        do {
            try await session.updateOnboarding(patch)
        } catch APIError.forbidden("AGE_REQUIREMENT_NOT_MET") {
            // The flow switches to the blocked screen.
        } catch APIError.validation(_, let fields) where fields.keys.contains(where: { $0.hasSuffix("_version") }) {
            error = "The terms have just been updated. Please review them again."
            await configStore.load()
        } catch {
            self.error = AuthMessages.message(for: error)
        }
    }
}

/// Short version of the community guidelines, shown before the profile is activated.
struct CommunityGuidelinesSummary: View {
    let url: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text("Community guidelines")
                .font(Theme.Fonts.headline)
            VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                Label("Be respectful and welcoming to every level", systemImage: "hand.wave")
                Label("Show up, or cancel early if you can't", systemImage: "calendar.badge.checkmark")
                Label("Meet at public venues", systemImage: "mappin.and.ellipse")
                Label("No harassment, hate or unwanted contact", systemImage: "nosign")
                Label("Report anything that feels unsafe", systemImage: "flag")
            }
            .font(Theme.Fonts.caption)
            if let url {
                Link("Read the full guidelines", destination: url)
                    .font(Theme.Fonts.caption)
            }
        }
        .padding(Theme.Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Colors.secondary, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
    }
}

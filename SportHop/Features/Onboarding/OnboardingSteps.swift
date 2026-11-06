import SwiftUI

/// Mandatory profile: display name, home city, at least one sport and spoken language.
struct ProfileBasicsStep: View {
    @Environment(AuthSession.self) private var session
    @Environment(ConfigStore.self) private var configStore
    @Environment(\.locale) private var locale

    let me: Me
    @State private var displayName = ""
    @State private var homeCityID: String?
    @State private var sports: Set<String> = []
    @State private var languages: Set<String> = []
    @State private var fieldErrors: [String: String] = [:]
    @State private var error: LocalizedStringKey?
    @State private var isSaving = false

    private static let nameLimit = CharacterLimit(min: 2, max: 40)

    private var canContinue: Bool {
        Self.nameLimit.isValid(displayName.trimmingCharacters(in: .whitespaces))
            && homeCityID != nil && !sports.isEmpty && !languages.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                OnboardingHeader(title: "Tell players about you", step: 1)

                FormField(label: "Display name", text: $displayName, limit: Self.nameLimit,
                          error: AuthMessages.fieldMessage(fieldErrors["display_name"]))
                    .textContentType(.givenName)

                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    Text("Home city").font(Theme.Fonts.headline)
                    FlowLayout {
                        ForEach(configStore.config?.browsableCities ?? []) { city in
                            SportChip(verbatim: city.names.name(for: locale), isSelected: homeCityID == city.id) {
                                homeCityID = city.id
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    Text("Sports you play").font(Theme.Fonts.headline)
                    FlowLayout {
                        ForEach(configStore.config?.sports ?? []) { sport in
                            SportChip(verbatim: sport.names.name(for: locale), isSelected: sports.contains(sport.id)) {
                                toggle(sport.id, in: &sports, max: 8)
                            }
                        }
                    }
                    fieldError("sports")
                }

                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    Text("Languages you speak").font(Theme.Fonts.headline)
                    FlowLayout {
                        ForEach(SpokenLanguages.codes, id: \.self) { code in
                            SportChip(verbatim: SpokenLanguages.name(code, locale: locale), isSelected: languages.contains(code)) {
                                toggle(code, in: &languages, max: 10)
                            }
                        }
                    }
                    fieldError("languages")
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Color.red)
                }

                Button("Continue") { Task { await save() } }
                    .buttonStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .disabled(!canContinue || isSaving)
            }
            .padding(Theme.Spacing.large)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .onAppear(perform: prefill)
        .task {
            if configStore.config == nil { await configStore.load() }
        }
    }

    @ViewBuilder
    private func fieldError(_ field: String) -> some View {
        if let message = AuthMessages.fieldMessage(fieldErrors[field]) {
            Label(message, systemImage: "exclamationmark.circle")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Color.red)
        }
    }

    private func prefill() {
        guard displayName.isEmpty else { return }
        displayName = me.profile.displayName ?? me.suggestedDisplayName ?? ""
        homeCityID = me.profile.homeCityID
        sports = Set(me.profile.sports)
        languages = Set(me.profile.languages)
        if languages.isEmpty, let code = locale.language.languageCode?.identifier, SpokenLanguages.codes.contains(code) {
            languages = [code]
        }
    }

    private func toggle(_ value: String, in set: inout Set<String>, max: Int) {
        if set.contains(value) {
            set.remove(value)
        } else if set.count < max {
            set.insert(value)
        }
    }

    private func save() async {
        isSaving = true
        error = nil
        fieldErrors = [:]
        defer { isSaving = false }
        var patch = OnboardingPatch()
        patch.displayName = displayName.trimmingCharacters(in: .whitespaces)
        patch.homeCityID = homeCityID
        patch.sports = sports.sorted()
        patch.languages = languages.sorted()
        do {
            try await session.updateOnboarding(patch)
        } catch APIError.validation(_, let fields) {
            fieldErrors = fields
        } catch {
            self.error = AuthMessages.message(for: error)
        }
    }
}

/// Optional: three photo slots. Joining and hosting need one approved photo.
/// Upload, crop and review arrive with the profile screens (SC-03).
struct PhotosStep: View {
    @Environment(AuthSession.self) private var session
    let me: Me
    @State private var error: LocalizedStringKey?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                OnboardingHeader(title: "Add photos", step: 2)
                Text(
                    // swiftlint:disable:next line_length
                    "Add up to three photos. You need one approved photo to join or host events. A moderator checks new photos before others can see them."
                )
                    .foregroundStyle(Theme.Colors.textMuted)

                HStack(spacing: Theme.Spacing.small) {
                    ForEach(1...3, id: \.self) { slot in
                        PhotoSlotView(photo: me.photos.first { $0.slot == slot })
                    }
                }

                Text("Photo upload is coming in the next update.")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textMuted)

                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Color.red)
                }

                Button("Skip for now") { Task { await skip() } }
                    .buttonStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
            .padding(Theme.Spacing.large)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
    }

    private func skip() async {
        do {
            try await session.updateOnboarding(OnboardingPatch(skipSteps: ["photos"]))
        } catch {
            self.error = AuthMessages.message(for: error)
        }
    }
}

struct PhotoSlotView: View {
    let photo: Me.Photo?

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.control)
            .fill(Theme.Colors.secondary)
            .aspectRatio(3 / 4, contentMode: .fit)
            .overlay {
                VStack(spacing: Theme.Spacing.tiny) {
                    Image(systemName: icon)
                        .font(.title2)
                    if let status {
                        Text(status)
                            .font(Theme.Fonts.caption)
                    }
                }
                .foregroundStyle(Theme.Colors.primary)
            }
            .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch photo?.reviewStatus {
        case nil: "plus"
        case .pending: "hourglass"
        case .approved: "checkmark.circle"
        case .rejected: "exclamationmark.triangle"
        }
    }

    private var status: LocalizedStringKey? {
        switch photo?.reviewStatus {
        case nil: nil
        case .pending: "In review"
        case .approved: "Approved"
        case .rejected: "Not approved"
        }
    }
}

/// Optional: About me and self-reported countries played.
struct AboutStep: View {
    @Environment(AuthSession.self) private var session
    let me: Me
    @State private var about = ""
    @State private var countries: Set<String> = []
    @State private var showCountries = false
    @State private var error: LocalizedStringKey?
    @State private var isSaving = false

    private static let aboutLimit = CharacterLimit(min: 0, max: 500)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                OnboardingHeader(title: "About you", step: 3)

                FormField(label: "About me", text: $about, limit: Self.aboutLimit, multiline: true)

                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    NavigationLink {
                        CountryPickerView(selection: $countries)
                    } label: {
                        HStack {
                            Text("Countries I've played in")
                            Spacer()
                            Text(verbatim: "\(countries.count)")
                                .foregroundStyle(Theme.Colors.textMuted)
                            Image(systemName: "chevron.right")
                        }
                        .font(Theme.Fonts.headline)
                    }
                    Text("Added by you. This isn't verified and isn't your nationality.")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                    Toggle("Show on my profile", isOn: $showCountries)
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Color.red)
                }

                VStack(spacing: Theme.Spacing.small) {
                    Button("Continue") { Task { await save() } }
                        .buttonStyle(.primary)
                        .disabled(!Self.aboutLimit.isValid(about) || isSaving)
                    Button("Skip for now") {
                        Task { await submit(OnboardingPatch(skipSteps: ["about", "countries_played"])) }
                    }
                    .buttonStyle(.secondary)
                    .disabled(isSaving)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(Theme.Spacing.large)
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .onAppear {
            about = me.profile.about
            countries = Set(me.profile.countriesPlayed)
            showCountries = me.profile.showCountriesPlayed
        }
    }

    private func save() async {
        var patch = OnboardingPatch()
        patch.about = about.trimmingCharacters(in: .whitespacesAndNewlines)
        patch.countriesPlayed = countries.sorted()
        patch.showCountriesPlayed = showCountries
        // An empty About me counts as skipped so onboarding doesn't ask again.
        if patch.about?.isEmpty == true { patch.skipSteps = ["about"] }
        await submit(patch)
    }

    private func submit(_ patch: OnboardingPatch) async {
        isSaving = true
        error = nil
        defer { isSaving = false }
        do {
            try await session.updateOnboarding(patch)
        } catch {
            self.error = AuthMessages.message(for: error)
        }
    }
}

/// Searchable multi-select of ISO countries by localized name.
struct CountryPickerView: View {
    @Environment(\.locale) private var locale
    @Binding var selection: Set<String>
    @State private var query = ""

    private var countries: [(code: String, name: String)] {
        Locale.Region.isoRegions
            .map(\.identifier)
            .filter { $0.count == 2 && $0.allSatisfy(\.isLetter) }
            .compactMap { code in locale.localizedString(forRegionCode: code).map { (code, $0) } }
            .filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        List(countries, id: \.code) { country in
            Button {
                if selection.contains(country.code) {
                    selection.remove(country.code)
                } else if selection.count < 50 {
                    selection.insert(country.code)
                }
            } label: {
                HStack {
                    Text(verbatim: country.name)
                    Spacer()
                    if selection.contains(country.code) {
                        Image(systemName: "checkmark").foregroundStyle(Theme.Colors.primary)
                    }
                }
            }
            .foregroundStyle(Theme.Colors.textPrimary)
            .accessibilityAddTraits(selection.contains(country.code) ? .isSelected : [])
        }
        .searchable(text: $query)
        .navigationTitle("Countries I've played in")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct OnboardingHeader: View {
    let title: LocalizedStringKey
    let step: Int

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
            Text("Step \(step) of 3")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textMuted)
            Text(title)
                .font(Theme.Fonts.title)
        }
    }
}

/// Spoken languages offered in onboarding (ISO 639-1), shown in the UI language.
enum SpokenLanguages {
    static let codes = ["en", "ru", "ka", "hy", "uk", "de", "fr", "es", "it", "tr", "ar", "fa", "he", "pt", "pl", "zh"]

    static func name(_ code: String, locale: Locale) -> String {
        (locale.localizedString(forLanguageCode: code) ?? code).localizedCapitalized
    }
}

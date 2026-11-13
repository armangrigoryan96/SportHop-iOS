import SwiftUI

/// Edit profile: photos save immediately; the other fields save together with Save.
/// Limits match the server's (which stays the source of truth).
struct EditProfileView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ConfigStore.self) private var configStore
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss

    let me: Me
    @State private var displayName = ""
    @State private var homeCityID: String?
    @State private var neighborhood = ""
    @State private var sports: Set<String> = []
    @State private var levels: [String: SkillLevel] = [:]
    @State private var languages: Set<String> = []
    @State private var about = ""
    @State private var countries: Set<String> = []
    @State private var showCountries = false
    @State private var fieldErrors: [String: String] = [:]
    @State private var error: LocalizedStringKey?
    @State private var isSaving = false
    @State private var didPrefill = false

    private static let nameLimit = CharacterLimit(min: 2, max: 40)
    private static let neighborhoodLimit = CharacterLimit(min: 0, max: 60)
    private static let aboutLimit = CharacterLimit(min: 0, max: 500)

    private var canSave: Bool {
        Self.nameLimit.isValid(displayName.trimmingCharacters(in: .whitespaces))
            && Self.neighborhoodLimit.isValid(neighborhood) && Self.aboutLimit.isValid(about)
            && homeCityID != nil && !sports.isEmpty && !languages.isEmpty && !isSaving
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    Text("Photos").font(Theme.Fonts.headline)
                    PhotoSlotsEditor(photos: session.me?.photos ?? me.photos)
                    Text("The first photo is your main photo.")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.textMuted)
                }

                FormField(label: "Display name", text: $displayName, limit: Self.nameLimit,
                          error: AuthMessages.fieldMessage(fieldErrors["display_name"]))
                    .textContentType(.givenName)

                chips("Home city", error: "home_city_id") {
                    ForEach(configStore.config?.browsableCities ?? []) { city in
                        SportChip(verbatim: city.names.name(for: locale), isSelected: homeCityID == city.id) {
                            homeCityID = city.id
                        }
                    }
                }

                FormField(label: "Neighborhood (optional)", text: $neighborhood, limit: Self.neighborhoodLimit,
                          error: AuthMessages.fieldMessage(fieldErrors["neighborhood"]))

                chips("Sports you play", error: "sports") {
                    ForEach(configStore.config?.sports ?? []) { sport in
                        SportChip(verbatim: sport.names.name(for: locale), isSelected: sports.contains(sport.id)) {
                            toggle(sport.id, in: &sports, max: 8)
                        }
                    }
                }

                skillLevels

                chips("Languages you speak", error: "languages") {
                    ForEach(SpokenLanguages.codes, id: \.self) { code in
                        SportChip(verbatim: SpokenLanguages.name(code, locale: locale), isSelected: languages.contains(code)) {
                            toggle(code, in: &languages, max: 10)
                        }
                    }
                }

                FormField(label: "About me", text: $about, limit: Self.aboutLimit,
                          error: AuthMessages.fieldMessage(fieldErrors["about"]), multiline: true)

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
                        .foregroundStyle(Theme.Colors.error)
                }
            }
            .padding(Theme.Spacing.large)
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle("Edit profile")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isSaving {
                    ProgressView()
                } else {
                    Button("Save") { Task { await save() } }
                        .disabled(!canSave)
                }
            }
        }
        .onAppear(perform: prefill)
        .task { if configStore.config == nil { await configStore.load() } }
    }

    /// One level per chosen sport; optional, shown in People and on the profile.
    @ViewBuilder
    private var skillLevels: some View {
        let chosen = (configStore.config?.sports ?? []).filter { sports.contains($0.id) }
        if !chosen.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Text("Your level").font(Theme.Fonts.headline)
                ForEach(chosen) { sport in
                    Picker(selection: Binding(get: { levels[sport.id] }, set: { levels[sport.id] = $0 })) {
                        Text("Not set").tag(SkillLevel?.none)
                        ForEach(SkillLevel.allCases, id: \.self) { level in
                            Text(level.title).tag(Optional(level))
                        }
                    } label: {
                        Text(verbatim: sport.names.name(for: locale))
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func chips<Content: View>(_ title: LocalizedStringKey, error field: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text(title).font(Theme.Fonts.headline)
            FlowLayout { content() }
            if let message = AuthMessages.fieldMessage(fieldErrors[field]) {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.error)
            }
        }
    }

    private func prefill() {
        guard !didPrefill else { return }
        didPrefill = true
        displayName = me.profile.displayName ?? ""
        homeCityID = me.profile.homeCityID
        neighborhood = me.profile.neighborhood ?? ""
        sports = Set(me.profile.sports)
        levels = Dictionary(uniqueKeysWithValues: me.profile.sports.compactMap { id in
            me.profile.skillLevel(for: id).map { (id, $0) }
        })
        languages = Set(me.profile.languages)
        about = me.profile.about
        countries = Set(me.profile.countriesPlayed)
        showCountries = me.profile.showCountriesPlayed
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
        patch.neighborhood = neighborhood.trimmingCharacters(in: .whitespaces)
        patch.sports = sports.sorted()
        patch.skillLevels = Dictionary(uniqueKeysWithValues: sports.map { ($0, levels[$0]) })
        patch.languages = languages.sorted()
        patch.about = about.trimmingCharacters(in: .whitespacesAndNewlines)
        patch.countriesPlayed = countries.sorted()
        patch.showCountriesPlayed = showCountries
        do {
            try await session.updateProfile(patch)
            dismiss()
        } catch APIError.validation(_, let fields) {
            fieldErrors = fields
            error = "Some fields need attention."
        } catch {
            self.error = AuthMessages.message(for: error)
        }
    }
}

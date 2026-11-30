import SwiftUI

/// "Show me in Who's in town": on by default, in the home city. A stay in another city (with
/// optional dates) lists you there instead. Explains what others see; saves with Save.
struct PeopleSettingsView: View {
    @Environment(AuthSession.self) private var session
    @Environment(ConfigStore.self) private var configStore
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var visible = true
    @State private var isAway = false
    @State private var cityID: String?
    @State private var arrivesLater = false
    @State private var from = Date.now
    @State private var hasUntil = false
    @State private var until = Date.now.addingTimeInterval(7 * 86_400)
    @State private var didPrefill = false
    @State private var isSaving = false
    @State private var error: LocalizedStringKey?

    private var homeCityID: String? { session.me?.profile.homeCityID }
    private var cities: [City] { (configStore.config?.browsableCities ?? []).filter { $0.id != homeCityID } }

    var body: some View {
        Form {
            Section {
                Toggle("Show me in Who's in town", isOn: $visible)
            } footer: {
                // swiftlint:disable:next line_length
                Text("Signed-in members in your city will see your first name, main photo, sports and levels, your dates there and the start of your About. Never your exact location. Blocked members never see you.")
            }

            if visible {
                Section {
                    Toggle("I'm in another city", isOn: $isAway)
                    if isAway {
                        Picker("City", selection: $cityID) {
                            ForEach(cities) { city in
                                Text(verbatim: city.names.name(for: locale)).tag(Optional(city.id))
                            }
                        }
                        Toggle("I'm arriving later", isOn: $arrivesLater)
                        if arrivesLater {
                            DatePicker("Arriving", selection: $from, in: Date.now..., displayedComponents: .date)
                        }
                        Toggle("Set a leaving date", isOn: $hasUntil)
                        if hasUntil {
                            DatePicker("Here until", selection: $until, in: (arrivesLater ? from : .now)..., displayedComponents: .date)
                        }
                    }
                } footer: {
                    Text("Otherwise you're shown in your home city. After the leaving date you're back home.")
                }
            }

            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(Theme.Colors.error)
                }
            }
        }
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .scrollContentBackground(.hidden)
        .background(Theme.Colors.background)
        .navigationTitle("Who's in town")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isSaving {
                    ProgressView()
                } else {
                    Button("Save") { Task { await save() } }
                        .disabled(visible && isAway && cityID == nil)
                }
            }
        }
        .onAppear(perform: prefill)
        .onChange(of: isAway) { _, away in
            if away && cityID == nil { cityID = cities.first?.id }
        }
        .task { if configStore.config == nil { await configStore.load() } }
    }

    private func prefill() {
        guard !didPrefill, let me = session.me else { return }
        didPrefill = true
        let setting = me.people ?? .shown
        visible = setting.visible
        cityID = setting.cityID.flatMap { $0 == me.profile.homeCityID ? nil : $0 }
        isAway = cityID != nil
        if let day = setting.from.flatMap(Self.localDate), day > .now {
            arrivesLater = true
            from = day
        }
        if let day = setting.until.flatMap(Self.localDate) {
            hasUntil = true
            until = day
        }
    }

    private func save() async {
        isSaving = true
        error = nil
        defer { isSaving = false }
        let calendar = Calendar.current
        let away = visible && isAway
        let setting = PeopleSetting(
            visible: visible,
            cityID: away ? cityID : nil,
            from: away && arrivesLater ? OnboardingPatch.formatDate(from, calendar: calendar) : nil,
            until: away && hasUntil ? OnboardingPatch.formatDate(until, calendar: calendar) : nil)
        do {
            try await session.updatePeople(setting)
            NotificationCenter.default.post(name: .peopleSettingChanged, object: nil)
            dismiss()
        } catch APIError.validation {
            error = "Check the city and dates."
        } catch {
            self.error = AuthMessages.message(for: error)
        }
    }

    /// `yyyy-MM-dd` as a date at local noon, so the picker shows the same day.
    private static func localDate(_ value: String) -> Date? {
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }
}

extension Notification.Name {
    /// Own People setting saved; Discover reloads the list.
    static let peopleSettingChanged = Notification.Name("peopleSettingChanged")
}

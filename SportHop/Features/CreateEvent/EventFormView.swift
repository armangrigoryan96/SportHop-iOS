import SwiftUI

/// What happened when the form closed, so the opener can react (e.g. open the published event).
enum EventFormResult: Equatable {
    case closed
    case saved
    case published(eventID: String)
    case deleted
}

/// Create a new event, continue a draft, or edit a published one. Drafts are saved on the server;
/// publishing goes through a preview and an explicit confirmation. The server checks every rule
/// (times against its own clock, limits, locked fields); the form only helps get them right.
struct EventFormView: View {
    @Environment(\.hostEventService) private var service
    @Environment(PushRegistrar.self) private var registrar
    @Environment(ConfigStore.self) private var configStore
    @Environment(AuthSession.self) private var session
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss

    /// Nil for a new event.
    @State private var event: HostEvent?
    let onFinish: (EventFormResult) -> Void

    @State private var draft = EventDraft()
    /// What the server last confirmed; the form is "dirty" when it differs.
    @State private var savedDraft: EventDraft?
    /// One key for this screen, so a retried first save never creates two drafts.
    @State private var createKey = UUID()
    @State private var priceText = ""
    @State private var fieldErrors: [String: String] = [:]
    @State private var message: LocalizedStringKey?
    @State private var isBusy = false
    @State private var didPrefill = false
    @State private var isPickingVenue = false
    @State private var isShowingPreview = false
    @State private var isConfirmingClose = false
    @State private var isConfirmingDelete = false

    init(event: HostEvent? = nil, onFinish: @escaping (EventFormResult) -> Void) {
        _event = State(initialValue: event)
        self.onFinish = onFinish
    }

    private var isPublished: Bool { event.map { !$0.isDraft } ?? false }
    private var locked: Bool { event?.locked ?? false }
    private var isDirty: Bool { savedDraft != draft }
    private var cities: [City] { (configStore.config?.cities ?? []).filter(\.publishingEnabled) }
    private var city: City? { cities.first { $0.id == draft.cityID } }
    private var timeZone: TimeZone { city?.timeZone ?? event?.eventTimeZone ?? .current }
    private var currency: String { city?.currency ?? event?.currency ?? "GEL" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.large) {
                EventFormFields(draft: $draft, priceText: $priceText, isPickingVenue: $isPickingVenue,
                                event: event, fieldErrors: fieldErrors)
                if let message {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.Colors.error)
                }
                bottomButton
            }
            .padding(Theme.Spacing.large)
        }
        .scrollDismissesKeyboard(.interactively)
        .tint(Theme.Colors.primary)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .navigationTitle(event == nil ? "New event" : (isPublished ? "Edit event" : "Edit draft"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .interactiveDismissDisabled(isDirty || isBusy)
        .sheet(isPresented: $isPickingVenue) {
            if let city {
                NavigationStack {
                    VenuePickerView(city: city, cities: cities, current: draft.venue) { draft.venue = $0 }
                }
            }
        }
        .navigationDestination(isPresented: $isShowingPreview) {
            if let event {
                EventPreviewView(event: event, cityName: city?.names.name(for: locale), publish: publish)
            }
        }
        .confirmationDialog("Save your changes?", isPresented: $isConfirmingClose, titleVisibility: .visible) {
            if !isPublished {
                Button("Save draft") { Task { await saveAndClose() } }
            }
            Button("Discard changes", role: .destructive) { finish(.closed) }
        }
        .confirmationDialog("Delete this draft?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete draft", role: .destructive) { Task { await deleteDraft() } }
        }
        .onAppear(perform: prefill)
        .task { if configStore.config == nil { await configStore.load(); prefill() } }
        // No city picker (ticket 20): the event belongs to the city around its place.
        .onChange(of: draft.venue) { _, venue in
            guard let venue, let placeCity = City.nearest(to: venue.lat, venue.lng, in: cities, within: City.eventRadiusMeters),
                  placeCity.id != draft.cityID else { return }
            // Keep the clock time the host picked when the time zone changes with the city.
            if let start = draft.startAt, let old = city?.timeZone, let new = placeCity.timeZone {
                draft.startAt = start.addingTimeInterval(TimeInterval(old.secondsFromGMT(for: start) - new.secondsFromGMT(for: start)))
            }
            draft.cityID = placeCity.id
        }
        .onChange(of: currency) { _, currency in draft.priceMinor = PriceInput.minorUnits(from: priceText, currency: currency) }
        .onChange(of: priceText) { _, text in draft.priceMinor = PriceInput.minorUnits(from: text, currency: currency) }
    }

    @ViewBuilder
    private var bottomButton: some View {
        if isPublished {
            Button("Save changes") { Task { await saveAndClose() } }
                .buttonStyle(.primary)
                .frame(maxWidth: .infinity)
                .disabled(isBusy || !isDirty)
        } else {
            Button("Preview and publish") { Task { await preview() } }
                .buttonStyle(.primary)
                .frame(maxWidth: .infinity)
                .disabled(isBusy)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        // The number pad has no return key, so every keyboard gets a way to close it.
        ToolbarItemGroup(placement: .keyboard) {
            Spacer()
            Button("Done") {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
        ToolbarItem(placement: .cancellationAction) {
            Button("Close") {
                if isDirty { isConfirmingClose = true } else { finish(.closed) }
            }
            .disabled(isBusy)
        }
        ToolbarItem(placement: .confirmationAction) {
            if isBusy {
                ProgressView()
            } else if !isPublished {
                Menu {
                    Button("Save draft", systemImage: "tray.and.arrow.down") { Task { await saveAndClose() } }
                    if event != nil {
                        Button("Delete draft", systemImage: "trash", role: .destructive) { isConfirmingDelete = true }
                    }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
    }

    // MARK: - Actions

    private func prefill() {
        guard !didPrefill, configStore.config != nil else { return }
        didPrefill = true
        if let event {
            draft = EventDraft(event)
            savedDraft = draft
        } else {
            let profile = session.me?.profile
            draft.cityID = cities.first { $0.id == profile?.homeCityID }?.id ?? cities.first?.id
            draft.sportID = profile?.sports.first
            draft.languages = Array((profile?.languages ?? []).prefix(EventDraft.maxLanguages))
            draft.startAt = EventDraft.defaultStart(in: timeZone)
        }
        priceText = PriceInput.text(from: draft.priceMinor, currency: currency)
    }

    /// Saves to the server: creates the draft the first time, updates it afterwards.
    @discardableResult
    private func save() async -> HostEvent? {
        isBusy = true
        message = nil
        defer { isBusy = false }
        do {
            let saved = if let event {
                try await service.update(id: event.id, draft, expectedVersion: event.version)
            } else {
                try await service.create(draft, idempotencyKey: createKey)
            }
            event = saved
            savedDraft = draft
            fieldErrors = [:]
            return saved
        } catch APIError.validation(_, let fields) {
            fieldErrors = fields
            message = EventMessages.command(APIError.validation(code: "", fieldErrors: fields))
        } catch APIError.conflict(let code) where code == "EVENT_LOCKED" {
            message = EventMessages.command(APIError.conflict(code: code))
            // Reload so the lock shows on the right fields.
            if let id = event?.id, let fresh = try? await service.editable(id: id) { event = fresh }
        } catch {
            message = EventMessages.command(error)
        }
        return nil
    }

    private func saveAndClose() async {
        if await save() != nil { finish(.saved) }
    }

    private func preview() async {
        if isDirty || event == nil {
            guard await save() != nil else { return }
        }
        isShowingPreview = true
    }

    /// Called from the preview after the host confirms. Returns an error to show there, if any.
    private func publish() async -> LocalizedStringKey? {
        guard let event else { return nil }
        do {
            let published = try await service.publish(id: event.id, expectedVersion: event.version)
            finish(.published(eventID: published.id))
            // After the first publication the host starts getting requests (SC-09).
            Task { await registrar.askAfterFirstAction() }
            return nil
        } catch APIError.validation(_, let fields) {
            // Back to the form, where the fields are marked.
            fieldErrors = fields
            message = EventMessages.command(APIError.validation(code: "", fieldErrors: fields))
            isShowingPreview = false
            return nil
        } catch {
            return EventMessages.command(error)
        }
    }

    private func deleteDraft() async {
        guard let event else { return finish(.closed) }
        isBusy = true
        defer { isBusy = false }
        do {
            try await service.delete(id: event.id)
            finish(.deleted)
        } catch APIError.notFound {
            finish(.deleted)
        } catch {
            message = EventMessages.command(error)
        }
    }

    private func finish(_ result: EventFormResult) {
        onFinish(result)
        dismiss()
    }
}

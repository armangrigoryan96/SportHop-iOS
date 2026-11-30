import SwiftUI

/// The event form's fields. The server is the judge of every rule; these controls only keep
/// values in range and show its field errors next to the right field.
struct EventFormFields: View {
    @Binding var draft: EventDraft
    @Binding var priceText: String
    @Binding var isPickingVenue: Bool
    let event: HostEvent?
    let fieldErrors: [String: String]

    @Environment(ConfigStore.self) private var configStore
    @Environment(\.locale) private var locale

    private var locked: Bool { event?.locked ?? false }
    private var cities: [City] { (configStore.config?.cities ?? []).filter(\.publishingEnabled) }
    private var city: City? { cities.first { $0.id == draft.cityID } }
    private var timeZone: TimeZone { city?.timeZone ?? event?.eventTimeZone ?? .current }
    private var currency: String { city?.currency ?? event?.currency ?? "GEL" }

    var body: some View {
        if locked {
            // swiftlint:disable:next line_length
            notice("Someone has joined, so sport, place, time, price and cancellation terms are locked. To change them, cancel this event and create a new one.", systemImage: "lock")
        }
        basics
        place
        time
        players
        cost
        privateDetails
    }

    private var basics: some View {
        section("About") {
            FormField(label: "Title", text: $draft.title, limit: EventDraft.titleLimit, error: fieldError("title"))
            chips("Sport", field: "sport_id", disabled: locked) {
                ForEach(configStore.config?.sports ?? []) { sport in
                    SportChip(verbatim: sport.names.name(for: locale), isSelected: draft.sportID == sport.id) {
                        draft.sportID = sport.id
                    }
                }
            }
            FormField(label: "Description", text: $draft.description, limit: EventDraft.descriptionLimit,
                      error: fieldError("description"), multiline: true)
            FormField(label: "Equipment (optional)", text: $draft.equipmentNotes, limit: EventDraft.equipmentLimit,
                      error: fieldError("equipment_notes"), multiline: true)
        }
    }

    private var place: some View {
        section("Place") {
            Button { isPickingVenue = true } label: {
                HStack(spacing: Theme.Spacing.medium) {
                    Image(systemName: "mappin.and.ellipse")
                        .foregroundStyle(Theme.Colors.primary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
                        if let venue = draft.venue {
                            Text(verbatim: venue.name).font(Theme.Fonts.headline)
                            if let address = venue.address, !address.isEmpty {
                                Text(verbatim: address).font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textMuted)
                            }
                        } else {
                            Text("Choose a place").font(Theme.Fonts.headline)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").foregroundStyle(Theme.Colors.textMuted)
                }
                .frame(maxWidth: .infinity, minHeight: Theme.minTapTarget, alignment: .leading)
                .card()
            }
            .buttonStyle(.plain)
            .disabled(locked || city == nil)
            .accessibilityLabel(Text("Place"))
            .accessibilityValue(Text(verbatim: draft.venue?.name ?? ""))
            fieldErrorLabel("venue")
            fieldErrorLabel("city_id")
            hint("Public places only. Choosing a place doesn't book a court; arrange that yourself.")
        }
    }

    private var time: some View {
        section("Time") {
            DatePicker("Starts", selection: startBinding, in: Date.now...Date.now.addingTimeInterval(90 * 86_400))
                .environment(\.timeZone, timeZone)
                .font(Theme.Fonts.headline)
                .disabled(locked)
            fieldErrorLabel("start_at")
            Picker("Duration", selection: $draft.durationMinutes) {
                ForEach(durationOptions, id: \.self) { minutes in
                    Text(verbatim: Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
                        .tag(minutes)
                }
            }
            .pickerStyle(.menu)
            .font(Theme.Fonts.headline)
            .disabled(locked)
            fieldErrorLabel("end_at")
            if let start = draft.startAt, let end = draft.endAt {
                EventTimeLabel(start: start, end: end, eventTimeZone: timeZone)
            }
            hint("Times are in the local time of the place.")
        }
    }

    private var players: some View {
        section("Players") {
            Toggle("I'm playing too", isOn: $draft.hostPlays)
                .font(Theme.Fonts.headline)
            fieldErrorLabel("host_plays")
            Stepper(value: $draft.capacity, in: capacityRange) {
                HStack {
                    Text(draft.hostPlays ? "Players, including you" : "Players")
                    Spacer()
                    Text(verbatim: "\(draft.capacity)").monospacedDigit()
                }
                .font(Theme.Fonts.headline)
            }
            fieldErrorLabel("capacity")
            if locked {
                hint("You can add places, but not remove them.")
            }
            Toggle("Beginner-friendly", isOn: $draft.beginnerFriendly)
                .font(Theme.Fonts.headline)
            Toggle("Waitlist when full", isOn: $draft.waitlistEnabled)
                .font(Theme.Fonts.headline)
            Toggle("Players join right away", isOn: $draft.autoAccept)
                .font(Theme.Fonts.headline)
            hint(draft.autoAccept ? "Anyone can take a free place. You'll get a notice when someone joins."
                                  : "You accept or decline each request yourself.")
            chips("Languages at the game (up to 5)", field: "event_languages") {
                ForEach(SpokenLanguages.codes, id: \.self) { code in
                    SportChip(verbatim: SpokenLanguages.name(code, locale: locale), isSelected: draft.languages.contains(code)) {
                        toggleLanguage(code)
                    }
                }
            }
        }
    }

    private var cost: some View {
        section("Cost and booking") {
            Picker("Payment", selection: $draft.paymentMode) {
                Text("Free").tag(EventDetail.PaymentMode.free)
                Text("Pay at venue").tag(EventDetail.PaymentMode.payAtVenue)
                Text("Pay organizer").tag(EventDetail.PaymentMode.payOrganizer)
            }
            .pickerStyle(.segmented)
            .disabled(locked)
            if draft.paymentMode != .free {
                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    Text("Cost per person (\(currency))").font(Theme.Fonts.headline)
                    TextField("0", text: $priceText)
                        .keyboardType(PriceFormatter.fractionDigits(for: currency) > 0 ? .decimalPad : .numberPad)
                        .padding(Theme.Spacing.small + Theme.Spacing.tiny)
                        .frame(minHeight: Theme.minTapTarget)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.control).fill(Theme.Colors.surface))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control)
                            .strokeBorder(fieldErrors["price_minor"] == nil ? Theme.Colors.border : Theme.Colors.error))
                        .disabled(locked)
                        .accessibilityLabel(Text("Cost per person"))
                    fieldErrorLabel("price_minor")
                    hint("A fixed amount per person. It isn't split again as people join or leave.")
                }
            }
            Picker("Court booking", selection: $draft.bookingStatus) {
                Text("No booking needed").tag(EventDetail.BookingStatus.notNeeded)
                Text("Not booked yet").tag(EventDetail.BookingStatus.notYetReserved)
                Text("I've booked it").tag(EventDetail.BookingStatus.hostReserved)
            }
            .pickerStyle(.menu)
            .font(Theme.Fonts.headline)
            FormField(label: "Cancellation terms (optional)", text: $draft.cancellationNote,
                      limit: EventDraft.cancellationLimit, error: fieldError("cancellation_note"), multiline: true)
                .disabled(locked)
        }
    }

    private var privateDetails: some View {
        section("For accepted players only") {
            hint("Only you and the players you accept see this. Never ask for card details, bank logins or receipts.")
            FormField(label: "Payment instructions (optional)", text: $draft.paymentInstructions,
                      limit: EventDraft.instructionsLimit, error: fieldError("payment_instructions"), multiline: true)
            FormField(label: "Telegram or WhatsApp group link (optional)", text: $draft.groupLink,
                      error: EventDraft.isAllowedGroupLink(draft.groupLink) ? fieldError("external_group_url")
                        : EventMessages.field("not_allowed"))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            hint("SportHop doesn't check what's in the group.")
        }
    }

    // MARK: - Pieces

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.medium) {
            Text(title).font(Theme.Fonts.title)
            content()
        }
    }

    private func chips<Content: View>(_ title: LocalizedStringKey, field: String, disabled: Bool = false,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text(title).font(Theme.Fonts.headline)
            FlowLayout { content() }
                .disabled(disabled)
            fieldErrorLabel(field)
        }
    }

    @ViewBuilder
    private func fieldErrorLabel(_ field: String) -> some View {
        if let text = fieldError(field) {
            Label(text, systemImage: "exclamationmark.circle")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.error)
        }
    }

    private func hint(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(Theme.Fonts.caption)
            .foregroundStyle(Theme.Colors.textMuted)
    }

    private func notice(_ text: LocalizedStringKey, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(Theme.Fonts.body)
            .card()
    }

    private func fieldError(_ field: String) -> LocalizedStringKey? {
        EventMessages.field(fieldErrors[field], in: field)
    }

    private var startBinding: Binding<Date> {
        Binding(get: { draft.startAt ?? EventDraft.defaultStart(in: timeZone) }, set: { draft.startAt = $0 })
    }

    private var durationOptions: [Int] {
        Array(Set(EventDraft.durations + [draft.durationMinutes])).sorted()
    }

    /// Once someone has joined, places can only be added.
    private var capacityRange: ClosedRange<Int> {
        let lowest = locked ? (event?.capacity ?? 2) : max(2, event?.participantCount ?? 1)
        return lowest...EventDraft.capacityRange.upperBound
    }

    private func toggleLanguage(_ code: String) {
        if let index = draft.languages.firstIndex(of: code) {
            draft.languages.remove(at: index)
        } else if draft.languages.count < EventDraft.maxLanguages {
            draft.languages.append(code)
        }
    }

}

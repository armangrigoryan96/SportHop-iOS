import SwiftUI

/// Filter sheet with explicit Apply and Clear. Edits a draft; nothing changes until Apply.
struct DiscoverFiltersView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var draft: EventFilters
    @State private var datesOn: Bool
    @State private var from: Date
    @State private var until: Date
    let onApply: (EventFilters) -> Void

    init(filters: EventFilters, onApply: @escaping (EventFilters) -> Void) {
        _draft = State(initialValue: filters)
        let today = Calendar.current.startOfDay(for: .now)
        let from = filters.fromDay.flatMap { DayFormat.date(from: $0) } ?? today
        _datesOn = State(initialValue: filters.fromDay != nil || filters.toDay != nil)
        _from = State(initialValue: from)
        _until = State(initialValue: filters.toDay.flatMap { DayFormat.date(from: $0) }
            ?? Calendar.current.date(byAdding: .day, value: 6, to: from) ?? from)
        self.onApply = onApply
    }

    private var today: Date { Calendar.current.startOfDay(for: .now) }
    private var latestTo: Date {
        Calendar.current.date(byAdding: .day, value: EventFilters.maxDays - 1, to: from) ?? from
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Choose dates", isOn: $datesOn.animation())
                    if datesOn {
                        DatePicker("From", selection: $from, in: today..., displayedComponents: .date)
                        DatePicker("To", selection: $until, in: from...latestTo, displayedComponents: .date)
                    }
                } header: {
                    Text("Dates")
                } footer: {
                    Text(datesOn ? "Up to 90 days." : "Next 7 days.")
                }

                Section("Event") {
                    Toggle("Beginner-friendly only", isOn: $draft.beginnerOnly)
                    Toggle("Only with places left", isOn: $draft.availableOnly)
                    Picker("Price", selection: $draft.price) {
                        Text("Any").tag(EventFilters.Price.any)
                        Text("Free").tag(EventFilters.Price.free)
                        Text("Paid").tag(EventFilters.Price.paid)
                    }
                    Picker("Event language", selection: $draft.language) {
                        Text("Any language").tag(String?.none)
                        ForEach(SpokenLanguages.codes, id: \.self) { code in
                            Text(verbatim: SpokenLanguages.name(code, locale: locale)).tag(Optional(code))
                        }
                    }
                }

                Section {
                    Picker("Distance from me", selection: $draft.radiusKm) {
                        Text("Whole city").tag(Int?.none)
                        ForEach(EventFilters.radiusOptions, id: \.self) { radius in
                            Text("\(radius) km").tag(Optional(radius))
                        }
                    }
                } header: {
                    Text("Near me")
                } footer: {
                    Text("Uses your location once, for this search only.")
                }
            }
            .onChange(of: from) { _, newFrom in
                if until < newFrom { until = newFrom }
                if until > latestTo { until = latestTo }
            }
            .navigationTitle("Filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Clears the sheet's filters and applies at once; sport chips stay.
                    Button("Clear") {
                        onApply(EventFilters(sportIDs: draft.sportIDs))
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        var result = draft
                        result.fromDay = datesOn ? DayFormat.string(from: from) : nil
                        result.toDay = datesOn ? DayFormat.string(from: until) : nil
                        onApply(result)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .tint(Theme.Colors.primary)
        }
    }
}

#if DEBUG
#Preview {
    DiscoverFiltersView(filters: EventFilters(beginnerOnly: true)) { _ in }
}
#endif

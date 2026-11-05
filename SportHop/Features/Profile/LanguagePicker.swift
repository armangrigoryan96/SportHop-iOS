import SwiftUI

/// UI language switch. Full Settings screen arrives in SC-03.
struct LanguagePicker: View {
    @AppStorage(AppLanguage.storageKey) private var language: AppLanguage = .system

    var body: some View {
        Picker(selection: $language) {
            ForEach(AppLanguage.allCases) { option in
                title(for: option).tag(option)
            }
        } label: {
            Label("Language", systemImage: "globe")
        }
        .pickerStyle(.menu)
        .tint(Theme.Colors.primary)
    }

    /// Language names are shown in their own language so users can always find theirs.
    private func title(for option: AppLanguage) -> Text {
        switch option {
        case .system: Text("System default")
        case .english: Text(verbatim: "English")
        case .russian: Text(verbatim: "Русский")
        }
    }
}

#Preview {
    LanguagePicker()
}

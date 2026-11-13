import SwiftUI

/// Character limit rules shared by form fields (e.g. About me 0–500).
struct CharacterLimit: Equatable {
    let min: Int
    let max: Int

    func remaining(for text: String) -> Int { max - text.count }
    func isValid(_ text: String) -> Bool { (min...max).contains(text.count) }
}

/// Labeled text field with optional counter and error.
/// The label stays visible (not a placeholder) and errors are announced
/// with text and an icon, not only color.
struct FormField: View {
    let label: LocalizedStringKey
    @Binding var text: String
    var limit: CharacterLimit?
    var error: LocalizedStringKey?
    var multiline = false
    /// Shows a small spinner inside the field while its value is being looked up.
    var isLoading = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text(label)
                .font(Theme.Fonts.headline)
                .foregroundStyle(Theme.Colors.textPrimary)
                .accessibilityHidden(true)

            HStack(spacing: Theme.Spacing.small) {
                if multiline {
                    TextField(label, text: $text, axis: .vertical)
                        .lineLimit(3...8)
                } else {
                    TextField(label, text: $text)
                }
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Loading"))
                }
            }
            .font(Theme.Fonts.body)
            .foregroundStyle(Theme.Colors.textPrimary)
            .padding(Theme.Spacing.small + Theme.Spacing.tiny)
            .frame(minHeight: Theme.minTapTarget)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .fill(Theme.Colors.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .strokeBorder(error == nil ? Theme.Colors.border : Theme.Colors.error, lineWidth: error == nil ? 1 : 2)
            )
            .accessibilityHint(limit.map { Text("Up to \($0.max) characters") } ?? Text(""))

            HStack(alignment: .firstTextBaseline) {
                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(Theme.Colors.error)
                }
                Spacer(minLength: 0)
                if let limit {
                    Text(verbatim: "\(text.count)/\(limit.max)")
                        .foregroundStyle(limit.remaining(for: text) < 0 ? Theme.Colors.error : Theme.Colors.textMuted)
                        .monospacedDigit()
                        .accessibilityLabel(Text("\(limit.remaining(for: text)) characters left"))
                }
            }
            .font(Theme.Fonts.caption)
        }
    }
}

#Preview {
    @Previewable @State var name = "Nino"
    @Previewable @State var about = ""
    VStack(spacing: Theme.Spacing.large) {
        FormField(label: "Display name", text: $name, limit: CharacterLimit(min: 2, max: 40))
        FormField(label: "About me", text: $about, limit: CharacterLimit(min: 0, max: 500), multiline: true)
        FormField(label: "Title", text: .constant("Hi"), limit: CharacterLimit(min: 5, max: 80),
                  error: "Title must be 5–80 characters")
    }
    .padding()
    .background(Theme.Colors.background)
}

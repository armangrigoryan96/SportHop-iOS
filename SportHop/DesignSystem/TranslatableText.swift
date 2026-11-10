import NaturalLanguage
import SwiftUI
@preconcurrency import Translation

/// Host-written text shown as written, with "Show translation" when it isn't in the app's
/// language. The translation replaces the text in place (Apple's Translation framework,
/// iOS 18+); nothing goes through our server or a paid service. On iOS 17 the link is hidden.
struct TranslatableText: View {
    let text: String
    var font: Font = Theme.Fonts.body
    @Environment(\.locale) private var locale
    @State private var translation: String?
    @State private var showsTranslation = false
    @State private var isTranslating = false
    @State private var failed = false
    /// Changing this asks the system to run one translation.
    @State private var request = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tiny) {
            Text(verbatim: showsTranslation ? translation ?? text : text)
                .font(font)
                .foregroundStyle(Theme.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .animation(.default, value: showsTranslation)
            if Self.canTranslate && TextLanguage.differs(text, from: locale) {
                toggle
            }
        }
        .modifier(InlineTranslation(request: request, text: text, target: locale.language) { result in
            isTranslating = false
            if let result {
                translation = result
                showsTranslation = true
            } else {
                failed = true
            }
        })
    }

    private var toggle: some View {
        Button {
            if showsTranslation {
                showsTranslation = false
            } else if translation != nil {
                showsTranslation = true
            } else {
                failed = false
                isTranslating = true
                request += 1
            }
        } label: {
            HStack(spacing: Theme.Spacing.small) {
                if isTranslating {
                    ProgressView().controlSize(.small)
                    Text("Translating…")
                } else if showsTranslation {
                    Text("Translated · Show original")
                } else if failed {
                    Text("Couldn't translate. Try again")
                } else {
                    Text("Show translation")
                }
            }
            .font(Theme.Fonts.caption.weight(.medium))
            .foregroundStyle(showsTranslation ? Theme.Colors.textMuted : Theme.Colors.primary)
        }
        .buttonStyle(.plain)
        .disabled(isTranslating)
        .frame(minHeight: Theme.minTapTarget)
    }

    private static var canTranslate: Bool {
        if #available(iOS 18.0, *) { true } else { false }
    }
}

enum TextLanguage {
    /// True when the text is confidently in another language than the UI.
    static func differs(_ text: String, from locale: Locale) -> Bool {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
              confidence > 0.6 else { return false }
        return language.rawValue != (locale.language.languageCode?.identifier ?? "en")
    }
}

/// Runs a translation session whenever `request` changes; the source language is detected.
private struct InlineTranslation: ViewModifier {
    let request: Int
    let text: String
    let target: Locale.Language
    let onResult: (String?) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.modifier(Session(request: request, text: text, target: target, onResult: onResult))
        } else {
            content
        }
    }

    @available(iOS 18.0, *)
    @MainActor
    private struct Session: ViewModifier {
        let request: Int
        let text: String
        let target: Locale.Language
        let onResult: (String?) -> Void
        @State private var configuration: TranslationSession.Configuration?

        func body(content: Content) -> some View {
            content
                .translationTask(configuration) { @MainActor session in
                    let result = try? await session.translate(text)
                    onResult(result?.targetText)
                }
                .onChange(of: request) { _, _ in
                    if configuration == nil {
                        configuration = .init(source: nil, target: target)
                    } else {
                        configuration?.invalidate()
                    }
                }
        }
    }
}

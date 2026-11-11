import SwiftUI

/// The host's Telegram or WhatsApp group (host and accepted members only). Opening it warns first:
/// the group is the host's, and leaving the event here doesn't remove anyone from it.
struct ExternalGroupLink: View {
    let url: URL
    @State private var confirming: URL?

    var body: some View {
        Button { confirming = url } label: {
            Label(Self.title(url), systemImage: "bubble.left.and.bubble.right")
        }
        .buttonStyle(.secondary)
        .externalGroupConfirmation($confirming)
    }

    static func title(_ url: URL) -> LocalizedStringKey {
        url.host() == "t.me" ? "Open Telegram group" : "Open WhatsApp group"
    }
}

private struct ExternalGroupConfirmation: ViewModifier {
    @Binding var url: URL?
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content.alert(Text("Leave SportHop?"), isPresented: Binding(
            get: { url != nil }, set: { if !$0 { url = nil } }), presenting: url) { url in
            Button("Open group") { openURL(url) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            // swiftlint:disable:next line_length
            Text("This group is managed by the host, not SportHop. Leaving the event here doesn't remove you from the group or cancel an invite link you copied.")
        }
    }
}

extension View {
    /// Asks before leaving the app for an external group; set the binding to show it.
    func externalGroupConfirmation(_ url: Binding<URL?>) -> some View {
        modifier(ExternalGroupConfirmation(url: url))
    }
}

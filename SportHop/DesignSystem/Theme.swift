import SwiftUI

/// Design tokens from the developer handoff (developer-handoff-v1.md, "Design and screen inventory").
enum Theme {
    enum Colors {
        static let background = Color("Background")
        static let primary = Color("BrandPrimary")
        static let secondary = Color("BrandSecondary")
        /// Fill of text fields and other raised controls.
        static let surface = Color("Surface")
        static let textPrimary = Color("TextPrimary")
        static let textMuted = Color("TextMuted")
        /// White in light mode, dark navy in dark mode, where the primary blue is lighter.
        static let onPrimary = Color("OnPrimary")
        static let border = Color("TextMuted").opacity(0.2)
        static let error = Color("Error")
        static let success = Color("Success")
    }

    /// 8-point spacing grid.
    enum Spacing {
        static let tiny: CGFloat = 4
        static let small: CGFloat = 8
        static let medium: CGFloat = 16
        static let large: CGFloat = 24
        static let xLarge: CGFloat = 32
    }

    enum Radius {
        static let card: CGFloat = 20
        static let control: CGFloat = 12
    }

    /// Under controls that float over the map.
    static let floatingShadow = Color.black.opacity(0.15)

    /// Minimum interactive target on iOS.
    static let minTapTarget: CGFloat = 44

    /// All fonts are Dynamic Type text styles so they follow the system text size.
    enum Fonts {
        static let display = Font.system(.largeTitle, weight: .heavy)
        static let title = Font.system(.title2, weight: .bold)
        static let headline = Font.system(.headline, weight: .semibold)
        static let body = Font.body
        static let caption = Font.subheadline
    }
}

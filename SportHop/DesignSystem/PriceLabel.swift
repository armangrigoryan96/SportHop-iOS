import SwiftUI

/// Price stored as integer minor units plus ISO 4217 currency (shared data contract).
struct Money: Equatable {
    let minorUnits: Int
    let currencyCode: String

    var isFree: Bool { minorUnits == 0 }
}

enum PriceFormatter {
    /// Number of minor-unit digits for a currency (GEL/AMD/RUB = 2).
    static func fractionDigits(for currencyCode: String) -> Int {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = currencyCode
        return formatter.maximumFractionDigits
    }

    /// "₾20", "₾20.50", or nil for free events (the caller shows a "Free" label).
    static func string(for money: Money, locale: Locale) -> String? {
        guard !money.isFree else { return nil }
        let digits = fractionDigits(for: money.currencyCode)
        let amount = Decimal(money.minorUnits) / pow(Decimal(10), digits)
        return amount.formatted(
            .currency(code: money.currencyCode)
                .locale(locale)
                .precision(.fractionLength(0...digits))
        )
    }
}

/// What the host types as the cost per person, converted to and from integer minor units.
/// Accepts "20", "20.5" or "20,5"; anything else counts as 0, which the server rejects for paid events.
enum PriceInput {
    static func minorUnits(from text: String, currency: String) -> Int {
        let digits = PriceFormatter.fractionDigits(for: currency)
        let normalized = text.replacingOccurrences(of: ",", with: ".").filter { $0.isNumber || $0 == "." }
        guard normalized.filter({ $0 == "." }).count <= 1,
              let amount = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX")) else { return 0 }
        var scaled = amount * pow(Decimal(10), digits)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        return NSDecimalNumber(decimal: rounded).intValue
    }

    static func text(from minorUnits: Int, currency: String) -> String {
        guard minorUnits > 0 else { return "" }
        let digits = PriceFormatter.fractionDigits(for: currency)
        return "\(Decimal(minorUnits) / pow(Decimal(10), digits))"
    }
}

/// "₾20 per person" or "Free".
struct PriceLabel: View {
    let money: Money
    @Environment(\.locale) private var locale

    var body: some View {
        if let price = PriceFormatter.string(for: money, locale: locale) {
            Text("\(price) per person")
        } else {
            Text("Free")
        }
    }
}

#Preview {
    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
        PriceLabel(money: Money(minorUnits: 2000, currencyCode: "GEL"))
        PriceLabel(money: Money(minorUnits: 150_000, currencyCode: "AMD"))
        PriceLabel(money: Money(minorUnits: 50_050, currencyCode: "RUB"))
        PriceLabel(money: Money(minorUnits: 0, currencyCode: "GEL"))
    }
    .font(Theme.Fonts.headline)
    .padding()
}

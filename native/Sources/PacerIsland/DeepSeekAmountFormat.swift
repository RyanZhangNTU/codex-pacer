import Foundation

/// An empty field clears the setting. A failed parse must leave its value alone.
struct DeepSeekAmountFormat: ParseableFormatStyle {
    var locale = Locale.autoupdatingCurrent
    var parseStrategy: Parser { Parser(locale: locale) }
    func locale(_ locale: Locale) -> Self { Self(locale: locale) }
    func format(_ value: Double?) -> String {
        value?.formatted(.number.precision(.fractionLength(0...2)).locale(locale)) ?? ""
    }

    struct Parser: ParseStrategy {
        var locale: Locale
        func parse(_ value: String) throws -> Double? {
            let text = value.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            if text.range(of: #"^[+-]?(?:[0-9]+|[0-9]*[.,][0-9]{1,2})\z"#, options: .regularExpression) != nil,
               let amount = Double(text.replacingOccurrences(of: ",", with: ".")), amount.isFinite {
                return amount
            }

            // Foundation can stop at the first bad separator. Require the entire
            // grouped amount to match what the region prints, including trailing zeros.
            let parts = text.components(separatedBy: locale.decimalSeparator ?? ".")
            let digits = parts.count == 1 ? 0 : parts[1].count
            guard parts.count <= 2, digits <= 2 else { throw CocoaError(.formatting) }
            let style = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(digits)).locale(locale)
            let amount = try style.parseStrategy.parse(text)
            guard amount.isFinite, style.format(amount) == text else { throw CocoaError(.formatting) }
            return amount
        }
    }
}

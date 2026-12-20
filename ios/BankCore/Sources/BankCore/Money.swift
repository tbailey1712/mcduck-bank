import Foundation

public struct Cents: Hashable, Comparable, Codable, Sendable {
    public let value: Int
    public init(value: Int) { self.value = value }
    public static func < (lhs: Cents, rhs: Cents) -> Bool { lhs.value < rhs.value }
}

public enum AmountParseError: Error, Equatable {
    case empty, notANumber, tooManyDecimals, notPositive, tooLarge
}

public enum Money {
    public static let maxAmount = Cents(value: 100_000_000)

    /// Parses a typed dollar amount into cents using integer arithmetic only.
    public static func parseAmount(_ text: String, locale: Locale) -> Result<Cents, AmountParseError> {
        var s = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var negative = false
        if s.first == "-" {
            negative = true
            s = s.dropFirst()
        }
        if s.first == "$" { s = s.dropFirst() }
        if s.isEmpty { return .failure(negative ? .notANumber : .empty) }

        let decimalSep = Character(locale.decimalSeparator ?? ".")
        let groupSep = Character(locale.groupingSeparator ?? ",")

        let parts = s.split(separator: decimalSep, maxSplits: .max, omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return .failure(.notANumber) }
        let intText = parts[0]
        let fracText = parts.count == 2 ? parts[1] : ""
        if intText.isEmpty && fracText.isEmpty { return .failure(.notANumber) }
        guard fracText.allSatisfy(isDigit) else { return .failure(.notANumber) }

        // Integer part: digits, optionally grouped as 1-3 digits then groups of exactly 3.
        let groups = intText.split(separator: groupSep, omittingEmptySubsequences: false)
        if groups.count > 1 {
            guard let first = groups.first, (1...3).contains(first.count),
                  groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return .failure(.notANumber) }
        }
        let digits = groups.joined()
        guard digits.allSatisfy(isDigit) else { return .failure(.notANumber) }

        if fracText.count > 2 { return .failure(negative ? .notPositive : .tooManyDecimals) }

        let trimmed = digits.drop(while: { $0 == "0" })
        var dollars = 0
        if trimmed.count > 9 {
            return .failure(negative ? .notPositive : .tooLarge)
        } else if !trimmed.isEmpty {
            dollars = Int(trimmed) ?? 0
        }
        var fraction = Int(fracText) ?? 0
        if fracText.count == 1 { fraction *= 10 }
        let total = dollars * 100 + fraction

        if negative || total == 0 { return .failure(.notPositive) }
        if total > maxAmount.value { return .failure(.tooLarge) }
        return .success(Cents(value: total))
    }

    private static func isDigit(_ c: Character) -> Bool {
        c.unicodeScalars.count == 1 && ("0"..."9").contains(c)
    }

    /// US style, independent of the device locale: "$1,234.56", "-$5.00".
    public static func format(_ cents: Cents) -> String {
        let magnitude = cents.value.magnitude
        let dollars = String(magnitude / 100)
        var grouped = ""
        for (i, ch) in dollars.reversed().enumerated() {
            if i > 0 && i % 3 == 0 { grouped.append(",") }
            grouped.append(ch)
        }
        let cc = magnitude % 100
        let body = "$" + String(grouped.reversed()) + "." + (cc < 10 ? "0" : "") + String(cc)
        return cents.value < 0 ? "-" + body : body
    }

    public static func formatSigned(_ cents: Cents, direction: Direction) -> String {
        let body = format(Cents(value: Int(cents.value.magnitude)))
        return (direction == .credit ? "+" : "-") + body
    }

    public static func formatPercent(_ percent: Decimal) -> String {
        var value = percent
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, 2, .plain)
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.numberStyle = .decimal
        f.usesGroupingSeparator = false
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        return (f.string(from: rounded as NSDecimalNumber) ?? "0.00") + "%"
    }
}

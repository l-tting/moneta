import Foundation

/// Money is always an integer number of minor units (KES cents). Never Double (FI-1).
struct Money: Hashable, Comparable, Codable, Sendable {
    var minorUnits: Int64
    var currency: String

    init(minorUnits: Int64, currency: String = "KES") {
        self.minorUnits = minorUnits
        self.currency = currency
    }

    static func < (lhs: Money, rhs: Money) -> Bool { lhs.minorUnits < rhs.minorUnits }

    var formatted: String { MoneyFormatter.format(minorUnits, currency: currency) }
}

enum MoneyParseError: Error, Equatable {
    case empty
    case invalidCharacters
    case tooManyDecimals
    case negative
    case tooLarge
}

/// Exact conversions between user text and minor units, using integer arithmetic only.
enum MoneyFormatter {
    /// The user's base currency when no account or transaction currency
    /// applies yet. The MVP supports KES only (D22); screens prefer the
    /// signed-in user's base currency over this fallback.
    static let fallbackCurrency = "KES"

    /// Minor-unit exponent per currency (ISO 4217). MVP: KES only.
    static func exponent(for currency: String) -> Int {
        switch currency {
        case "UGX": return 0
        default: return 2
        }
    }

    /// Upper bound matching the API (10^15 minor units).
    static let maxMinorUnits: Int64 = 1_000_000_000_000_000

    /// Parses user input such as "1,500", "1500.5", "0.1" into minor units.
    /// Grouping commas/spaces are ignored. Negative numbers are rejected.
    static func parse(_ text: String, currency: String = "KES") throws -> Int64 {
        let exp = exponent(for: currency)
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix(currency) { s = String(s.dropFirst(currency.count)).trimmingCharacters(in: .whitespaces) }
        s = s.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\u{00A0}", with: "")
        guard !s.isEmpty else { throw MoneyParseError.empty }
        if s.hasPrefix("-") { throw MoneyParseError.negative }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { throw MoneyParseError.invalidCharacters }
        let whole = String(parts[0])
        let frac = parts.count == 2 ? String(parts[1]) : ""
        guard whole.allSatisfy(\.isASCIIDigit), frac.allSatisfy(\.isASCIIDigit) else {
            throw MoneyParseError.invalidCharacters
        }
        guard !(whole.isEmpty && frac.isEmpty) else { throw MoneyParseError.invalidCharacters }
        guard frac.count <= exp else { throw MoneyParseError.tooManyDecimals }
        let wholeDigits = whole.drop(while: { $0 == "0" })
        guard wholeDigits.count <= 16 else { throw MoneyParseError.tooLarge }
        let paddedFrac = frac + String(repeating: "0", count: exp - frac.count)
        let digits = String(wholeDigits) + paddedFrac
        guard let value = Int64(digits.isEmpty ? "0" : digits) else { throw MoneyParseError.tooLarge }
        guard value <= maxMinorUnits else { throw MoneyParseError.tooLarge }
        return value
    }

    /// "KES 1,500.00" (negative: "-KES 1,500.00").
    static func format(_ minor: Int64, currency: String = "KES", showCurrency: Bool = true) -> String {
        let body = plain(minor, currency: currency)
        let sign = minor < 0 ? "-" : ""
        return showCurrency ? "\(sign)\(currency) \(body)" : "\(sign)\(body)"
    }

    /// Absolute value with grouping and fixed decimals, e.g. "1,500.00".
    static func plain(_ minor: Int64, currency: String = "KES") -> String {
        let exp = exponent(for: currency)
        let magnitude = minor.magnitude // UInt64, safe for Int64.min
        var divisor: UInt64 = 1
        for _ in 0..<exp { divisor *= 10 }
        let whole = magnitude / divisor
        let frac = magnitude % divisor
        let wholeString = group(String(whole))
        guard exp > 0 else { return wholeString }
        let fracString = String(frac)
        return wholeString + "." + String(repeating: "0", count: exp - fracString.count) + fracString
    }

    /// Text suitable for pre-filling an input field: "1500.5" style without grouping.
    static func editableText(_ minor: Int64, currency: String = "KES") -> String {
        plain(minor, currency: currency).replacingOccurrences(of: ",", with: "")
    }

    private static func group(_ digits: String) -> String {
        var out = ""
        for (i, ch) in digits.reversed().enumerated() {
            if i > 0 && i % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return String(out.reversed())
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
